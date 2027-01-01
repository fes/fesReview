import AVFoundation
import CryptoKit
import Foundation
import ZIPFoundation

// A and B are temporary playback assignments. Persist the shot and take identities.
// An all-takes note uses the displayed source for its exact frame and still.
struct ProjectNote: Identifiable, Sendable {
    let shot: Int
    let take: Int
    let all: Bool
    let source: Source
    let note: Note
    let directory: String
    let timelineTime: Double?
    var id: String { directory + "/" + note.id.uuidString }
}

extension EditTimeline {
    func feedbackFolder(_ shot: Int, _ take: Int, all: Bool) -> String {
        let clip = shots[shot]
        return "\(notesDirectory)/\(clip.id)/\(clip.takes[take].id)/" + (all ? "all/review" : "review")
    }

    // Read manifests only. Opening the notebook should never require decoding
    // the movies, creating empty reviews or downloading unrelated attachments.
    func feedback() throws -> [ProjectNote] {
        var notes = [ProjectNote]()
        var cursor = 0
        for (i, clip) in shots.enumerated() {
            defer { cursor += clip.frames }
            for (n, take) in clip.takes.enumerated() {
                for all in [false, true] {
                    try Task.checkCancellation()
                    let path = feedbackFolder(i, n, all: all)
                    let file = path + "/review.json"
                    guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path) else {
                        continue
                    }
                    let url = try ProjectMedia.resolve(file, in: directory)
                    let review = try coordinatedRead(url) { file in
                        try JSONDecoder().decode(Review.self, from: Data(contentsOf: file))
                    }
                    guard review.schema_version == 1, Set(review.notes.map(\.id)).count == review.notes.count else {
                        throw ReviewError("Invalid notes for shot \(i + 1).")
                    }
                    for note in review.notes {
                        guard note.anchor.timescale > 0, note.anchor.value >= 0 else {
                            throw ReviewError("Invalid note timestamp on shot \(i + 1).")
                        }
                        let delta = note.anchor.time.seconds - take.start
                        let inside = delta >= -0.5 / rate && delta < Double(clip.frames) / rate
                        notes.append(ProjectNote(shot: i, take: n, all: all, source: review.source, note: note, directory: path,
                            timelineTime: inside ? Double(cursor) / rate + max(0, delta) : nil))
                    }
                }
            }
        }
        return notes.sorted {
            if $0.shot != $1.shot { return $0.shot < $1.shot }
            let a = $0.timelineTime ?? .infinity, b = $1.timelineTime ?? .infinity
            return a == b ? $0.id < $1.id : a < b
        }
    }

    // A feedback delivery deliberately contains no OTIO file or source media.
    // Store each note once in the JSON index, with paths relative to its own folder.
    func exportFeedback() throws -> SharedArchive {
        let notes = try feedback()
        let fm = FileManager.default
        try LocalReviews.ensureDirectory(Cut.exports)
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        let zip = temp.appendingPathComponent("feedback.zip")
        let archive = try Archive(url: zip, accessMode: .create)
        var hashes = [String: String]()
        func include(_ file: URL, as path: String) throws {
            try Task.checkCancellation()
            if hashes[path] != nil { return }
            try coordinatedRead(file) { url in
                hashes[path] = try Source.identify(url, name: path).sha256
                try archive.addEntry(with: path, fileURL: url, compressionMethod: .deflate)
            }
        }
        var lines = ["# " + name, "", "\(notes.count) notes · \(shots.count) shots · \(rate) fps", ""]
        var takeList = [OTObject]()
        for (i, shot) in shots.enumerated() {
            for (n, take) in shot.takes.enumerated() {
                takeList.append([
                    "shot": i + 1, "shot_id": shot.id, "shot_name": shot.name, "take_id": take.id,
                    "take": take.label, "in_cut": casting == nil ? (n == shot.selected) as Any : NSNull(), "rating": take.rating,
                    "verdict": take.verdict, "source": take.media.url.lastPathComponent,
                    "in_seconds": take.start, "frames": shot.frames,
                    "voice": take.voice?.url.lastPathComponent as Any? ?? NSNull(), "voice_in_seconds": take.voiceStart
                ])
            }
        }
        var items = [OTObject]()
        let encoder = JSONEncoder()
        for row in notes {
            let shot = shots[row.shot], take = shot.takes[row.take], note = row.note
            let scope = row.all ? "All takes" : take.label
            let timestamp = row.timelineTime.map(timecode) ?? "Outside current trim"
            lines += ["## \(timestamp) · \(shot.name) · \(scope)", "",
                      "Source frame \(note.anchor.frame_index) · \(take.media.url.lastPathComponent)", "",
                      note.transcript, ""]
            items.append([
                "shot_id": shot.id, "shot": row.shot + 1, "shot_name": shot.name, "take_id": take.id,
                "take": take.label, "scope": row.all ? "all" : "take",
                "source_sha256": row.source.sha256, "source_size_bytes": row.source.size_bytes,
                "timeline_seconds": row.timelineTime as Any? ?? NSNull(), "directory": row.directory,
                "note": try JSONSerialization.jsonObject(with: encoder.encode(note))
            ])
            for path in note.attachments {
                let parts = path.components(separatedBy: "/")
                guard parts.count == 2, !path.contains("\\"), !path.contains(":"),
                    (parts[0] == "audio" && parts[1].hasSuffix(".wav")) ||
                    (parts[0] == "frames" && parts[1].hasSuffix(".png"))
                else { throw ReviewError("Invalid attachment on shot \(row.shot + 1).") }
                let relative = row.directory + "/" + path
                let url = try ProjectMedia.resolve(relative, in: directory)
                try include(url, as: relative)
                let label = path == note.audio ? "Voice note" : (path == note.original_screenshot ? "Original frame" : "Frame")
                lines.append("[\(label)](<\(relative)>)")
            }
            lines.append("")
        }
        var index: OTObject = [
            "format": "fesReview.project-feedback", "version": 1, "project_id": id, "project": name,
            "timeline": fileName as Any? ?? NSNull(), "rate": rate, "takes": takeList, "notes": items
        ]
        if let casting {
            let ballot = try CastingBallot.read(self)
            index["casting"] = try JSONSerialization.jsonObject(with: encoder.encode(ballot))
            lines += ["## Casting · " + casting.role, ""]
            if let count = ballot.newVoices {
                lines += ["Recast with \(count) new voices. Carry forward shortlisted voices and notes.", ""]
            } else if ballot.cloneIfLocal == true {
                lines += ["Review clone eligibility if the selected voice is local. No upload or order.", ""]
            }
            for row in ballot.choices {
                let status = row.status == .unrated ? "Undecided" : row.status.title
                lines.append("- \(row.label) · \(status)" + (row.reason.isEmpty ? "" : " — " + row.reason))
                for field in CharacterProfile.keys {
                    if let text = row.annotations?[field] {
                        lines.append("  - " + CharacterProfile.title(field) + " — " + text)
                    }
                }
            }
            lines.append("")
        }
        let json = temp.appendingPathComponent("feedback.json")
        try JSONSerialization.data(withJSONObject: index, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: json)
        let summary = temp.appendingPathComponent("Notes.md")
        try lines.joined(separator: "\n").write(to: summary, atomically: true, encoding: .utf8)
        try include(json, as: "feedback.json")
        try include(summary, as: "Notes.md")
        let invalid = ReviewError("Couldn’t verify the feedback ZIP. Your project is unchanged.")
        let reader = try Archive(url: zip, accessMode: .read)
        for entry in reader {
            guard entry.type == .file, let expected = hashes.removeValue(forKey: entry.path) else { throw invalid }
            var hash = SHA256()
            let crc = try reader.extract(entry) { bytes in
                try Task.checkCancellation()
                hash.update(data: bytes)
            }
            guard crc == entry.checksum, hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected
            else { throw invalid }
        }
        guard hashes.isEmpty else { throw invalid }
        let info = try Source.identify(zip, name: "")
        let base = String(name.filter { !$0.isNewline && !"/:\\?\0".contains($0) }.prefix(45))
        let title = base.isEmpty || base.hasPrefix(".") ? "Project" : base
        var n = 1
        while true {
            try Task.checkCancellation()
            let suffix = n == 1 ? "" : " (\(n))"
            let file = Cut.exports.appendingPathComponent(title + " - Feedback" + suffix + ".zip")
            if !fm.fileExists(atPath: file.path) {
                try fm.moveItem(at: zip, to: file)
                return SharedArchive(url: file, size: info.size_bytes, sha256: info.sha256)
            }
            n += 1
        }
    }
}
