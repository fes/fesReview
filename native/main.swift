import Foundation
import AVFoundation
import AppKit
import CoreImage
import Speech

// A private, local JSON-lines pipe. All player/recorder state is main-thread owned.
func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([10]))
}
func failure(_ operation: String, _ message: String, id: String? = nil) {
    var event: [String: Any] = ["event": "failed", "operation": operation, "message": message]
    if let id { event["id"] = id }
    emit(event)
}
protocol LiveSession: AnyObject { func stop() }

// Live preview only: the saved WAV is still transcribed after Stop and replaces this text.
@available(macOS 26.0, *)
final class LiveModern: LiveSession {
    let id: String
    let engine = AVAudioEngine()
    var continuation: AsyncStream<AnalyzerInput>.Continuation?
    var analyzer: SpeechAnalyzer?
    var results: Task<Void, Never>?
    var stopped = false
    init(id: String) { self.id = id }
    @MainActor func start() async {
        do {
            guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else { return }
            let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            // The file pass downloads a missing model; the live preview just waits for the next note.
            if try await AssetInventory.assetInstallationRequest(supporting: [module]) != nil { return }
            guard !stopped, let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return }
            let analyzer = SpeechAnalyzer(modules: [module])
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            self.analyzer = analyzer; self.continuation = continuation
            let id = self.id
            results = Task { @MainActor [weak self] in
                var finalized = ""
                do {
                    for try await result in module.results {
                        guard let self, !self.stopped else { return }
                        let text = String(result.text.characters)
                        if result.isFinal { finalized += text; emit(["event": "live_transcript", "id": id, "text": finalized]) }
                        else { emit(["event": "live_transcript", "id": id, "text": finalized + text]) }
                    }
                } catch {}
            }
            try await analyzer.start(inputSequence: stream)
            let inputFormat = engine.inputNode.outputFormat(forBus: 0)
            guard let converter = AVAudioConverter(from: inputFormat, to: format) else { return }
            engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / inputFormat.sampleRate) + 64
                guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
                var supplied = false
                var error: NSError?
                converter.convert(to: converted, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return buffer
                }
                if error == nil, converted.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: converted)) }
            }
            engine.prepare()
            try engine.start()
            if stopped { stop() }
        } catch { stop() }
    }
    func stop() {
        stopped = true
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        continuation?.finish(); continuation = nil
        let analyzer = self.analyzer, results = self.results
        self.analyzer = nil; self.results = nil
        Task { try? await analyzer?.finalizeAndFinishThroughEndOfInput(); results?.cancel() }
    }
}

final class LiveLegacy: LiveSession {
    let id: String
    let engine = AVAudioEngine()
    var request: SFSpeechAudioBufferRecognitionRequest?
    var task: SFSpeechRecognitionTask?
    var stopped = false
    init(id: String) { self.id = id }
    func start() {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized, !self.stopped,
                      let recognizer = SFSpeechRecognizer(locale: Locale.current), recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return }
                let request = SFSpeechAudioBufferRecognitionRequest()
                request.requiresOnDeviceRecognition = true; request.shouldReportPartialResults = true
                self.request = request
                let id = self.id
                self.task = recognizer.recognitionTask(with: request) { result, _ in
                    guard let result else { return }
                    DispatchQueue.main.async {
                        if !self.stopped { emit(["event": "live_transcript", "id": id, "text": result.bestTranscription.formattedString]) }
                    }
                }
                let format = self.engine.inputNode.outputFormat(forBus: 0)
                self.engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in request.append(buffer) }
                self.engine.prepare()
                do { try self.engine.start() } catch { self.stop() }
            }
        }
    }
    func stop() {
        stopped = true
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio(); task?.cancel(); request = nil; task = nil
    }
}

final class MediaService: NSObject, AVAudioRecorderDelegate {
    var player: AVPlayer?
    var asset: AVURLAsset?
    var output: AVPlayerItemVideoOutput?
    var generator: AVAssetImageGenerator?
    var times: [CMTime] = []
    var selected = 0
    var transform = CGAffineTransform.identity
    var lastImage: CGImage?
    var recorder: AVAudioRecorder?
    var recordingID: String?
    var recordingURL: URL?
    var live: LiveSession?
    var busy = false
    var seekGeneration = 0
    var pendingTarget: Int?
    var transcriptionQueue: [(String, URL)] = []
    var transcribing = false
    let context = CIContext()

