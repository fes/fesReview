import AVFoundation
import CryptoKit
import Foundation
import UIKit

typealias OTObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
    var info: OTObject { (self["metadata"] as? OTObject)?["fesReview"] as? OTObject ?? [:] }
    fileprivate mutating func updateInfo(_ changes: OTObject) {
        var metadata = self["metadata"] as? OTObject ?? [:]
        metadata["fesReview"] = info.merging(changes) { _, new in new }
        self["metadata"] = metadata
    }
    fileprivate var schema: String { self["OTIO_SCHEMA"] as? String ?? "" }
    fileprivate var seconds: Double? {
        guard let n = self["value"] as? Double, let rate = self["rate"] as? Double,
            rate > 0, rate <= 1_000_000, (n / rate).isFinite
        else { return nil }
        return n / rate
    }
    fileprivate func checkSimple() throws {
        guard (self["effects"] as? [Any] ?? []).isEmpty, self["enabled"] as? Bool != false else {
            throw ReviewError("Render effects and disabled clips to a review movie first.")
        }
    }
}

struct ProjectMedia {
    let path: String
    let url: URL
    let seconds: Double
    let rate: Double
    var isAudio: Bool { rate == 0 }

    static func resolve(_ path: String, in root: URL) throws -> URL {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(":"), !path.contains("\\"),
            !path.contains("\0"), !path.split(separator: "/").contains("..")
        else {
            throw ReviewError("Project media must use relative paths inside the chosen folder.")
        }
        var item = root
        for part in path.split(separator: "/") where part != "." {
            item.appendPathComponent(String(part))
            if try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                throw ReviewError("Linked files are not supported in projects.")
            }
        }
        return try Review.regularFile(item)
    }

    static func load(_ path: String, in folder: URL) async throws -> ProjectMedia {
        let url = try resolve(path, in: folder)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration < 86400, try await asset.load(.isPlayable) else {
            throw ReviewError("Can’t play " + path)
        }
        var rate = 0.0
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            rate = Double(try await track.load(.nominalFrameRate))
            if rate < 1 || rate > 240 { rate = 24 }
        } else if try await asset.loadTracks(withMediaType: .audio).isEmpty {
            throw ReviewError("No playable tracks in " + path)
        }
        return ProjectMedia(path: path, url: url, seconds: duration, rate: rate)
    }
}

struct AuditionTake: Identifiable {
    var id = UUID().uuidString
    var label: String
    var media: ProjectMedia
    var start: Double = 0
    var voice: ProjectMedia?
    var voiceStart: Double = 0
    var remainingVoice: Double { max(0, (voice?.seconds ?? 0) - voiceStart) }
    mutating func trimVoice(by delta: Double) {
        guard voice != nil else { return }
        // An exhausted replacement stays silent. Keep its full source offset
        // so undoing the trim recovers the same timing on the original.
        voiceStart = max(0, voiceStart + delta)
    }
    var rating = 0
    var verdict = ""
    var raw: OTObject = [:]
    var origin: Double = 0
    var remaining: Double { media.seconds - start }
    var fileName: String { (voice ?? media).url.lastPathComponent }
}

struct TimelineShot: Identifiable {
    var id = UUID().uuidString
    var name: String
    var takes: [AuditionTake]
    var selected: Int = 0
    var frames: Int
    var raw: OTObject = [:]
    var active: AuditionTake { takes[selected] }
}

struct EditTimeline {
    let directory: URL
    var name: String
    var id = UUID().uuidString
    var rate: Double
    var shots: [TimelineShot]
    var raw: OTObject = [:]
    var fileName: String?
    var savedHash: Data?
    var casting: CastingRound?
    var frameCount: Int { shots.reduce(0) { $0 + $1.frames } }
    struct Comparison: Identifiable, Equatable {
        let index: Int
        let start: Int
        var id: Int { index }
    }

    // Derive positions from the current edit, including reordered and trimmed shots.
    var comparisons: [Comparison] {
        var cursor = 0
        var points: [Comparison] = []
        for (index, shot) in shots.enumerated() {
            if shot.takes.count > 1 { points.append(Comparison(index: index, start: cursor)) }
            cursor += shot.frames
        }
        return points
    }

