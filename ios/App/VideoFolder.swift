import AVFoundation
import CryptoKit
import Foundation

// Only the app's private cut directory contains the Files bookmark and comparison history.
struct VideoFolder {
    let directory: URL
    let movie: String
    var reviewName: String { movie + ".fesreview" }
    var video: URL { directory.appendingPathComponent(movie) }

    struct Link: Codable {
        let bookmark: Data
        let movie: String
        let baseline: [UUID: String]

        func resolve() throws -> VideoFolder {
            var stale = false
            let folder = try URL(
                resolvingBookmarkData: bookmark, options: .withoutUI,
                relativeTo: nil, bookmarkDataIsStale: &stale)
            return VideoFolder(directory: folder, movie: movie)
        }
    }

    struct Conflict: Error {}
    struct Result {
        let review: Review
        let message: String
        let remembered: Bool
    }

    static func movies(in directory: URL) throws -> [String] {
        try scoped(directory) {
            try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: .skipsHiddenFiles
            ).filter {
                ["mp4", "mov", "m4v"].contains($0.pathExtension.lowercased())
                    && (try? Review.regularFile($0)) != nil
            }.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
    }

    static func scoped<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    func sameLocation(as other: VideoFolder) -> Bool {
        movie == other.movie && directory.standardizedFileURL.path == other.directory.standardizedFileURL.path
    }

    func sync(_ cut: Cut, local: Review, times: [CMTime], saving: Bool, keepBoth: Bool = false) throws -> Result {
        guard !movie.isEmpty, (movie as NSString).lastPathComponent == movie, reviewName.utf8.count <= 255 else {
            throw ReviewError("Choose a video with a shorter filename.")
        }
        return try Self.scoped(directory) {
            let stored = cut.folderLink
            let previous = try? stored?.resolve()
            let linked = previous.map { sameLocation(as: $0) } == true
            let baseline = linked ? stored?.baseline ?? [:] : [:]
            let bookmark = try? directory.bookmarkData(
                options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            let sidecar = directory.appendingPathComponent(reviewName, isDirectory: true)
            let fm = FileManager.default
            // A file-only grant doesn't prove permission to read or write its siblings.
            let names = try fm.contentsOfDirectory(atPath: directory.path)
            guard names.contains(movie) || fm.fileExists(atPath: video.path) else {
                throw ReviewError("Choose the folder containing “\(movie)”. Your offline review is unchanged.")
            }
            let exists = names.contains(reviewName) || fm.fileExists(atPath: sidecar.path)
            if !exists && names.contains(reviewName + ".zip") {
                throw ReviewError(
                    "Unzip “\(reviewName).zip” in Files, then choose Check Video Folder. Your offline notes are safe."
                )
            }
            if saving || !linked {
                let verified = try coordinatedRead(video) { url in
                    try Source.identify(Review.regularFile(url), name: movie)
                }
                guard verified.sha256 == cut.source.sha256, verified.size_bytes == cut.source.size_bytes else {
                    throw ReviewError("The video in that folder is a different cut. No notes were changed.")
                }
            }
            func remember(_ hashes: [UUID: String]) -> Bool {
                guard let bookmark = bookmark ?? (linked ? stored?.bookmark : nil) else {
                    if !linked { try? fm.removeItem(at: cut.linkFile) }
                    return false
                }
                do {
                    let data = try JSONEncoder().encode(Link(bookmark: bookmark, movie: movie, baseline: hashes))
                    try data.write(to: cut.linkFile, options: .atomic)
                    return true
                } catch { return false }
            }
            if !exists && !saving {
                return Result(
                    review: local, message: "Folder linked. Tap Save to write beside the video.",
                    remembered: remember(baseline))
            }
            let here = try local.signatures(in: cut.folder)
            return try coordinatedSidecar(sidecar, saving: saving) { folder in
                let found = fm.fileExists(atPath: folder.path)
                guard !exists || found else { throw ReviewError("The review moved. Check the folder again.") }
                if found { try Self.checkDirectory(folder) }
                let lock = try found && saving ? Self.lockIfPresent(folder) : nil
                defer { try? lock?.close() }
                let source = Source(path: movie, sha256: cut.source.sha256, size_bytes: cut.source.size_bytes)
                let outside =
                    found ? try Review.load(folder, matching: source, times: times) : Review(source: source)
                let incoming = try outside.signatures(in: folder)
                let plan = try Reconciliation(
                    local: local, remote: outside, here: here, there: incoming,
                    base: found ? baseline : [:], keepBoth: keepBoth)
                let merged = try local.applying(plan.localNotes, taking: plan.pull, from: folder, into: cut.folder)
                if !saving {
                    let message =
                        merged.notes == local.notes ? "Checked \(reviewName)" : "Loaded notes from \(reviewName)"
                    return Result(review: merged, message: message, remembered: remember(incoming))
                }
                do {
                    let live = Set(merged.notes.map(\.id))
                    let signatures =
                        plan.pull.isEmpty
                        ? here.filter { id, _ in live.contains(id) }
                        : try merged.signatures(in: cut.folder)
                    let changed = Set(signatures.keys.filter { signatures[$0] != incoming[$0] })
                    try write(merged, from: cut.folder, over: outside, at: folder, exists: found, changed: changed)
                    return Result(review: merged, message: "Saved \(reviewName)", remembered: remember(signatures))
                } catch {
                    _ = remember(incoming)
                    throw WriteFailure(review: merged, cause: error)
                }
            }
        }
    }

    private func write(
        _ merged: Review, from local: URL, over current: Review, at folder: URL, exists: Bool,
        changed: Set<UUID>
    ) throws {
        let fm = FileManager.default
        let target = exists ? folder : folder.deletingLastPathComponent().appendingPathComponent(".\(UUID())")
        defer { if !exists { try? fm.removeItem(at: target) } }
        for name in ["audio", "frames"] {
            let dir = target.appendingPathComponent(name)
            if fm.fileExists(atPath: dir.path) {
                try Self.checkDirectory(dir)
            } else {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
        let saved = try current.applying(merged.notes, taking: changed, from: local, into: target)
        if !exists {
            try fm.moveItem(at: target, to: folder)
        } else {
            // Leave unrelated files and attachments shared with a surviving note alone.
            let stale = Set(current.notes.flatMap(\.attachments)).subtracting(saved.notes.flatMap(\.attachments))
            for path in stale { try? fm.removeItem(at: target.appendingPathComponent(path)) }
        }
    }

    struct WriteFailure: Error {
        let review: Review
        let cause: Error
    }

    private static func checkDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw ReviewError("A review folder is invalid or is a symbolic link.")
        }
    }

    private static func lockIfPresent(_ folder: URL) throws -> FileHandle? {
        let url = folder.appendingPathComponent(".lock")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let handle = try FileHandle(forReadingFrom: Review.regularFile(url))
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            try? handle.close()
            throw ReviewError("Close this review on the Mac before saving.")
        }
        return handle
    }

