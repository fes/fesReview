import AVFoundation
import SwiftUI

struct SharedArchive: Identifiable {
    let id = UUID()
    let url: URL
    let size: UInt64
    let sha256: String
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file) }
}

struct FrameEdit: Identifiable {
    let id = UUID()
    let note: Note
    let image: UIImage
    var original: String? { note.original_screenshot ?? note.screenshot }

    static func capture(_ video: URL, at anchor: Anchor) async throws -> UIImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let result = try await generator.image(at: anchor.time)
        guard result.actualTime == anchor.time else { throw ReviewError("Couldn’t capture the exact frame.") }
        return UIImage(cgImage: result.image)
    }
}

@MainActor
final class Session: NSObject, ObservableObject, AVAudioRecorderDelegate {
    let cut: Cut
    let times: [CMTime]
    let player: AVPlayer
    var takeTitle: String?
    @Published private(set) var review: Review
    @Published private(set) var frame = 0
    @Published private(set) var playing = false
    @Published private(set) var recording: UUID?
    @Published private(set) var preparing = false
    @Published private(set) var savingImage = false
    @Published private(set) var busy: String?
    @Published private(set) var downloading = false
    @Published var problem: String?
    @Published var archive: SharedArchive?
    @Published var driveUpload: SharedArchive?
    private var recorder: AVAudioRecorder?
    private var preview: AVAudioPlayer?
    private var observer: Any?
    @Published private var pending = [UUID]()
    private struct DeletedNote {
        var note: Note
        let index: Int
        let wasFocused: Bool
    }
    @Published private var deleted: [DeletedNote] = []
    var canDelete: Bool { !locked && !savingImage }
    var lastDeleted: Note? { deleted.last?.note }

    private var dirty = false
    private var generation = 0
    @Published private var focusedNote: UUID?

    var currentNote: Note? {
        if let focusedNote,
            let note = review.notes.first(where: { $0.id == focusedNote && $0.anchor.frame_index == frame })
        {
            return note
        }
        return review.notes.last(where: { $0.anchor.frame_index == frame && $0.markup != nil })
            ?? review.notes.last(where: { $0.anchor.frame_index == frame })
    }
    private var inBackground = false

    var locked: Bool { recording != nil || preparing || busy != nil }
    var canTransfer: Bool { !locked && !savingImage && pending.isEmpty }
    var anchor: Anchor { Anchor(times, frame) }