    func anchor(_ index: Int) -> [String: Any] {
        let time = times[index]
        return ["value": time.value, "timescale": time.timescale, "frame_index": index]
    }
    func index(at time: CMTime) -> Int {
        presentationIndex(times, at: time)
    }
    func imageData(_ image: CGImage, preview: Bool) -> Data? {
        var image = image
        if preview && image.width > 1280 {
            let scale = 1280.0 / Double(image.width)
            let ci = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            if let scaled = context.createCGImage(ci, from: ci.extent) { image = scaled }
        }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
    func sendFrame(_ image: CGImage? = nil) {
        guard !times.isEmpty else { return }
        emit(["event": "frame", "anchor": anchor(selected), "png": image.flatMap { imageData($0, preview: true) }?.base64EncodedString() ?? "", "playing": (player?.rate ?? 0) != 0])
    }
    func exactFrame(_ requested: Int) throws -> CGImage {
        guard let generator, !times.isEmpty else { throw ReviewError("Open a video first.") }
        let requested = min(max(requested, 0), times.count - 1)
        // The requested frame is authoritative; generator rounding must not move the selection.
        let image = try generator.copyCGImage(at: times[requested], actualTime: nil)
        selected = requested
        lastImage = image
        return image
    }
    func seekFrame(_ requested: Int) {
        guard recordingID == nil, !busy, !times.isEmpty else { return }
        player?.pause()
        let target = min(max(requested, 0), times.count - 1)
        pendingTarget = target
        seekGeneration += 1
        let generation = seekGeneration
        player?.seek(to: times[target], toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, finished, self.seekGeneration == generation else { return }
                self.pendingTarget = nil
                do { self.sendFrame(try self.exactFrame(target)) }
                catch { failure("seek", error.localizedDescription) }
            }
        }
    }
    func open(_ path: String) {
        guard recordingID == nil, !busy else { return }
        busy = true
        seekGeneration += 1; pendingTarget = nil
        player?.pause()
        player = nil; output = nil; times = []; lastImage = nil
        let url = URL(fileURLWithPath: path)
        // Build a presentation-time index, rather than multiplying seconds by nominal FPS.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let asset = AVURLAsset(url: url)
                guard let track = asset.tracks(withMediaType: .video).first else { throw ReviewError("The file has no video track.") }
                let indexed = try presentationTimes(asset, track: track, duration: asset.duration)
                let transform = track.preferredTransform
                DispatchQueue.main.async {
                    self.asset = asset; self.times = indexed; self.transform = transform; self.selected = 0
                    let item = AVPlayerItem(asset: asset)
                    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                    item.add(output)
                    self.output = output; self.player = AVPlayer(playerItem: item)
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true
                    generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
                    self.generator = generator; self.busy = false
                    emit(["event": "opened", "duration": asset.duration.seconds, "frames": indexed.count])
                    do { self.sendFrame(try self.exactFrame(0)) }
                    catch { failure("open", error.localizedDescription) }
                }
            } catch {
                DispatchQueue.main.async { self.busy = false; failure("open", error.localizedDescription) }
            }
        }
    }
    func poll() {
        guard let player, let output, !times.isEmpty else { return }
        let time = player.currentTime()
        if !busy, recordingID == nil, pendingTarget == nil, player.rate != 0, output.hasNewPixelBuffer(forItemTime: time) {
            var displayTime = CMTime.zero
            if let pixels = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime) {
                let ci = CIImage(cvPixelBuffer: pixels).transformed(by: transform)
                if let image = context.createCGImage(ci, from: ci.extent) {
                    selected = index(at: displayTime); lastImage = image; sendFrame(image); return
                }
            }
        }
        sendFrame()
    }
    func screenshot(id: String, frame: Int, path: String) {
        guard !busy, !times.isEmpty, let generator else { failure("screenshot", "Video is not ready.", id: id); return }
        let target = min(max(frame, 0), times.count - 1)
        do {
            var actual = CMTime.zero
            let image = try generator.copyCGImage(at: times[target], actualTime: &actual)
            guard let data = imageData(image, preview: false) else { throw ReviewError("Cannot encode the selected frame.") }
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            emit(["event": "screenshot", "id": id])
        } catch { failure("screenshot", error.localizedDescription, id: id) }
    }
    func record(id: String, frame: Int, audio: String) {
        guard recordingID == nil, !busy, !times.isEmpty else { failure("record", "Video is not ready to record a note.", id: id); return }
        player?.pause(); seekGeneration += 1; pendingTarget = nil
        busy = true
        // Anchor is the frame the UI displayed when Record was pressed, not permission-dialog time.
        let target = min(max(frame, 0), times.count - 1)
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
            DispatchQueue.main.async {
                guard allowed else { self.busy = false; failure("record", "Microphone access is disabled. Enable fesReview in System Settings → Privacy & Security → Microphone.", id: id); return }
                do {
                    let image = try self.exactFrame(target)
                    self.player?.seek(to: self.times[self.selected], toleranceBefore: .zero, toleranceAfter: .zero)
                    let url = URL(fileURLWithPath: audio)
                    let recorder = try AVAudioRecorder(url: url, settings: [
                        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
                    ])
                    recorder.delegate = self
                    guard recorder.prepareToRecord(), recorder.record() else { throw ReviewError("Cannot start the microphone recorder.") }
                    self.startLive(id: id)
                    self.recorder = recorder; self.recordingID = id; self.recordingURL = url; self.busy = false
                    self.sendFrame(image)
                    emit(["event": "recording", "id": id, "anchor": self.anchor(self.selected)])
                } catch { self.busy = false; failure("record", error.localizedDescription, id: id) }
            }
        }
    }
    func startLive(id: String) {
        if #available(macOS 26.0, *) {
            let session = LiveModern(id: id); live = session
            Task { @MainActor in await session.start() }
        } else {
            let session = LiveLegacy(id: id); live = session
            session.start()
        }
    }
    func stopLive() { live?.stop(); live = nil }
    func stopRecording() {
        guard let id = recordingID, let url = recordingURL else { return }
        stopLive()
        recorder?.stop(); recorder = nil; recordingID = nil; recordingURL = nil
        // Finalize and sync the WAV before notifying Rust or beginning transcription.
        do {
            let file = try FileHandle(forWritingTo: url)
            try file.synchronize()
            try file.close()
        } catch { failure("record", "Could not sync recording: \(error.localizedDescription)", id: id); return }
        emit(["event": "recorded", "id": id])
        enqueueTranscription(id: id, url: url)
    }
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { guard self.recorder === recorder else {return}; self.recordingFailed(error?.localizedDescription ?? "Audio recording failed.") }
    }
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        if !flag { DispatchQueue.main.async { guard self.recorder === recorder else {return}; self.recordingFailed("Audio recording ended unexpectedly; any recorded audio is retained.") } }
    }
    func recordingFailed(_ message: String) {
        guard let id = recordingID else { return }
        stopLive()
        recordingID = nil; recordingURL = nil
        recorder?.stop(); recorder = nil
        failure("record", message, id: id)
    }
    func enqueueTranscription(id: String, url: URL) {
        guard !transcriptionQueue.contains(where: { $0.0 == id }) else { return }
        transcriptionQueue.append((id, url)); runNextTranscription()
    }
    func runNextTranscription() {
        guard !transcribing, !transcriptionQueue.isEmpty else { return }
        transcribing = true
        let (id, url) = transcriptionQueue.removeFirst()
        Task { @MainActor in
            do {
                let text: String
                if #available(macOS 26.0, *) {
                    text = try await transcribeModern(url) {
                        emit(["event": "transcription_status", "id": id, "message": "Downloading speech model…"])
                    }
                } else {
                    text = try await transcribeLegacy(url)
                }
                emit(["event": "transcript", "id": id, "text": text])
            } catch { failure("transcribe", error.localizedDescription, id: id) }
            self.transcribing = false; self.runNextTranscription()
        }
    }
    func handle(_ command: [String: Any]) {
        let name = command["command"] as? String ?? ""
        switch name {
        case "open": if let path = command["path"] as? String { open(path) }
        case "poll": poll()
        case "pause": player?.pause(); sendFrame()
        case "play":
            if recordingID == nil && !busy, let player {
                if let asset, player.currentTime().seconds >= asset.duration.seconds - 0.001 {
                    player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                        if finished { DispatchQueue.main.async { player.play() } }
                    }
                } else { player.play() }
            }
        case "seek":
            if let seconds = command["seconds"] as? Double, seconds.isFinite { seekFrame(index(at: CMTime(seconds: seconds, preferredTimescale: 600000))) }
        case "frame": if let index = command["frame_index"] as? Int { seekFrame(index) }
        case "step": if let delta = command["delta"] as? Int { seekFrame((pendingTarget ?? selected) + max(-1, min(1, delta))) }
        case "jump":
            if let delta = command["seconds"] as? Double, delta.isFinite, !times.isEmpty {
                let from = times[pendingTarget ?? selected]
                seekFrame(index(at: CMTimeAdd(from, CMTime(seconds: delta, preferredTimescale: 600000))))
            }
        case "screenshot":
            if let id = command["id"] as? String, let frame = command["frame_index"] as? Int, let path = command["path"] as? String {
                screenshot(id: id, frame: frame, path: path)
            }
        case "record":
            if let id = command["id"] as? String, let frame = command["frame_index"] as? Int, let audio = command["audio"] as? String {
                record(id: id, frame: frame, audio: audio)
            }
        case "stop_record": stopRecording()
        case "transcribe":
            if let id = command["id"] as? String, let audio = command["audio"] as? String { enqueueTranscription(id: id, url: URL(fileURLWithPath: audio)) }
        default: failure("protocol", "Unknown media command: \(name)")
        }
    }
}

let service = MediaService()
// NSApplication establishes the native application context for TCC dialogs.
let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        guard let data = line.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        DispatchQueue.main.async { service.handle(object) }
    }
    DispatchQueue.main.async { service.recorder?.stop(); exit(0) }
}
application.run()