    private func coordinatedSidecar<T>(_ url: URL, saving: Bool, _ body: (URL) throws -> T) throws -> T {
        if !saving { return try coordinatedRead(url, body) }
        var error: NSError?
        var value: Swift.Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &error) { location in
            value = Swift.Result { try body(location) }
        }
        if let error { throw error }
        guard let value else { throw ReviewError("Couldn’t access the video folder.") }
        return try value.get()
    }
}

extension Cut {
    var linkFile: URL { root.appendingPathComponent("video-folder.json") }
    var folderLink: VideoFolder.Link? {
        try? JSONDecoder().decode(VideoFolder.Link.self, from: Data(contentsOf: linkFile))
    }
}

struct Reconciliation {
    var localNotes: [Note] = []
    var pull = Set<UUID>()

    init(
        local: Review, remote: Review, here: [UUID: String], there: [UUID: String],
        base: [UUID: String], keepBoth: Bool
    ) throws {
        let other = Dictionary(uniqueKeysWithValues: remote.notes.map { ($0.id, $0) })
        for note in local.notes {
            let id = note.id
            if here[id] == there[id] || there[id] == base[id] {
                localNotes.append(note)
            } else if here[id] == base[id] {
                if let replacement = other[id] {
                    localNotes.append(replacement)
                    pull.insert(id)
                }
            } else {
                guard keepBoth else { throw VideoFolder.Conflict() }
                localNotes.append(note)
                if var alternate = other[id] {
                    // A package has no shared sync baseline. Give each
                    // distinct imported version a stable conflict identity.
                    if base.isEmpty, let signature = there[id] {
                        let bytes = SHA256.hash(data: Data((id.uuidString + signature).utf8))
                        let key = bytes.prefix(16).map { String(format: "%02x", $0) }.joined()
                        let parts = [8,4,4,4,12]
                        var offset = key.startIndex
                        let name = parts.map { width -> String in
                            let end = key.index(offset,offsetBy: width)
                            defer { offset = end }
                            return String(key[offset..<end])
                        }.joined(separator: "-")
                        guard let version = UUID(uuidString: name), other[version] == nil else {
                            throw VideoFolder.Conflict()
                        }
                        if here[version] != nil { continue }
                        alternate.id = version
                    } else { alternate.id = UUID() }
                    localNotes.append(alternate)
                    pull.insert(alternate.id)
                }
            }
        }
        for note in remote.notes where here[note.id] == nil && there[note.id] != base[note.id] {
            if base[note.id] != nil && !keepBoth { throw VideoFolder.Conflict() }
            localNotes.append(note)
            pull.insert(note.id)
        }
    }
}

extension Review {
    // Compare contents, since independent imports can give identical attachments different filenames.
    func signatures(in directory: URL) throws -> [UUID: String] {
        func digest(_ path: String) throws -> String {
            let url = directory.appendingPathComponent(path)
            let parent = try url.deletingLastPathComponent().resourceValues(forKeys: [.isSymbolicLinkKey])
            guard parent.isSymbolicLink != true else { throw ReviewError("Invalid attachment folder.") }
            return try Source.identify(Self.regularFile(url), name: path).sha256
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var result = [UUID: String]()
        for var note in notes {
            if !note.audio.isEmpty { note.audio = try digest(note.audio) }
            note.screenshot = try note.screenshot.map(digest)
            note.original_screenshot = try note.original_screenshot.map(digest)
            result[note.id] = SHA256.hash(data: try encoder.encode(note)).map { String(format: "%02x", $0) }
                .joined()
        }
        return result
    }

    // Retain matching destination paths. Only copy changed notes, with the manifest written last.
    func applying(_ ordered: [Note], taking ids: Set<UUID>, from origin: URL, into folder: URL) throws
        -> Review
    {
        let retained = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) })
        var result = self
        result.notes = try ordered.map { note in
            if ids.contains(note.id) { return note }
            guard let existing = retained[note.id] else { throw ReviewError("A note changed during the save.") }
            return existing
        }
        if result.notes == notes && ids.isEmpty
            && FileManager.default.fileExists(atPath: folder.appendingPathComponent("review.json").path)
        {
            return self
        }
        return try result.copyingAttachments(for: ids, from: origin, into: folder, reusing: retained)
    }
}
