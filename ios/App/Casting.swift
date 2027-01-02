import AVFoundation
import Foundation
import CryptoKit

struct CharacterProfile: Codable, Equatable, Identifiable {
    let id: String
    let label: String
    let fields: [String: String]
    static let keys = [
        "personality", "motivation", "backstory", "relationships", "mannerisms", "speech", "purpose", "arc",
        "continuity",
    ]
    static func title(_ key: String) -> String {
        switch key {
        case "speech": return "Speech and vocabulary"
        case "purpose": return "Story role"
        case "arc": return "Character arc"
        default: return key.capitalized
        }
    }
    var valid: Bool {
        guard !fields.isEmpty,
            fields.allSatisfy({ key, value in
                Self.keys.contains(key) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !value.contains("\0") && value.unicodeScalars.count <= 4096
            })
        else { return false }
        let bytes = Self.keys.map { fields[$0] ?? "" }.joined(separator: "\0").utf8
        return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined() == id
    }
}

struct CastingRound {
    struct Cue: Codable { let id: String; let text: String }
    struct Header: Decodable {
        let version: Int
        let role: String
        let characters: [CharacterProfile]?
        let characterShotID: String?
        let voiceShotID: String?
        let lookShotID: String?
        let cues: [Cue]
        let poses: [String]
    }
    let role: String
    let characters: [CharacterProfile]
    let characterShotID: String?
    let voices: Int?
    let looks: Int?
    let cues: [Cue]
    let poses: [String]
    let starts: [[Double]]
    let duration: Double
    var timed: Bool { !starts.isEmpty && !starts[0].isEmpty }
    func range(_ i: Int, _ cue: Int?) -> Range<Double> {
        guard let cue, starts.indices.contains(i), starts[i].indices.contains(cue) else { return 0..<duration }
        let values = starts[i]
        return values[cue]..<(cue + 1 < values.count ? values[cue + 1] : duration)
    }

    // Early casting ZIPs predate the header. Require the complete blind slate
    // pattern so ordinary A/B movie and sync comparisons stay in Review.
    static func recognizes(_ root: OTObject) -> Bool {
        if root.info["casting"] != nil { return true }
        guard let name = root["name"] as? String, name.lowercased().contains("casting"),
            let stack = root["tracks"] as? OTObject, let track = (stack["children"] as? [OTObject])?.first,
            let clips = track["children"] as? [OTObject], (1...2).contains(clips.count)
        else { return false }
        return clips.enumerated().allSatisfy { i, clip in
            guard clip.info["comparisonMode"] as? String == (i == 0 ? "voice-sync" : "picture-only"),
                let refs = clip["media_references"] as? [String: OTObject], refs.count >= 2 else { return false }
            return refs.values.allSatisfy { ($0.info["label"] as? String)?.hasPrefix(i == 0 ? "Voice " : "Look ") == true }
        }
    }

    private static func verify(_ media: ProjectMedia, expected: Any?) throws {
        guard let hash = expected as? String,
            try coordinatedRead(media.url, { try Source.identify($0, name: media.path).sha256 }) == hash
        else { throw ReviewError("Casting media changed. Reopen the original ZIP to verify " + media.path + ".") }
    }

