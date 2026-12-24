import CryptoKit
import Foundation
import ZIPFoundation

// Keep a stable, user-visible source for asynchronous Files and share-extension transfers.
// The completion callbacks do not confirm that a cloud service has received the file.
extension Cut {
    static var exports: URL { URL.documentsDirectory.appendingPathComponent("Exports", isDirectory: true) }

    private struct ExportRecord: Codable {
        let filename: String
        let sha256: String
    }

    func prepareExport(_ review: Review, zipCopy: Bool = false) throws -> SharedArchive {
        let fm = FileManager.default
        try LocalReviews.ensureDirectory(Self.exports)
        let index = URL.applicationSupportDirectory.appendingPathComponent("ExportReceipts", isDirectory: true)
        try LocalReviews.ensureDirectory(index)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manifest = try encoder.encode(review)
        func hex(_ digest: SHA256.Digest) -> String {
            digest.map { String(format: "%02x", $0) }.joined()
        }
        var expected = ["review.json": hex(SHA256.hash(data: manifest))]
        for path in Set(review.notes.flatMap(\.attachments)) {
            let file = try Review.regularFile(folder.appendingPathComponent(path))
            expected[path] = try Source.identify(file, name: path).sha256
        }
        let key = hex(SHA256.hash(data: try encoder.encode(expected)))
        let suffix = zipCopy ? ".fesreview.zip" : ".fesrev"
        let receipt = index.appendingPathComponent(key + (zipCopy ? ".json" : ".fesrev.json"))
        if let record = try? JSONDecoder().decode(ExportRecord.self, from: Data(contentsOf: receipt)),
            (record.filename as NSString).lastPathComponent == record.filename,
            let existing = try? Review.regularFile(Self.exports.appendingPathComponent(record.filename)),
            let verified = try? Source.identify(existing, name: record.filename), verified.sha256 == record.sha256
        {
            return SharedArchive(url: existing, size: verified.size_bytes, sha256: verified.sha256)
        }

        let zip = try archive(review)
        defer { try? fm.removeItem(at: zip.deletingLastPathComponent()) }
        let reader = try Archive(url: zip, accessMode: .read)
        let prefix = zip.deletingPathExtension().lastPathComponent + "/"
        let invalid = ReviewError("Couldn’t verify the export. Your working review is unchanged.")
        for entry in reader where entry.type != .directory {
            guard entry.type == .file, entry.path.hasPrefix(prefix),
                let hash = expected.removeValue(forKey: String(entry.path.dropFirst(prefix.count)))
            else {
                throw invalid
            }
            var digest = SHA256()
            let crc = try reader.extract(entry) {
                try Task.checkCancellation()
                digest.update(data: $0)
            }
            guard crc == entry.checksum, hex(digest.finalize()) == hash else { throw invalid }
        }
        guard expected.isEmpty else { throw invalid }
        let info = try Source.identify(zip, name: zip.lastPathComponent)
        var base = String(zip.lastPathComponent.dropLast(".fesreview.zip".count))
        while base.utf8.count > 215 { base.removeLast() }
        if base.hasPrefix(".") || base.isEmpty { base = "Review " + base }
        var file = Self.exports.appendingPathComponent(base + suffix)
        var n = 1
        while fm.fileExists(atPath: file.path) {
            n += 1
            file = Self.exports.appendingPathComponent("\(base) (\(n))" + suffix)
        }
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: zip.path)
        try Task.checkCancellation()
        try fm.moveItem(at: zip, to: file)
        let record = ExportRecord(filename: file.lastPathComponent, sha256: info.sha256)
        try? encoder.encode(record).write(to: receipt, options: .atomic)
        return SharedArchive(url: file, size: info.size_bytes, sha256: info.sha256)
    }
}