    init(_ cut: Cut, _ review: Review, _ times: [CMTime], previewItem: AVPlayerItem? = nil) {
        self.cut = cut
        self.review = review
        self.times = times
        player = previewItem.map { AVPlayer(playerItem: $0) } ?? AVPlayer(url: cut.video)
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                self.syncPosition()
                if self.player.timeControlStatus == .paused { self.playing = false }
            }
        }
        seek(cut.resumeFrame)
    }

    func close() -> Bool {
        guard canTransfer, !dirty || save() else { return false }
        pause()
        cut.rememberFrame(frame)
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        discardUndo(for: deleted.map { $0.note })
        return true
    }

    func background(_ inactive: Bool) {
        inBackground = inactive
        guard inactive else { return }
        pause()
        cut.rememberFrame(frame)
        if recording != nil { stopRecording(interrupted: true) }
        if dirty { save() }
    }

    private func syncPosition() {
        let now = player.currentTime()
        if now.isNumeric { frame = presentationIndex(times, at: now) }
    }

    func pause() {
        preview?.stop()
        player.pause()
        if playing { syncPosition() }
        playing = false
    }

    func toggle() {
        guard !locked else { return }
        if playing {
            pause()
            seek(frame)
            return
        }
        preview?.stop()
        if frame == times.count - 1 { seek(0) }
        playing = true
        player.play()
    }

    func seek(_ index: Int, noteID: UUID? = nil) {
        guard !locked else { return }
        pause()
        focusedNote = noteID
        frame = min(max(0, index), times.count - 1)
        generation += 1
        let ticket = generation
        player.seek(to: times[frame], toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.generation == ticket, !finished else { return }
                self.problem =
                    self.player.currentItem?.error?.localizedDescription ?? "Unable to display this frame."
            }
        }
    }

    func jump(_ seconds: Int64) {
        pause()
        seek(presentationIndex(times, at: anchor.time + CMTime(value: seconds, timescale: 1)))
    }

    @discardableResult private func save() -> Bool {
        do {
            try review.save(to: cut.folder)
            dirty = false
            return true
        } catch {
            dirty = true
            problem = "Couldn’t save changes. Free up space and retry. \(error.localizedDescription)"
            return false
        }
    }

    func change(_ id: UUID, _ edit: (inout Note) -> Void) {
        guard let i = review.notes.firstIndex(where: { $0.id == id }) else { return }
        edit(&review.notes[i])
        save()
    }

    // Commit the new manifest before changing the list or its undo history.
    private func commitNotes(_ updated: Review) -> Bool {
        do {
            try updated.save(to: cut.folder)
            review = updated
            dirty = false
            return true
        } catch {
            problem = "Couldn’t save the note change. " + error.localizedDescription
            return false
        }
    }

    func deleteNote(_ id: UUID) {
        guard canDelete, let index = review.notes.firstIndex(where: { $0.id == id }) else { return }
        var updated = review
        let note = updated.notes.remove(at: index)
        guard commitNotes(updated) else { return }
        if !note.audio.isEmpty, preview?.url == cut.folder.appendingPathComponent(note.audio) {
            preview?.stop()
            preview = nil
        }
        deleted.append(DeletedNote(note: note, index: index, wasFocused: focusedNote == id))
        if focusedNote == id { focusedNote = nil }
    }

    func undoDelete() {
        guard canDelete, let entry = deleted.last else { return }
        var updated = review
        updated.notes.insert(entry.note, at: min(entry.index, updated.notes.count))
        guard commitNotes(updated) else { return }
        deleted.removeLast()
        if entry.wasFocused && entry.note.anchor.frame_index == frame { focusedNote = entry.note.id }
    }

    private func discardUndo(for notes: [Note]) {
        guard !notes.isEmpty else { return }
        let ids = Set(notes.map(\.id))
        deleted.removeAll { ids.contains($0.note.id) }
        let retained = Set((review.notes + deleted.map { $0.note }).flatMap(\.attachments))
        for path in Set(notes.flatMap(\.attachments)).subtracting(retained) {
            try? FileManager.default.removeItem(at: cut.folder.appendingPathComponent(path))
        }
    }

    func addText() -> UUID {
        pause()
        seek(frame)
        let note = Note(anchor)
        review.notes.append(note)
        focusedNote = note.id
        save()
        return note.id
    }

    func screenshot(newNote: Bool = false) {
        guard !preparing, !savingImage, busy == nil else { return }
        pause()
        if recording == nil { seek(frame) }
        let target = anchor
        let id =
            recording ?? (newNote ? nil : review.notes.last(where: { $0.anchor.frame_index == frame && $0.screenshot == nil })?.id)
        if let id, review.notes.first(where: { $0.id == id })?.screenshot != nil {
            problem = "This note already has a still of this frame."
            return
        }
        savingImage = true
        Task {
            defer { savingImage = false }
            do {
                let path = "frames/\(UUID().uuidString.lowercased()).png"
                let url = cut.folder.appendingPathComponent(path)
                let video = cut.video
                try await Task.detached {
                    guard let data = try await FrameEdit.capture(video, at: target).pngData() else {
                        throw ReviewError("Couldn’t encode the frame.")
                    }
                    try data.write(to: url, options: .atomic)
                }.value
                if let id {
                    change(id) { $0.screenshot = path }
                } else {
                    var note = Note(target)
                    note.screenshot = path
                    review.notes.append(note)
                    save()
                }
            } catch { problem = error.localizedDescription }
        }
    }

    func prepareMarkup(for noteID: UUID? = nil, newNote: Bool = false) async throws -> FrameEdit {
        guard !preparing, busy == nil, !savingImage else { throw ReviewError("Wait for frame capture to finish.") }
        pause()
        let note: Note
        if let id = recording ?? noteID {
            guard let existing = review.notes.first(where: { $0.id == id }) else {
                throw ReviewError("Note not found.")
            }
            note = existing
        } else {
            note = newNote ? Note(anchor) : (currentNote ?? Note(anchor))
        }
        if recording == nil { seek(note.anchor.frame_index, noteID: note.id) }
        busy = "Opening frame…"
        defer { busy = nil }
        let image = try await FrameEdit.capture(cut.video, at: note.anchor)
        return FrameEdit(note: note, image: image)
    }

    // Render to fresh files first. Only publish paths after the complete manifest succeeds.
    func saveMarkup(_ edit: FrameEdit, marks: [Mark]) async throws {
        guard marks != (edit.note.markup ?? []) else { return }
        guard !savingImage, busy == nil else { throw ReviewError("A frame is already being saved.") }
        savingImage = true
        defer { savingImage = false }
        let folder = cut.folder
        let newOriginal = edit.original == nil ? "frames/\(UUID().uuidString.lowercased()).png" : nil
        let original = edit.original ?? newOriginal
        let rendered = marks.isEmpty ? nil : "frames/\(UUID().uuidString.lowercased()).png"
        do {
            try await Task.detached {
                if let newOriginal {
                    guard let data = edit.image.pngData() else {
                        throw ReviewError("Couldn’t encode the original frame.")
                    }
                    try data.write(to: folder.appendingPathComponent(newOriginal), options: .atomic)
                }
                if let rendered {
                    try MarkGeometry.png(edit.image, marks: marks).write(
                        to: folder.appendingPathComponent(rendered), options: .atomic)
                }
            }.value
            // Transcription may have finished while the editor was open.
            var updated = review
            let index = updated.notes.firstIndex { $0.id == edit.note.id }
            var note = index.map { updated.notes[$0] } ?? edit.note
            note.markup = marks.isEmpty ? nil : marks
            note.screenshot = rendered ?? original
            note.original_screenshot = marks.isEmpty ? nil : original
            if let index { updated.notes[index] = note } else { updated.notes.append(note) }
            try updated.save(to: folder)
            review = updated
            focusedNote = note.id
            dirty = false
            if edit.note.markup != nil, let previous = edit.note.screenshot,
                !updated.notes.contains(where: { $0.attachments.contains(previous) }),
                !deleted.contains(where: { $0.note.attachments.contains(previous) })
            {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(previous))
            }
        } catch {
            for path in [newOriginal, rendered].compactMap({ $0 }) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(path))
            }
            throw error
        }
    }

    func dictate() {
        if recording != nil {
            stopRecording()
            return
        }
        guard !locked else { return }
        pause()
        seek(frame)
        let target = anchor
        preparing = true
        Task {
            defer { preparing = false }
            guard await AVAudioApplication.requestRecordPermission() else {
                problem = "Allow microphone access in Settings to record a voice note."
                return
            }
            guard !inBackground else { return }
            let audio = AVAudioSession.sharedInstance()
            do {
                try audio.setCategory(
                    .playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try audio.setActive(true)
                let note = Note(target, voice: true)
                let url = cut.folder.appendingPathComponent(note.audio)
                let capture = try AVAudioRecorder(
                    url: url,
                    settings: [
                        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                    ])
                capture.delegate = self
                review.notes.append(note)
                guard save() else {
                    review.notes.removeLast()
                    restorePlayback()
                    return
                }
                guard capture.prepareToRecord(), capture.record() else {
                    change(note.id) {
                        $0.audio = ""
                        $0.finish(.failure(ReviewError("Microphone unavailable.")))
                    }
                    throw ReviewError("Couldn’t start recording.")
                }
                recorder = capture
                focusedNote = note.id
                recording = note.id
            } catch {
                restorePlayback()
                problem = error.localizedDescription
            }
        }
    }

    private func restorePlayback() {
        let audio = AVAudioSession.sharedInstance()
        try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        try? audio.setCategory(.playback, mode: .moviePlayback)
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in if self.recorder === recorder { self.stopRecording(interrupted: true) } }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in if self.recorder === recorder { self.stopRecording(interrupted: true) } }
    }

    func stopRecording(interrupted: Bool = false) {
        guard let id = recording, let capture = recorder else { return }
        recording = nil
        recorder = nil
        capture.stop()
        restorePlayback()
        guard FileManager.default.fileExists(atPath: capture.url.path) else {
            change(id) {
                $0.audio = ""
                $0.finish(.failure(ReviewError("No audio was saved.")))
            }
            return
        }
        if interrupted {
            change(id) {
                $0.state = .interrupted
                $0.error = "Recording interrupted. Check audio or retry."
            }
        } else {
            transcribe(id)
        }
    }

    func listen(_ note: Note) {
        guard !locked else { return }
        if let preview, preview.isPlaying,
            preview.url?.lastPathComponent == (note.audio as NSString).lastPathComponent
        {
            preview.stop()
            return
        }
        pause()
        do {
            preview = try AVAudioPlayer(contentsOf: cut.folder.appendingPathComponent(note.audio))
            if preview?.play() != true { throw ReviewError("Unable to play audio.") }
        } catch { problem = error.localizedDescription }
    }

    // Recognition may finish after deletion, or after the user has already undone it.
    func finishTranscription(_ id: UUID, _ result: Result<String, Error>) {
        if let index = deleted.firstIndex(where: { $0.note.id == id }) {
            deleted[index].note.finish(result)
        } else {
            change(id) { $0.finish(result) }
        }
    }

    func transcribe(_ id: UUID) {
        guard !pending.contains(id), review.notes.contains(where: { $0.id == id }) else { return }
        change(id) {
            $0.state = .transcribing
            $0.error = nil
        }
        pending.append(id)
        guard pending.count == 1 else { return }
        Task {
            while let next = pending.first {
                defer {
                    pending.removeFirst()
                    downloading = false
                }
                guard
                    let note = review.notes.first(where: { $0.id == next })
                        ?? deleted.first(where: { $0.note.id == next })?.note
                else { continue }
                let url = cut.folder.appendingPathComponent(note.audio)
                do {
                    let text: String
                    if #available(iOS 26, *) {
                        text = try await transcribeModern(url) { self.downloading = true }
                    } else {
                        text = try await transcribeLegacy(url)
                    }
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ReviewError("No speech detected. The recording is saved.")
                    }
                    finishTranscription(next, .success(text))
                } catch { finishTranscription(next, .failure(error)) }
            }
        }
    }

    struct FolderPrompt {
        let title: String
        let detail: String
        let saving: Bool
        var conflict: VideoFolder?
        var zipConflict: ReviewZIP?
        var importingCopy = false
    }

    @Published var fileRequest: FileRequest?
    @Published private(set) var reviewZIP: ReviewZIP?
    @Published var folderPrompt: FolderPrompt?
    @Published var folderNotice: String?
    @Published private(set) var location: VideoFolder?
    private(set) var suggestedFolder: URL?
    private(set) var movieName = ""

    func checkOnOpen(imported: URL?, chosen: VideoFolder?, copiedMovie: Bool = false) {
        movieName = chosen?.movie ?? imported?.lastPathComponent ?? cut.folderLink?.movie ?? cut.source.path
        suggestedFolder = copiedMovie ? nil : chosen?.directory ?? imported?.deletingLastPathComponent()
        if let chosen {
            checkFolder(chosen, saving: false)
            return
        }
        if let link = cut.zipLink {
            busy = "Finding linked review…"
            Task {
                let transfer = BackgroundTransfer.hold("Resolve review files")
                defer { transfer.finish() }
                do {
                    let file = try await Task.detached { try link.resolve() }.value
                    busy = nil
                    checkZIP(file)
                } catch {
                    busy = nil
                    zipError(error)
                }
            }
            return
        }
        let cut = cut
        let movie = movieName
        busy = "Checking video folder…"
        Task {
            let transfer = BackgroundTransfer.hold("Resolve video folder")
            defer { transfer.finish() }
            let resolved = await Task.detached { () -> VideoFolder? in
                let saved = try? cut.folderLink?.resolve()
                guard !copiedMovie, let imported else { return saved }
                let parent = imported.deletingLastPathComponent()
                let candidate = VideoFolder(directory: parent, movie: movie)
                if let saved, saved.sameLocation(as: candidate) { return saved }
                if (try? FileManager.default.contentsOfDirectory(atPath: parent.path))?.contains(movie) == true {
                    return candidate
                }
                return nil
            }.value
            busy = nil
            if let resolved {
                checkFolder(resolved, saving: false)
            } else if imported != nil || cut.folderLink != nil
                || !UserDefaults.standard.bool(forKey: localPreference)
            {
                folderPrompt = FolderPrompt(
                    title: "Link the video folder?",
                    detail:
                        "Choose the folder containing “\(movie)”. If Google Drive is greyed out, use Google Drive or Files to open or save a review package.",
                    saving: false)
            }
        }
    }

    private var localPreference: String { "localOnly." + cut.source.sha256 }

    func workLocally() {
        reviewZIP = nil
        location = nil
        if cut.folderLink == nil { UserDefaults.standard.set(true, forKey: localPreference) }
    }

    func checkFolder(_ target: VideoFolder, saving: Bool, keepBoth: Bool = false) {
        guard canTransfer, !dirty || save() else { return }
        pause()
        folderNotice = nil
        suggestedFolder = target.directory
        busy = saving ? "Saving beside video…" : "Checking video folder…"
        Task {
            defer { busy = nil }
            do {
                let result = try await BackgroundTransfer.run("Sync review folder") { [cut, review, times] in
                    try target.sync(cut, local: review, times: times, saving: saving, keepBoth: keepBoth)
                }
                adopt(result.review)
                location = target
                reviewZIP = nil
                movieName = target.movie
                UserDefaults.standard.removeObject(forKey: localPreference)
                if !result.remembered {
                    folderNotice = result.message + " You may need to choose this folder next time."
                } else {
                    folderNotice = result.message
                }
            } catch is VideoFolder.Conflict {
                folderPrompt = FolderPrompt(
                    title: "This note changed in both places",
                    detail:
                        "Keep both edits as separate notes? If one copy was deleted, the edited copy will be kept.",
                    saving: saving, conflict: target)
            } catch {
                let failure = error as? VideoFolder.WriteFailure
                if let failure { adopt(failure.review) }
                if location?.sameLocation(as: target) != true { location = nil }
                folderPrompt = FolderPrompt(
                    title: saving ? "Couldn’t save beside the video" : "Couldn’t check the video folder",
                    detail: (failure?.cause ?? error).localizedDescription
                        + " Your notes are saved on this device.",
                    saving: saving)
            }
        }
    }

    private func zipError(_ error: Error) {
        folderPrompt = FolderPrompt(
            title: "Couldn’t access the linked review",
            detail: error.localizedDescription
                + " Your local notes are safe. Choose Google Drive or Files to import or save a copy.",
            saving: false)
    }

    func checkZIP(_ file: ReviewZIP, saving: Bool = false, importingCopy: Bool = false, keepBoth: Bool = false) {
        guard canTransfer, !dirty || save() else { return }
        pause()
        busy = saving ? "Saving linked review…" : "Checking linked review…"
        Task {
            defer { busy = nil }
            do {
                let result = try await BackgroundTransfer.run("Sync review ZIP") { [cut, review, times] in
                    try file.sync(
                        cut, local: review, times: times, saving: saving, importingCopy: importingCopy,
                        keepBoth: keepBoth)
                }
                adopt(result.review)
                if !importingCopy {
                    location = nil
                    reviewZIP = file
                }
                folderNotice =
                    result.message
                    + (result.remembered || importingCopy ? "" : " You may need to select it again next time.")
            } catch is VideoFolder.Conflict {
                folderPrompt = FolderPrompt(
                    title: "This note changed in both places",
                    detail:
                        "Keep both edits as separate notes? If one copy was deleted, the edited copy will be kept.",
                    saving: saving, zipConflict: file, importingCopy: importingCopy)
            } catch {
                let failure = error as? VideoFolder.WriteFailure
                if let failure { adopt(failure.review) }
                zipError(failure?.cause ?? error)
            }
        }
    }

    private func adopt(_ updated: Review) {
        let live = Set(updated.notes.map(\.id))
        let removed = Set(review.notes.flatMap(\.attachments))
            .subtracting(updated.notes.flatMap(\.attachments))
            .subtracting(deleted.flatMap { $0.note.attachments })
        review = updated
        discardUndo(for: deleted.map { $0.note }.filter { live.contains($0.id) })
        for path in removed { try? FileManager.default.removeItem(at: cut.folder.appendingPathComponent(path)) }
        if let focusedNote, !live.contains(focusedNote) { self.focusedNote = nil }
    }

    func openedPackage(_ name: String) {
        movieName = cut.source.path
        folderNotice = "Opened " + name + ". Edits autosave on this device."
    }

    func checkExport(_ file: SharedArchive, at destination: URL?) {
        guard let destination else {
            folderNotice = "Save cancelled. Your export is in fesReview → Exports."
            return
        }
        folderNotice = "Checking the copy in Files…"
        Task {
            do {
                let matches = try await BackgroundTransfer.run("Verify Files copy") {
                    try coordinatedRead(destination) { url in
                        let saved = try Source.identify(Review.regularFile(url), name: url.lastPathComponent)
                        return saved.sha256 == file.sha256 && saved.size_bytes == file.size
                    }
                }
                if matches {
                    folderNotice = "The Files copy matches. Check Drive for upload status."
                } else {
                    problem =
                        "The Files copy differs from your export. Upload the verified file from fesReview → Exports using the Drive app."
                }
            } catch {
                folderNotice = "Couldn’t verify the Files copy. Check Drive or upload from fesReview → Exports."
            }
        }
    }

    enum Destination { case share, files, drive, shareZIP, filesZIP }
    func prepareFeedback() -> Bool {
        pause()
        return canTransfer && (!dirty || save())
    }

    func transfer(importing origin: URL? = nil, destination: Destination = .share) {
        guard canTransfer, !dirty || save() else { return }
        pause()
        busy = origin == nil ? "Preparing review package…" : "Reading notes…"
        Task {
            defer { busy = nil }
            let (cut, review, times) = (self.cut, self.review, self.times)
            do {
                if let origin {
                    let merged = try await BackgroundTransfer.run("Import review") {
                        try coordinatedRead(origin) { folder in
                            let incoming = try Review.load(folder, matching: cut.source, times: times)
                            return try review.merging(incoming, from: folder, into: cut.folder)
                        }
                    }
                    adopt(merged)
                } else {
                    let file = try await BackgroundTransfer.run("Prepare review ZIP") {
                        try cut.prepareExport(
                            review, zipCopy: destination == .shareZIP || destination == .filesZIP)
                    }
                    switch destination {
                    case .files, .filesZIP: fileRequest = FileRequest(.export(file))
                    case .share, .shareZIP: archive = file
                    case .drive: driveUpload = file
                    }
                }
            } catch { problem = error.localizedDescription }
        }
    }
}