    var notesDirectory: String { "Review-" + id + ".fesreview" }

    static func key(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    private static func identity(_ supplied: Any?, _ fallback: String) -> String {
        if let text = supplied as? String, UUID(uuidString: text) != nil { return text }
        let h = key(fallback)
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map {
            String(h.dropFirst($0.lowerBound).prefix($0.count))
        }.joined(separator: "-")
    }
    static func make(_ folder: URL, paths: [String], compare: Bool) async throws -> Self {
        var takes: [AuditionTake] = []
        for path in paths {
            let media = try await ProjectMedia.load(path, in: folder)
            guard !media.isAudio else { throw ReviewError("Start with a video. Add voice takes from Auditions.") }
            takes.append(AuditionTake(label: media.url.deletingPathExtension().lastPathComponent, media: media))
        }
        guard let first = takes.first else { throw ReviewError("Choose a video.") }
        let rate = first.media.rate
        let shots = (compare ? [first] : takes).map {
            TimelineShot(
                name: compare ? "Audition" : $0.label, takes: compare ? takes : [$0],
                frames: max(1, Int(($0.media.seconds * rate).rounded(.down))))
        }
        return Self(directory: folder, name: folder.lastPathComponent, rate: rate, shots: shots)
    }

    static func read(_ file: String, in folder: URL) async throws -> Self {
        let url = try ProjectMedia.resolve(file, in: folder)
        let bytes = try coordinatedRead(url) { try Data(contentsOf: $0) }
        guard bytes.count < 32_000_000, let root = try JSONSerialization.jsonObject(with: bytes) as? OTObject,
            root.schema == "Timeline.1", let stack = root["tracks"] as? OTObject,
            let tracks = stack["children"] as? [OTObject], tracks.count == 1, let track = tracks.first,
            track["kind"] as? String == "Video", let clips = track["children"] as? [OTObject],
            !clips.isEmpty || root.info["casting"] != nil,
            track["source_range"] as? OTObject == nil, stack["source_range"] as? OTObject == nil
        else {
            throw ReviewError("Choose a linear OTIO timeline with one video track, or open a rendered movie.")
        }
        try stack.checkSimple()
        try track.checkSimple()
        let projectID = identity(root.info["id"], file)
        var cache = [String: ProjectMedia]()
        func media(_ path: String) async throws -> ProjectMedia {
            if let m = cache[path] { return m }
            let m = try await ProjectMedia.load(path, in: folder)
            cache[path] = m
            return m
        }
        var shots: [TimelineShot] = []
        var rate = root.info["rate"] as? Double
        for (index, clip) in clips.enumerated() {
            guard ["Clip.1", "Clip.2"].contains(clip.schema) else {
                throw ReviewError(
                    "Shot \(index+1) uses \(clip.schema). Flatten gaps, transitions and nested edits before import."
                )
            }
            try clip.checkSimple()
            let shotID = identity(clip.info["id"], "\(projectID)-\(index)")
            var refs = clip["media_references"] as? [String: OTObject] ?? [:]
            if let single = clip["media_reference"] as? OTObject { refs = ["DEFAULT_MEDIA": single] }
            let active = clip["active_media_reference_key"] as? String ?? "DEFAULT_MEDIA"
            guard let primary = refs[active], !shots.contains(where: { $0.id == shotID }) else {
                throw ReviewError("Missing active take or duplicate shot ID at shot \(index+1).")
            }
            let range = clip["source_range"] as? OTObject ?? primary["available_range"] as? OTObject
            if let range,
                (range["start_time"] as? OTObject)?.seconds == nil
                    || (range["duration"] as? OTObject)?.seconds == nil
            {
                throw ReviewError("Invalid frame timing at shot \(index+1).")
            }
            let start = (range?["start_time"] as? OTObject)?.seconds ?? 0
            let duration = range?["duration"] as? OTObject
            let order = clip.info["order"] as? [String] ?? []
            let keys = order.count == refs.count && Set(order) == Set(refs.keys) ? order : refs.keys.sorted()
            var takes = [AuditionTake]()
            for k in keys {
                guard let ref = refs[k], ref.schema == "ExternalReference.1",
                    let target = ref["target_url"] as? String
                else {
                    throw ReviewError("Shot \(index+1) needs an external movie reference.")
                }
                let m = try await media(target.removingPercentEncoding ?? target)
                guard !m.isAudio else { throw ReviewError("A picture track needs a video file.") }
                let origin = ((ref["available_range"] as? OTObject)?["start_time"] as? OTObject)?.seconds ?? 0
                let offset = k == active ? start - origin : ref.info["in"] as? Double ?? max(0, start - origin)
                guard offset >= -0.00001, offset < m.seconds else {
                    throw ReviewError("Invalid source in-point for " + target)
                }
                var item = AuditionTake(
                    id: identity(ref.info["id"], shotID + k),
                    label: ref.info["label"] as? String
                        ?? (k == "DEFAULT_MEDIA" ? m.url.deletingPathExtension().lastPathComponent : k), media: m,
                    start: max(0, offset))
                item.raw = ref
                item.origin = origin
                if let sound = ref.info["voice"] as? String {
                    item.voice = try await media(sound)
                    item.voiceStart = ref.info["voiceIn"] as? Double ?? 0
                    // An inactive take can be shorter than the amount trimmed.
                    // Its picture offset is clamped separately from its silent audio tail.
                    guard item.voiceStart.isFinite, item.voiceStart >= 0,
                          item.voiceStart < Double(Int64.max) / 600000 else {
                        throw ReviewError("Invalid voice timing.")
                    }
                }
                item.rating = min(5, max(0, ref.info["rating"] as? Int ?? 0))
                item.verdict = ref.info["verdict"] as? String ?? ""
                guard !takes.contains(where: { $0.id == item.id }) else {
                    throw ReviewError("Duplicate take identifier.")
                }
                takes.append(item)
            }
            guard let selected = keys.firstIndex(of: active) else { throw ReviewError("Missing take.") }
            let chosen = takes[selected]
            let fps = rate ?? duration?["rate"] as? Double ?? chosen.media.rate
            guard (1...240).contains(fps) else { throw ReviewError("Invalid timeline frame rate.") }
            rate = fps
            let length = duration?.seconds ?? chosen.remaining
            guard length > 0, length <= chosen.remaining + 0.5 / fps, (length * fps).rounded() >= 1 else {
                throw ReviewError("Shot \(index+1) extends beyond the available video.")
            }
            shots.append(
                TimelineShot(
                    id: shotID, name: clip["name"] as? String ?? "Shot \(index+1)", takes: takes,
                    selected: selected, frames: Int((length * fps).rounded()), raw: clip))
        }
        var project = Self(
            directory: folder, name: root["name"] as? String ?? file, id: projectID, rate: rate ?? 24,
            shots: shots, raw: root, fileName: file, savedHash: Data(SHA256.hash(data: bytes)))
        project.casting = try CastingRound.parse(project)
        return project
    }

    func data() throws -> Data {
        func rt(_ n: Double) -> OTObject { ["OTIO_SCHEMA": "RationalTime.1", "value": n, "rate": rate] }
        var root = raw
        root["OTIO_SCHEMA"] = "Timeline.1"
        root["name"] = name
        root.updateInfo(["id": id, "rate": rate, "notes": notesDirectory])
        var stack = root["tracks"] as? OTObject ?? ["OTIO_SCHEMA": "Stack.1", "name": "tracks"]
        var track =
            (stack["children"] as? [OTObject])?.first ?? [
                "OTIO_SCHEMA": "Track.1", "kind": "Video", "name": "Picture",
            ]
        track["children"] = shots.map { shot -> OTObject in
            var clip = shot.raw
            clip["OTIO_SCHEMA"] = "Clip.2"
            clip["name"] = shot.name
            clip["source_range"] = [
                "OTIO_SCHEMA": "TimeRange.1", "start_time": rt((shot.active.origin + shot.active.start) * rate),
                "duration": rt(Double(shot.frames)),
            ]
            clip.removeValue(forKey: "media_reference")
            var refs: [String: OTObject] = [:]
            for take in shot.takes {
                var ref = take.raw
                ref["OTIO_SCHEMA"] = "ExternalReference.1"
                ref["target_url"] = take.media.path.addingPercentEncoding(
                    withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "%?#")))
                ref.updateInfo([
                    "id": take.id, "label": take.label, "rating": take.rating, "verdict": take.verdict,
                    "in": take.start,
                    "voice": take.voice?.path as Any? ?? NSNull(), "voiceIn": take.voiceStart,
                    "review": "\(notesDirectory)/\(shot.id)/\(take.id)/review/review.json",
                ])
                refs[take.id] = ref
            }
            clip["media_references"] = refs
            clip["active_media_reference_key"] = shot.active.id
            clip.updateInfo(["id": shot.id, "order": shot.takes.map(\.id)])
            return clip
        }
        stack["children"] = [track]
        root["tracks"] = stack
        return try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    var locationLabel: String {
        if directory.standardizedFileURL.deletingLastPathComponent().path == ProjectArchive.library.standardizedFileURL.path {
            return "On this device · Projects"
        }
        return "Folder · " + directory.lastPathComponent
    }

