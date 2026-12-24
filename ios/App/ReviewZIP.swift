import AVFoundation
import Foundation
import ZIPFoundation

// Providers may grant access to one document without granting access to its parent.
struct ReviewZIP {
    let url: URL

    struct Link: Codable {
        let archiveBookmark: Data
        let path: String
        let baseline: [UUID: String]

        func resolve() throws -> ReviewZIP {
            var stale = false
            do {
                let file = try URL(
                    resolvingBookmarkData: archiveBookmark, options: .withoutUI,
                    relativeTo: nil, bookmarkDataIsStale: &stale)
                return ReviewZIP(url: file)
            } catch {
                // Atomic replacement can retire the bookmark's file ID. A path can only
                // reconnect a document we still have permission to read.
                let existing = URL(fileURLWithPath: path)
                guard FileManager.default.isReadableFile(atPath: existing.path) else { throw error }
                return ReviewZIP(url: try Review.regularFile(existing))
            }
        }
    }

    // Extract only validated, referenced media. Never use arbitrary ZIP paths as destinations.
    static func unpack(_ file: URL, into folder: URL, updating: Bool) throws
        -> Review
    {
        let archive = try Archive(url: Review.regularFile(file), accessMode: .read)
        let invalid = ReviewError("Choose a single fesReview package or ZIP with its review.json and attachments.")
        if archive.contains(where: { $0.type == .file && $0.path.lowercased().hasSuffix(".otio") }) {
            throw ReviewError("This ZIP contains an OTIO project. Return to the library and choose Open Review Package or Project ZIP. For an unzipped project, use Open Folder.")
        }
        var files = [String: Entry]()
        var prefix: String?
        for entry in archive {
            if entry.type == .directory { continue }
            guard entry.type == .file, files.count < 20000, files[entry.path] == nil else { throw invalid }
            files[entry.path] = entry
            let parts = entry.path.components(separatedBy: "/")
            if parts.last == "review.json" {
                guard prefix == nil, parts.count == 1 || (parts.count == 2 && parts[0].hasSuffix(".fesreview"))
                else { throw invalid }
                prefix = String(entry.path.dropLast("review.json".count))
            }
        }
        guard let prefix else { throw invalid }
        var remaining: UInt64 = 2_147_483_648
        func extract(_ path: String, limit: UInt64) throws {
            guard let entry = files.removeValue(forKey: prefix + path),
                entry.uncompressedSize <= min(remaining, limit)
            else { throw invalid }
            let target = folder.appendingPathComponent(path)
            try Data().write(to: target, options: .withoutOverwriting)
            let writer = try FileHandle(forWritingTo: target)
            defer { try? writer.close() }
            var length: UInt64 = 0
            let crc = try archive.extract(entry) { bytes in
                length += UInt64(bytes.count)
                guard length <= entry.uncompressedSize else { throw invalid }
                try writer.write(contentsOf: bytes)
            }
            guard crc == entry.checksum, length == entry.uncompressedSize else { throw invalid }
            remaining -= length
        }
        try extract("review.json", limit: 32_000_000)
        let review = try LocalReviews.manifest(folder)
        guard review.schema_version == 1, review.source.sha256.count == 64,
            review.source.sha256.allSatisfy({ $0.isHexDigit }),
            review.source.size_bytes > 0, !review.source.path.contains("\0"),
            Set(review.notes.map(\.id)).count == review.notes.count
        else { throw invalid }
        try LocalReviews.checkMedia(review, folder: folder)
        for path in Set(review.notes.flatMap(\.attachments)) {
            try extract(path, limit: 512_000_000)
        }
        if updating && !files.isEmpty {
            throw ReviewError(
                "This file includes extra items. Save a new review package to preserve the original.")
        }
        return review
    }

    func sync(
        _ cut: Cut, local: Review, times: [CMTime], saving: Bool = false,
        importingCopy: Bool = false, keepBoth: Bool = false
    ) throws -> VideoFolder.Result {
        try VideoFolder.scoped(url) {
            let stored = importingCopy ? nil : cut.zipLink
            let old = try? stored?.resolve()
            let linked = (old?.url.standardizedFileURL.path ?? stored?.path) == url.standardizedFileURL.path
            let baseline = linked ? stored?.baseline ?? [:] : [:]
            func remember(_ hashes: [UUID: String]) -> Bool {
                guard !importingCopy else { return false }
                do {
                    // Keep the scoped URL supplied by Files, including the provider grant.
                    var refreshed = url
                    refreshed.removeAllCachedResourceValues()
                    let bookmark = try refreshed.bookmarkData(
                        options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                    try JSONEncoder().encode(
                        Link(archiveBookmark: bookmark, path: url.standardizedFileURL.path, baseline: hashes)
                    ).write(
                        to: cut.linkFile, options: .atomic)
                    return true
                } catch {
                    if !linked { try? FileManager.default.removeItem(at: cut.linkFile) }
                    return false
                }
            }
            let fm = FileManager.default
            let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: folder) }
            func merge(_ file: URL) throws -> VideoFolder.Result {
                _ = try Self.unpack(file, into: folder, updating: saving)
                let remote = try Review.load(folder, matching: cut.source, times: times)
                let incoming = try remote.signatures(in: folder)
                let plan = try Reconciliation(
                    local: local, remote: remote, here: local.signatures(in: cut.folder),
                    there: incoming, base: baseline, keepBoth: keepBoth)
                let merged = try local.applying(plan.localNotes, taking: plan.pull, from: folder, into: cut.folder)
                if !saving {
                    return .init(
                        review: merged,
                        message: importingCopy
                            ? "Imported a copy of the review." : "Checked \(url.lastPathComponent)",
                        remembered: remember(incoming))
                }
                do {
                    let hashes = try merged.signatures(in: cut.folder)
                    if hashes != incoming {
                        let replacement = try cut.archive(merged)
                        defer { try? fm.removeItem(at: replacement.deletingLastPathComponent()) }
                        try Data(contentsOf: replacement, options: .mappedIfSafe).write(to: file, options: .atomic)
                    }
                    return .init(
                        review: merged, message: "Saved \(url.lastPathComponent)", remembered: remember(hashes))
                } catch {
                    throw VideoFolder.WriteFailure(review: merged, cause: error)
                }
            }
            if !saving { return try coordinatedRead(url, merge) }
            guard !importingCopy else { throw ReviewError("Choose a ZIP to update.") }
            var issue: NSError?
            var result: Result<VideoFolder.Result, Error>?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &issue) { file in
                result = Result { try merge(file) }
            }
            if let issue { throw issue }
            guard let result else { throw ReviewError("Couldn’t access this file. Save a new copy instead.") }
            return try result.get()
        }
    }
}

extension Cut {
    var zipLink: ReviewZIP.Link? {
        try? JSONDecoder().decode(ReviewZIP.Link.self, from: Data(contentsOf: linkFile))
    }
}
