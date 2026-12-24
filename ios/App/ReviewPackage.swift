import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

// A received package is a snapshot. Keep it independent of any existing folder or
// ZIP sync baseline, including when the file is an older export from this device.
final class ReviewPackage: Identifiable, @unchecked Sendable {
    let name: String
    let directory: URL
    let review: Review
    var movie: String { (review.source.path as NSString).lastPathComponent }

    init(_ url: URL) throws {
        guard url.isFileURL, ["fesrev", "zip"].contains(url.pathExtension.lowercased()) else {
            throw ReviewError("Choose a .fesrev file or a fesReview ZIP.")
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        do {
            let contents = try coordinatedRead(url) { try ReviewZIP.unpack($0, into: temp, updating: false) }
            for note in contents.notes {
                guard note.timestamp_seconds.isFinite, (0...8_640_000).contains(note.timestamp_seconds),
                    note.anchor.frame_index >= 0, note.anchor.timescale > 0, note.anchor.value >= 0
                else {
                    throw ReviewError("Invalid frame position in the review.")
                }
            }
            directory = temp
            review = contents
            name = url.lastPathComponent
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    struct Match {
        let cut: Cut
        let local: Review
        let times: [CMTime]
        let changes: Reconciliation
        var needsConfirmation: Bool { !local.notes.isEmpty && !changes.pull.isEmpty }
    }

    func match(_ movieURL: URL, existing: Cut? = nil) async throws -> Match {
        let (cut, local, times) = try await Cut.open(movieURL, existing: existing, expecting: review.source)
        let incoming = try Review.load(directory, matching: cut.source, times: times)
        let plan = try Reconciliation(
            local: local, remote: incoming,
            here: local.signatures(in: cut.folder), there: incoming.signatures(in: directory),
            base: [:], keepBoth: true)
        return Match(cut: cut, local: local, times: times, changes: plan)
    }

    func merge(_ match: Match) throws -> Review {
        guard !match.changes.pull.isEmpty else { return match.local }
        let current = try Review.load(match.cut.folder, matching: match.cut.source, times: match.times)
        guard current.notes == match.local.notes else {
            throw ReviewError("Local notes changed. Reopen the package to compare again.")
        }
        return try current.applying(
            match.changes.localNotes, taking: match.changes.pull, from: directory, into: match.cut.folder)
    }
}

struct PackagePreview: View {
    let package: ReviewPackage
    let locate: () -> Void
    let close: () -> Void
    @State private var player: AVAudioPlayer?
    @State private var playing: UUID?
    @State private var error: String?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(package.movie).font(.headline)
                    Text(
                        "The movie is separate. You can review the notes here or choose the original movie for frame-by-frame playback."
                    ).foregroundStyle(.secondary)
                    Button {
                        stop()
                        locate()
                    } label: {
                        Label("Locate Original Movie", systemImage: "film")
                    }
                }
                Section("\(package.review.notes.count) notes") {
                    ForEach(package.review.notes) { note in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(timecode(note.timestamp_seconds)).font(.subheadline.monospacedDigit())
                                    .foregroundStyle(Color.accent)
                                Spacer()
                                if !note.audio.isEmpty {
                                    Button {
                                        listen(note)
                                    } label: {
                                        Image(
                                            systemName: playing == note.id
                                                ? "stop.circle.fill" : "play.circle.fill"
                                        )
                                        .font(.title).frame(width: 44, height: 44)
                                    }.buttonStyle(.borderless).accessibilityLabel(
                                        playing == note.id ? "Stop recording" : "Play recording")
                                }
                            }
                            if !note.transcript.isEmpty { Text(note.transcript).textSelection(.enabled) }
                            if let image = note.screenshot {
                                MarkedStill(url: package.directory.appendingPathComponent(image))
                                    .aspectRatio(16 / 9, contentMode: .fit).frame(maxHeight: 300)
                            }
                        }.padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("Review package").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Library") {
                        stop()
                        close()
                    }
                }
            }
            .alert("Recording unavailable", isPresented: .constant(error != nil)) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
            .onDisappear { stop() }
            .onChange(of: phase) { _, phase in if phase != .active { stop() } }
            .task(id: playing) {
                guard let player else { return }
                while player.isPlaying && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(250)) }
                if !Task.isCancelled && self.player === player { stop() }
            }
        }
    }

    private func stop() {
        player?.stop()
        player = nil
        playing = nil
    }
    private func listen(_ note: Note) {
        let same = playing == note.id
        stop()
        if same { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            let sound = try AVAudioPlayer(contentsOf: package.directory.appendingPathComponent(note.audio))
            guard sound.play() else { throw ReviewError("Couldn’t play this recording.") }
            player = sound
            playing = note.id
        } catch { self.error = error.localizedDescription }
    }
}
