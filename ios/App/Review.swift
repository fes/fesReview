import AVFoundation
import CryptoKit
import Foundation

struct Source: Codable {
    let path: String
    let sha256: String
    let size_bytes: UInt64

    static func identify(_ url: URL, name: String) throws -> Source {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var size: UInt64 = 0
        while let chunk = try file.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            size += UInt64(chunk.count)
            hash.update(data: chunk)
        }
        return Source(
            path: name, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(), size_bytes: size)
    }
}

struct Anchor: Codable, Equatable {
    let value: Int64
    let timescale: Int32
    let frame_index: Int

    init(_ times: [CMTime], _ index: Int) {
        frame_index = index
        value = times[index].value
        timescale = times[index].timescale
    }

    var time: CMTime { CMTime(value: value, timescale: timescale) }
}

struct Note: Identifiable, Codable, Equatable {
    enum State: String, Codable { case recording, transcribing, ready, failed, interrupted }
    var id: UUID
    let anchor: Anchor
    let timestamp_seconds: Double
    var transcript: String
    var edited: Bool
    var state: State
    var audio: String
    var screenshot: String?
    var original_screenshot: String?
    var markup: [Mark]?
    var error: String?

    var attachments: [String] {
        [audio, screenshot, original_screenshot].compactMap { $0 }.filter { !$0.isEmpty }
    }

    init(_ anchor: Anchor, voice: Bool = false) {
        id = UUID()
        self.anchor = anchor
        timestamp_seconds = anchor.time.seconds
        transcript = ""
        edited = false
        state = voice ? .recording : .ready
        audio = voice ? "audio/\(id.uuidString.lowercased()).wav" : ""
    }

    mutating func finish(_ result: Result<String, Error>) {
        switch result {
        case .success(let text):
            if !edited { transcript = text }
            state = .ready
            error = nil
        case .failure(let failure):
            state = .failed
            error = failure.localizedDescription
        }
    }
}

struct Review: Codable {
    var schema_version = 1
    var source: Source
    var notes: [Note] = []

    static func load(_ folder: URL, matching source: Source, times: [CMTime]) throws -> Review {
        let file = try regularFile(folder.appendingPathComponent("review.json"))
        var data = try JSONDecoder().decode(Review.self, from: Data(contentsOf: file))
        guard data.schema_version == 1 else { throw ReviewError("Unsupported review version.") }
        guard data.source.sha256 == source.sha256, data.source.size_bytes == source.size_bytes else {
            throw ReviewError("This review belongs to a different cut. Choose the original video.")
        }
        data.source = source
        var ids = Set<UUID>()
        for i in data.notes.indices {
            let note = data.notes[i]
            let a = note.anchor
            guard ids.insert(note.id).inserted, times.indices.contains(a.frame_index),
                a.timescale > 0, a.value >= 0, a.time == times[a.frame_index]
            else {
                throw ReviewError("Invalid note or mismatched frame in review.")
            }
            if !note.audio.isEmpty { try validate(note.audio, in: "audio", type: "wav") }
            if let image = note.screenshot { try validate(image, in: "frames", type: "png") }
            if let marks = note.markup {
                try Mark.validate(marks)
                guard let original = note.original_screenshot, let image = note.screenshot, image != original
                else {
                    throw ReviewError("Missing clean or marked frame.")
                }
                try validate(original, in: "frames", type: "png")
            } else if note.original_screenshot != nil {
                throw ReviewError("Missing frame markup.")
            }
            if note.state == .recording || note.state == .transcribing {
                data.notes[i].state = .interrupted
                data.notes[i].error = "Interrupted. Retry with the saved recording."
                if !FileManager.default.fileExists(atPath: folder.appendingPathComponent(note.audio).path) {
                    data.notes[i].audio = ""
                    data.notes[i].error = "Recording interrupted before audio was saved."
                }
            }
        }
        return data
    }

    private static func validate(_ path: String, in directory: String, type: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == directory, parts[1].hasSuffix(".\(type)"),
            !path.contains("\\"), !path.contains("\0")
        else {
            throw ReviewError("Unsafe review attachment path.")
        }
    }