    static func parse(_ project: EditTimeline) throws -> Self? {
        guard recognizes(project.raw) else { return nil }
        let bad = ReviewError("Casting groups or cue times are inconsistent. Reopen the original casting package.")
        let clips = project.shots
        let ids = clips.flatMap { $0.takes.map(\.id) }
        guard Set(ids).count == ids.count else { throw bad }
        var voice: Int?, look: Int?
        for (i, clip) in clips.enumerated() {
            guard clip.takes.count >= 2 else { throw bad }
            switch clip.raw.info["comparisonMode"] as? String {
            case "voice-sync" where voice == nil: voice = i
            case "picture-only" where look == nil: look = i
            default: throw bad
            }
        }
        var role = project.name, cues = [Cue](), poses = [String]()
        var characters = [CharacterProfile]()
        var characterShotID: String?
        let duration = clips.isEmpty ? 0 : Double(clips[voice ?? 0].frames) / project.rate
        var starts = [[Double]]()
        if let raw = project.raw.info["casting"] {
            guard let object = raw as? OTObject,
                let header = try? JSONDecoder().decode(Header.self, from: JSONSerialization.data(withJSONObject: object)),
                [1, 2].contains(header.version), !header.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                header.cues.isEmpty == (voice == nil),
                header.cues.allSatisfy({ !$0.id.isEmpty && !$0.text.isEmpty }),
                header.poses.allSatisfy({ !$0.isEmpty }),
                header.voiceShotID == voice.map({ clips[$0].id }), header.lookShotID == look.map({ clips[$0].id }),
                header.poses.isEmpty || (look != nil && header.poses.count == 2),
                Set(header.cues.map(\.id)).count == header.cues.count
            else { throw bad }
            if header.version == 2 {
                guard let group = header.characterShotID, UUID(uuidString: group) != nil,
                    !clips.contains(where: { $0.id == group }),
                    let values = header.characters, (1...16).contains(values.count),
                    values.enumerated().allSatisfy({ i, c in
                        c.valid && c.label == String(format: "Character %02d", i + 1)
                    }),
                    Set(values.map(\.id) + ids).count == values.count + ids.count
                else { throw bad }
                characters = values
                characterShotID = group
            } else if header.characters != nil || header.characterShotID != nil || clips.isEmpty {
                throw bad
            }
            for (i, clip) in clips.enumerated() {
                for (n, take) in clip.takes.enumerated() {
                    let spoken = i == voice
                    let label = spoken ? "Voice " + String("ABCDEFGHIJKLMNOP".dropFirst(n).prefix(1))
                                       : String(format: "Look %02d", n + 1)
                    guard take.label == label, spoken == (take.voice != nil) else { throw bad }
                    try verify(take.media, expected: take.raw.info["pictureSHA256"])
                    if let recording = take.voice {
                        guard recording.seconds - take.voiceStart + 0.5 / project.rate >= duration else { throw bad }
                        try verify(recording, expected: take.raw.info["voiceSHA256"])
                    }
                }
            }
            role = header.role
            poses = header.poses
            cues = header.cues
        }
        if let voice {
            let takes = clips[voice].takes
            guard takes.count <= 16, takes.allSatisfy({ $0.voice?.isAudio == true }) else { throw bad }
            if starts.isEmpty {
                for take in takes {
                    guard let raw = take.raw.info["cueStarts"] else { continue }
                    guard let times = raw as? [Double], !times.isEmpty, times.count == cues.count,
                          times.allSatisfy({ $0 >= 0 && $0 < duration }),
                          zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }) else { throw bad }
                    starts.append(times)
                }
                guard starts.isEmpty || starts.count == takes.count else { throw bad }
            }
        }
        return Self(
            role: role, characters: characters, characterShotID: characterShotID, voices: voice, looks: look,
            cues: cues, poses: poses, starts: starts, duration: duration)
    }
}

enum CastingVote: String, Codable, CaseIterable {
    case unrated, select, shortlist, pass, retake
    var title: String {
        switch self {
        case .unrated: "Clear decision"
        case .select: "Select"
        case .shortlist: "Shortlist"
        case .pass: "Pass"
        case .retake: "Request another take"
        }
    }
    var icon: String {
        switch self {
        case .unrated: "minus.circle"
        case .select: "checkmark.circle.fill"
        case .shortlist: "star.fill"
        case .pass: "xmark.circle"
        case .retake: "arrow.counterclockwise.circle"
        }
    }
}

struct CastingBallot: Codable, Equatable {
    struct Choice: Codable, Equatable, Identifiable {
        let shot_id: String
        let take_id: String
        let label: String
        var status: CastingVote = .unrated
        var reason = ""
        var annotations: [String: String]?
        var id: String { take_id }
    }
    var version = 1
    let project_id: String
    var choices: [Choice]
    var newVoices: Int?
    var cloneIfLocal: Bool?

