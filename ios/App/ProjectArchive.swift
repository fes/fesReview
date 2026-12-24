import Foundation
import ZIPFoundation

enum IncomingDocument: Sendable {
    case review(ReviewPackage)
    case project(URL)

    static func read(_ url: URL) throws -> Self {
        guard url.isFileURL else { throw ReviewError("Choose a local review file or project ZIP.") }
        if url.pathExtension.lowercased() == "zip" || url.pathExtension.lowercased() == "fesrev" {
            if let folder = try coordinatedRead(url, { try ProjectArchive.unpackIfPresent($0) }) {
                return .project(folder)
            }
        }
        return .review(try ReviewPackage(url))
    }
}

// Projects contain editable timelines, media and potentially many per-take reviews.
// Always extract into a fresh directory and publish it only after every CRC passes.
enum ProjectArchive {
    static let library = URL.documentsDirectory.appendingPathComponent("Projects", isDirectory: true)

    static func folders() -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        func folder(_ url: URL) -> Bool {
            let info = try? url.resourceValues(forKeys: keys)
            return info?.isDirectory == true && info?.isSymbolicLink == false
        }
        guard folder(library),
            let children = try? FileManager.default.contentsOfDirectory(
                at: library, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        else { return [] }
        return children.filter(folder).sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    static func unpackIfPresent(_ file: URL) throws -> URL? {
        let archive = try Archive(url: Review.regularFile(file), accessMode: .read)
        let invalid = ReviewError(
            "Choose a ZIP containing one project folder with its OTIO timeline, media and reviews.")
        var entries = [Entry]()
        var roots = Set<String>()
        for (index, entry) in archive.enumerated() {
            guard index < 20_000 else { throw invalid }
            if entry.path.hasPrefix("__MACOSX/") || entry.type == .directory { continue }
            entries.append(entry)
            if entry.path.lowercased().hasSuffix(".otio") {
                roots.insert(String(entry.path.dropLast((entry.path as NSString).lastPathComponent.count)))
            }
        }
        guard let root = roots.first else {
            if entries.contains(where: { $0.path == "feedback.json" }),
                entries.contains(where: { $0.path == "Notes.md" }) {
                throw ReviewError("This is a feedback export. Unzip it to read Notes.md, or open the original project in fesReview to keep reviewing.")
            }
            return nil
        }
        guard roots.count == 1 else { throw invalid }
        let fm = FileManager.default
        let digest = try Source.identify(file, name: "").sha256
        try LocalReviews.ensureDirectory(library)
        let name =
            root.isEmpty
            ? file.deletingPathExtension().lastPathComponent
            : String(root.dropLast()).components(separatedBy: "/").last ?? ""
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains(":"), !name.contains("\\") else {
            throw invalid
        }
        let destination = library.appendingPathComponent(
            String(name.prefix(48)) + " · " + String(digest.prefix(16)), isDirectory: true)
        if let previous = folders().first(where: {
            $0.lastPathComponent.hasSuffix(" · " + String(digest.prefix(16)))
        }) {
            return previous
        }
        if fm.fileExists(atPath: destination.path) {
            try LocalReviews.ensureDirectory(destination)
            return destination
        }
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        var remaining: UInt64 = 16 * 1024 * 1024 * 1024
        for entry in entries {
            try Task.checkCancellation()
            let parts = entry.path.components(separatedBy: "/")
            guard entry.type == .file, parts.count <= 32,
                !entry.path.contains("\\"), !entry.path.contains(":"), !entry.path.contains("\0"),
                !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            else { throw invalid }
            if parts.last == ".DS_Store" { continue }
            guard entry.path.hasPrefix(root), entry.uncompressedSize <= remaining else { throw invalid }
            let relative = String(entry.path.dropFirst(root.count))
            if relative.lowercased().hasSuffix(".otio") || parts.last == "review.json" {
                guard entry.uncompressedSize < 32_000_000 else { throw invalid }
            }
            let target = staging.appendingPathComponent(relative, isDirectory: false)
            try fm.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: target, options: .withoutOverwriting)
            try write(entry, from: archive, to: target)
            remaining -= entry.uncompressedSize
        }
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: destination)
        return destination
    }

    private static func write(_ entry: Entry, from archive: Archive, to target: URL) throws {
        let writer = try FileHandle(forWritingTo: target)
        defer { try? writer.close() }
        var size: UInt64 = 0
        let invalid = ReviewError("The project ZIP is incomplete. Download it again and retry.")
        let crc = try archive.extract(entry, bufferSize: 256 * 1024) { bytes in
            try Task.checkCancellation()
            size += UInt64(bytes.count)
            guard size <= entry.uncompressedSize else { throw invalid }
            try writer.write(contentsOf: bytes)
        }
        guard size == entry.uncompressedSize, crc == entry.checksum else { throw invalid }
    }
}
