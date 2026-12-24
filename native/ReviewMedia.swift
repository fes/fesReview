import AVFoundation
import Foundation
import Speech

struct ReviewError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

// Keep the mobile and desktop frame numbering identical, including reordered samples.
func presentationTimes(_ asset: AVAsset, track: AVAssetTrack, duration: CMTime) throws -> [CMTime] {
    let reader = try AVAssetReader(asset: asset)
    let samples = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    samples.alwaysCopiesSampleData = false
    guard reader.canAdd(samples) else { throw ReviewError("Cannot read this video format.") }
    reader.add(samples)
    guard reader.startReading() else { throw reader.error ?? ReviewError("Cannot index video.") }
    var times: [CMTime] = []
    while let sample = samples.copyNextSampleBuffer() {
        for sampleIndex in 0..<CMSampleBufferGetNumSamples(sample) {
            var timing = CMSampleTimingInfo()
            guard CMSampleBufferGetSampleTimingInfo(sample, at: sampleIndex, timingInfoOut: &timing) == noErr else {
                throw ReviewError("Cannot read per-frame video timing.")
            }
            let time = timing.presentationTimeStamp
            if time.isNumeric && time >= .zero { times.append(time) }
        }
    }
    guard reader.status == .completed else { throw reader.error ?? ReviewError("Video indexing was interrupted.") }
    times.sort { CMTimeCompare($0, $1) < 0 }
    guard !times.isEmpty, duration.seconds.isFinite, duration.seconds > 0 else {
        throw ReviewError("Video has no readable frames or duration.")
    }
    return times
}

func presentationIndex(_ times: [CMTime], at time: CMTime) -> Int {
    var low = 0
    var high = times.count
    while low < high {
        let mid = (low + high) / 2
        if CMTimeCompare(times[mid], time) <= 0 { low = mid + 1 } else { high = mid }
    }
    return max(0, low - 1)
}

@available(macOS 26.0, iOS 26.0, *)
func transcribeModern(_ url: URL, downloading: @MainActor () -> Void) async throws -> String {
    guard SpeechTranscriber.isAvailable else {
        throw ReviewError("On-device SpeechTranscriber is unavailable on this device. Audio is saved.")
    }
    guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
        throw ReviewError("On-device transcription does not support the current system language. Audio is saved.")
    }
    let module = SpeechTranscriber(
        locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
    if let download = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
        await downloading()
        try await download.downloadAndInstall()
    }
    let analyzer = SpeechAnalyzer(modules: [module])
    let results = Task { () throws -> String in
        var text = ""
        for try await result in module.results { text += String(result.text.characters) }
        return text
    }
    do {
        let file = try AVAudioFile(forReading: url)
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await results.value
    } catch {
        results.cancel()
        await analyzer.cancelAndFinishNow()
        throw error
    }
}

// Older systems: explicitly refuse server recognition. Unsupported locales retain audio for retry/edit.
@MainActor
func transcribeLegacy(_ url: URL) async throws -> String {
    let authorized = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
    }
    guard authorized else { throw ReviewError("Speech recognition permission denied. Audio is saved.") }
    guard let recognizer = SFSpeechRecognizer(locale: Locale.current), recognizer.isAvailable,
        recognizer.supportsOnDeviceRecognition
    else {
        throw ReviewError(
            "On-device speech is unavailable for this language. Enable Dictation for it in Settings, then retry. Audio is saved."
        )
    }
    let request = SFSpeechURLRecognitionRequest(url: url)
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = false
    return try await withCheckedThrowingContinuation { continuation in
        let completion = LegacyCompletion(continuation)
        completion.task = recognizer.recognitionTask(with: request) { result, error in
            DispatchQueue.main.async {
                if let error {
                    completion.finish(.failure(error))
                } else if let result, result.isFinal {
                    completion.finish(.success(result.bestTranscription.formattedString))
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            completion.finish(.failure(ReviewError("Transcription timed out. Audio is saved; retry when ready.")))
        }
    }
}
@MainActor
final class LegacyCompletion {
    var continuation: CheckedContinuation<String, Error>?
    var task: SFSpeechRecognitionTask?
    init(_ continuation: CheckedContinuation<String, Error>) { self.continuation = continuation }
    func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
        task?.cancel()
        task = nil
    }
}