    mutating func decideVoice(_ take: String, group: String, recast: Int? = nil,
                              keep: Bool? = nil, clone: Bool? = nil) {
        guard let index = choices.firstIndex(where: { $0.id == take && $0.shot_id == group }) else { return }
        if let clone {
            if choices[index].status == .select { cloneIfLocal = clone }
            return
        }
        if let recast {
            let existing = choices.filter { $0.shot_id == group && $0.status == .shortlist }.count
            if keep == true && choices[index].status != .shortlist && existing >= 5 { return }
            for i in choices.indices where choices[i].shot_id == group && choices[i].status != .shortlist {
                choices[i].status = .unrated
            }
            if let keep { choices[index].status = keep ? .shortlist : .unrated }
            let count = choices.filter { $0.shot_id == group && $0.status == .shortlist }.count
            let requested = keep != nil && recast + existing == 6 ? 6 - count : recast
            newVoices = min(max(1, requested), max(1, 6 - count))
            cloneIfLocal = nil
        } else {
            for i in choices.indices where choices[i].shot_id == group {
                choices[i].status = i == index ? .select : .unrated
            }
            newVoices = nil
            cloneIfLocal = false
        }
    }

    init(_ project: EditTimeline) {
        project_id = project.id
        choices = project.shots.flatMap { shot in
            shot.takes.map { Choice(shot_id: shot.id, take_id: $0.id, label: $0.label) }
        }
        if let round = project.casting, let group = round.characterShotID {
            version = 2
            choices += round.characters.map { Choice(shot_id: group, take_id: $0.id, label: $0.label) }
        }
    }
    mutating func annotate(_ id: String, field: String, text: String) {
        guard let index = choices.firstIndex(where: { $0.id == id }) else { return }
        var notes = choices[index].annotations ?? [:]
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        notes[field] = value.isEmpty ? nil : value
        choices[index].annotations = notes.isEmpty ? nil : notes
    }
    func choice(_ take: AuditionTake) -> Choice? { choices.first { $0.id == take.id } }

    mutating func update(_ id: String, vote: CastingVote? = nil, reason: String? = nil) {
        guard let i = choices.firstIndex(where: { $0.id == id }) else { return }
        if let vote {
            if vote == .select {
                for j in choices.indices where choices[j].shot_id == choices[i].shot_id && choices[j].status == .select {
                    choices[j].status = .unrated
                }
            }
            choices[i].status = vote
        }
        if let reason { choices[i].reason = String(reason.unicodeScalars.prefix(4096)) }
    }
    static func read(_ project: EditTimeline) throws -> Self {
        let blank = Self(project)
        let relative = project.notesDirectory + "/Casting.json"
        guard FileManager.default.fileExists(atPath: project.directory.appendingPathComponent(relative).path) else { return blank }
        let file = try ProjectMedia.resolve(relative, in: project.directory)
        return try coordinatedRead(file) { try decode($0, blank, project.casting) }
    }
    private static func decode(_ file: URL, _ blank: Self, _ round: CastingRound?) throws -> Self {
        let invalid = ReviewError("The saved ballot does not match this casting round. Your existing votes were preserved.")
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 8_000_000,
            let value = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: file)),
            value.version == blank.version,
            value.choices.allSatisfy({ row in
                guard let notes = row.annotations else { return true }
                guard let character = round?.characters.first(where: { $0.id == row.id }) else { return false }
                return notes.allSatisfy { key, text in
                    character.fields[key] != nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && text.unicodeScalars.count <= 4096
                }
            }),
            value.project_id == blank.project_id, value.choices.count == blank.choices.count,
            Set(value.choices.map(\.id)).count == value.choices.count,
            value.choices.allSatisfy({ row in row.reason.unicodeScalars.count <= 4096 && blank.choices.contains { $0.id == row.id && $0.shot_id == row.shot_id && $0.label == row.label } }),
            Dictionary(grouping: value.choices.filter { $0.status == .select }, by: \.shot_id).values.allSatisfy({ $0.count == 1 })
        else { throw invalid }
        return value
    }
    func save(_ project: EditTimeline, replacing previous: Self) throws {
        let folder = project.directory.appendingPathComponent(project.notesDirectory, isDirectory: true)
        try LocalReviews.ensureDirectory(folder)
        let file = folder.appendingPathComponent("Casting.json")
        let data = try JSONEncoder().encode(self)
        var problem: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &problem) { target in
            result = Result {
                let blank = Self(project)
                let old = FileManager.default.fileExists(atPath: target.path)
                    ? try Self.decode(Review.regularFile(target), blank, project.casting) : blank
                guard old == previous else { throw ReviewError("The ballot changed elsewhere. Reopen the project before voting.") }
                try data.write(to: target, options: .atomic)
            }
        }
        if let problem { throw problem }
        guard let result else { throw ReviewError("Couldn’t save the ballot.") }
        try result.get()
    }
}