    static func regularFile(_ url: URL) throws -> URL {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else {
            throw ReviewError("Review files must be regular files.")
        }
        return url
    }

    func save(to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: folder.appendingPathComponent("review.json"), options: .atomic)
    }

    // Copy only referenced files. Generate fresh paths so imports never overwrite local media.
    func merging(_ incoming: Review, from origin: URL, into folder: URL) throws -> Review {
        var updated = self
        var added = Set<UUID>()
        for note in incoming.notes {
            if let old = notes.first(where: { $0.id == note.id }) {
                guard old.anchor == note.anchor, old.transcript == note.transcript, old.markup == note.markup,
                    old.audio.isEmpty == note.audio.isEmpty, (old.screenshot == nil) == (note.screenshot == nil)
                else {
                    throw ReviewError(
                        "This note has different edits on each device. Export your local review first.")
                }
                continue
            }
            added.insert(note.id)
            updated.notes.append(note)
        }
        return try updated.copyingAttachments(for: added, from: origin, into: folder)
    }

    func copyingAttachments(
        for ids: Set<UUID>, from origin: URL, into folder: URL,
        reusing existing: [UUID: Note] = [:]
    ) throws -> Review {
        var updated = self
        var created: [URL] = []
        func copy(_ path: String, directory: String, ext: String, previous: String?) throws -> String {
            let parent = origin.appendingPathComponent(directory)
            let info = try parent.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else {
                throw ReviewError("Invalid attachment directory.")
            }
            let file = try Self.regularFile(origin.appendingPathComponent(path))
            // Text-only edits should leave audio and stills at their original paths.
            if let previous, !previous.isEmpty,
                FileManager.default.contentsEqual(
                    atPath: file.path, andPath: folder.appendingPathComponent(previous).path)
            {
                return previous
            }
            let name = "\(directory)/\(UUID().uuidString.lowercased()).\(ext)"
            let target = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: file, to: target)
            created.append(target)
            return name
        }
        do {
            for index in notes.indices where ids.contains(notes[index].id) {
                var note = notes[index]
                let old = existing[note.id]
                if !note.audio.isEmpty {
                    note.audio = try copy(note.audio, directory: "audio", ext: "wav", previous: old?.audio)
                }
                if let image = note.screenshot {
                    note.screenshot = try copy(image, directory: "frames", ext: "png", previous: old?.screenshot)
                }
                if let original = note.original_screenshot {
                    note.original_screenshot = try copy(
                        original, directory: "frames", ext: "png", previous: old?.original_screenshot)
                }
                updated.notes[index] = note
            }
            try updated.save(to: folder)
            return updated
        } catch {
            for url in created { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }
}

