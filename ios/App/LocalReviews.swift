import Foundation

struct OfflineVideoError: LocalizedError {
    var errorDescription: String? {
        "The offline video is missing or differs from the original. Your notes are still here. Choose the original video to restore playback, or export the notes without opening the movie."
    }
}

// Keep only the working review in Files. Cached movies and access bookmarks stay private.
enum LocalReviews {
    static let directory = URL.documentsDirectory.appendingPathComponent("Reviews", isDirectory: true)
    private static let fm = FileManager.default
    static func ensureDirectory(_ url: URL) throws {
        if !fm.fileExists(atPath: url.path) { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else {
            throw ReviewError("Unsafe local review directory.")
        }
    }
    private static func pointer(_ root: URL) -> URL { root.appendingPathComponent("working-folder.txt") }

    static func manifest(_ folder: URL) throws -> Review {
        let info = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else {
            throw ReviewError("Unsafe review folder.")
        }
        let file = try Review.regularFile(folder.appendingPathComponent("review.json"))
        return try JSONDecoder().decode(Review.self, from: Data(contentsOf: file))
    }

    static func workingFolder(_ root: URL) throws -> URL {
        let legacy = root.appendingPathComponent("review", isDirectory: true)
        try ensureDirectory(directory)
        if let name = try? String(contentsOf: pointer(root), encoding: .utf8),
            name.hasSuffix(".fesreview"), (name as NSString).lastPathComponent == name
        {
            let linked = directory.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: linked.path) {
                guard try manifest(linked).source.sha256 == root.lastPathComponent else {
                    throw ReviewError("The working review belongs to a different cut.")
                }
                return linked
            }
        }
        let old = try? manifest(legacy)
        if let old, old.source.sha256 != root.lastPathComponent { throw ReviewError("Mismatched offline review.") }
        // Reconnect an existing review if its movie was removed and then reimported.
        if old == nil || old?.notes.isEmpty == true {
            let matches = try fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )
            .filter {
                $0.pathExtension == "fesreview" && (try? manifest($0).source.sha256) == root.lastPathComponent
            }
            if matches.count == 1, let match = matches.first {
                try match.lastPathComponent.write(to: pointer(root), atomically: true, encoding: .utf8)
                return match
            }
        }
        guard let old else { throw ReviewError("The local review folder could not be found in Files.") }
        var base = (old.source.path as NSString).lastPathComponent
        while base.utf8.count > 210 { base.removeLast() }
        if base.hasPrefix(".") || base.isEmpty { base = "Video " + base }
        var name = base + ".fesreview"
        var suffix = 1
        while fm.fileExists(atPath: directory.appendingPathComponent(name).path) {
            suffix += 1
            name = "\(base) (\(suffix)).fesreview"
        }
        let destination = directory.appendingPathComponent(name, isDirectory: true)
        // A single same-volume rename. If interrupted before it, the original remains usable.
        try name.write(to: pointer(root), atomically: true, encoding: .utf8)
        try fm.moveItem(at: legacy, to: destination)
        return destination
    }

    static func checkMedia(_ review: Review, folder: URL) throws {
        for name in ["audio", "frames"] { try ensureDirectory(folder.appendingPathComponent(name)) }
        for note in review.notes {
            for path in note.attachments {
                let parts = path.components(separatedBy: "/")
                guard parts.count == 2, ["frames", "audio"].contains(parts[0]),
                    !parts[1].isEmpty, parts[1] != ".", parts[1] != "..", !path.contains("\0")
                else {
                    throw ReviewError("Invalid local attachment path.")
                }
                let url = folder.appendingPathComponent(path)
                if fm.fileExists(atPath: url.path) { _ = try Review.regularFile(url) }
            }
        }
    }
}

extension Cut {
    func exportWithoutPlayback() throws -> SharedArchive {
        let review = try LocalReviews.manifest(folder)
        guard review.source.sha256 == source.sha256 else { throw ReviewError("Unexpected review folder.") }
        try LocalReviews.checkMedia(review, folder: folder)
        return try prepareExport(review)
    }

    func relink(_ url: URL) throws {
        let fm = FileManager.default
        let temp = root.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try coordinatedRead(url) { try fm.copyItem(at: Review.regularFile($0), to: temp) }
        let restored = try Source.identify(temp, name: source.path)
        guard source.sha256 == restored.sha256 && source.size_bytes == restored.size_bytes else {
            throw ReviewError(
                "That file is a different version. Choose the exact original movie. Your review hasn’t changed.")
        }
        if fm.fileExists(atPath: video.path) {
            if (try? Source.identify(video, name: source.path).sha256) == source.sha256 { return }
            _ = try fm.replaceItemAt(
                video, withItemAt: temp, backupItemName: "replaced-" + UUID().uuidString,
                options: .withoutDeletingBackupItem)
        } else {
            try fm.moveItem(at: temp, to: video)
        }
    }

    var resumeFile: URL { root.appendingPathComponent("resume-frame.txt") }
    var resumeFrame: Int {
        guard projectVideo == nil, let text = try? String(contentsOf: resumeFile, encoding: .utf8) else {
            return 0
        }
        return Int(text) ?? 0
    }
    func rememberFrame(_ frame: Int) {
        if projectVideo == nil { try? String(frame).write(to: resumeFile, atomically: true, encoding: .utf8) }
    }
}