    @MainActor var locationPath: String {
        let docs = URL.documentsDirectory.standardizedFileURL.path + "/"
        let path = directory.standardizedFileURL.path
        if path.hasPrefix(docs) {
            let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
            return "Files → On My " + device + " → fesReview → " + String(path.dropFirst(docs.count)).replacingOccurrences(of: "/", with: " → ")
        }
        return "Selected folder → " + directory.lastPathComponent
    }

    private var safeBase: String {
        let safe = String(name.filter { !$0.isNewline && !"/:\\?".contains($0) }.prefix(48))
        return safe.isEmpty || safe.hasPrefix(".") ? "Timeline" : safe
    }

    // Save to the opened file only if it still contains the bytes we read. A
    // changed or missing file can be rescued with Save New Revision instead.
    func saved(newRevision: Bool) throws -> Self {
        let bytes = try data()
        let hash = Data(SHA256.hash(data: bytes))
        var result = self
        if newRevision {
            result.fileName = try saveRevision(bytes: bytes)
        } else {
            let file = fileName ?? (safeBase + ".otio")
            let url = directory.appendingPathComponent(file)
            var failure: NSError?
            var write: Result<Void, Error>?
            NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &failure) { target in
                write = Result {
                    if let savedHash {
                        guard let original = try? Review.regularFile(target),
                            let previous = try? Data(contentsOf: original),
                            Data(SHA256.hash(data: previous)) == savedHash else {
                            throw ReviewError("The timeline changed or moved. Use Save New Revision to keep both versions.")
                        }
                        try bytes.write(to: target, options: .atomic)
                    } else {
                        guard !FileManager.default.fileExists(atPath: target.path) else {
                            throw ReviewError("A timeline with this name exists. Use Save New Revision instead.")
                        }
                        try bytes.write(to: target, options: .withoutOverwriting)
                    }
                }
            }
            if let failure { throw failure }
            guard let write else { throw ReviewError("Couldn’t save the timeline.") }
            try write.get()
            result.fileName = file
        }
        result.savedHash = hash
        return result
    }

    func saveRevision() throws -> String { try saveRevision(bytes: data()) }

    private func saveRevision(bytes: Data) throws -> String {
        let base = String(name.filter { !$0.isNewline && !"/:\\".contains($0) }.prefix(48))
        for n in 1...9999 {
            let file = (base.isEmpty ? "Timeline" : base) + String(format: " - r%03d.otio", n)
            let url = directory.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) { continue }
            var failure: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &failure) { dest in
                result = Result { try bytes.write(to: dest, options: .withoutOverwriting) }
            }
            if let failure { throw failure }
            guard let result else { throw ReviewError("Couldn’t write this folder.") }
            try result.get()
            return file
        }
        throw ReviewError("Choose another project name.")
    }
}