struct Cut: Identifiable {
    let root: URL
    let source: Source
    let count: Int
    let modified: Date
    var id: URL { root }
    var projectVideo: URL? = nil
    var video: URL {
        if let projectVideo { return projectVideo }
        let expected = root.appendingPathComponent("movie." + (source.path as NSString).pathExtension)
        if FileManager.default.fileExists(atPath: expected.path) { return expected }
        // The same bytes can be reimported under a different filename or extension.
        return (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?
            .first { ["movie.mov", "movie.mp4", "movie.m4v"].contains($0.lastPathComponent.lowercased()) }
            ?? expected
    }
    var workingURL: URL? = nil
    var folder: URL { workingURL ?? root.appendingPathComponent("review") }

    static var library: URL { URL.applicationSupportDirectory.appendingPathComponent("Cuts") }

    static func recent() -> [Cut] {
        try? LocalReviews.ensureDirectory(LocalReviews.directory)
        let urls =
            (try? FileManager.default.contentsOfDirectory(
                at: library, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return urls.compactMap { root -> Cut? in
            let folder = (try? LocalReviews.workingFolder(root)) ?? root.appendingPathComponent("review")
            guard let review = try? LocalReviews.manifest(folder),
                root.lastPathComponent == review.source.sha256,
                review.source.path == (review.source.path as NSString).lastPathComponent
            else { return nil }
            let file = folder.appendingPathComponent("review.json")
            let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return Cut(
                root: root, source: review.source, count: review.notes.count, modified: date ?? .distantPast,
                workingURL: folder)
        }.sorted { $0.modified > $1.modified }
    }

    static func open(_ url: URL, existing: Cut? = nil, expecting: Source? = nil) async throws -> (
        Cut, Review, [CMTime]
    ) {
        let fm = FileManager.default
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        let staging = library.appendingPathComponent(".\(UUID())")
        defer { try? fm.removeItem(at: staging) }
        let name = existing?.source.path ?? url.lastPathComponent
        guard ["mp4", "mov", "m4v"].contains((name as NSString).pathExtension.lowercased()) else {
            throw ReviewError("Choose an MP4, MOV or M4V video.")
        }
        var movie = url
        if existing == nil {
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            movie = staging.appendingPathComponent("movie." + url.pathExtension)
            try coordinatedRead(url) { try fm.copyItem(at: $0, to: movie) }
            guard try movie.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw ReviewError("Choose the original video file.")
            }
        }
        if existing != nil && !fm.fileExists(atPath: movie.path) { throw OfflineVideoError() }
        let source = try Source.identify(movie, name: name)
        if let expecting, expecting.sha256 != source.sha256 || expecting.size_bytes != source.size_bytes {
            throw ReviewError("This is a different cut. Choose the movie used to make this review.")
        }
        if let existing {
            guard existing.source.sha256 == source.sha256, existing.source.size_bytes == source.size_bytes else {
                throw OfflineVideoError()
            }
        }
        let root = existing?.root ?? library.appendingPathComponent(source.sha256, isDirectory: true)
        if existing == nil, fm.fileExists(atPath: root.path) {
            guard let saved = recent().first(where: { $0.source.sha256 == source.sha256 }) else {
                throw ReviewError("The existing review could not be read. It was left untouched.")
            }
            do { return try await open(saved.video, existing: saved) } catch is OfflineVideoError {
                try saved.relink(movie)
                return try await open(saved.video, existing: saved)
            }
        }
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
            try await asset.load(.isPlayable)
        else { throw ReviewError("No playable video track found.") }
        let duration = try await asset.load(.duration)
        let times = try presentationTimes(asset, track: track, duration: duration)
        if existing == nil {
            let folder = staging.appendingPathComponent("review")
            for dir in ["audio", "frames"] {
                try fm.createDirectory(at: folder.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try Review(source: source).save(to: folder)
            try fm.moveItem(at: staging, to: root)
        }
        let folder = try LocalReviews.workingFolder(root)
        let cut = Cut(root: root, source: source, count: 0, modified: Date(), workingURL: folder)
        let review = try Review.load(folder, matching: source, times: times)
        try LocalReviews.checkMedia(review, folder: folder)
        return (cut, review, times)
    }

    func archive(_ review: Review) throws -> URL {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var base = (source.path as NSString).lastPathComponent
        while base.utf8.count > 230 { base.removeLast() }
        let folderName = base + ".fesreview"
        let snapshot = temp.appendingPathComponent(folderName)
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: snapshot) }
        for dir in ["audio", "frames"] {
            try fm.createDirectory(at: snapshot.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try review.save(to: snapshot)
        for path in Set(review.notes.flatMap(\.attachments)) {
            try Task.checkCancellation()
            try fm.copyItem(at: folder.appendingPathComponent(path), to: snapshot.appendingPathComponent(path))
        }
        let archive = temp.appendingPathComponent(folderName + ".zip")
        try coordinatedRead(snapshot, options: .forUploading) { try fm.copyItem(at: $0, to: archive) }
        return archive
    }
}

func coordinatedRead<T>(_ url: URL, options: NSFileCoordinator.ReadingOptions = [], _ body: (URL) throws -> T)
    throws
    -> T
{
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var error: NSError?
    var result: Result<T, Error>?
    NSFileCoordinator().coordinate(readingItemAt: url, options: options, error: &error) { local in
        result = Result { try body(local) }
    }
    if let error { throw error }
    guard let result else { throw ReviewError("Unable to read from Files.") }
    return try result.get()
}
