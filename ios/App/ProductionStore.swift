import AVFoundation
import CryptoKit
import Foundation
import SwiftUI

struct ReviewAccess: Codable, Equatable {
  enum Level: String, Codable, CaseIterable {
    case unclassified
    case local = "local-only"
    case remote = "remote-cleared"

    var label: String {
      switch self {
      case .unclassified: "Unclassified"
      case .local: "Local only"
      case .remote: "Remote cleared"
      }
    }
  }
  let asset, previous: String
  let access: Level
  let fixed: Bool
}

struct DeskItem: Codable, Identifiable, Equatable {
  struct Block: Codable, Identifiable, Equatable {
    let id, text: String

    // Never preview or fetch an imported URL. Opening the displayed host is explicit.
    var publicSource: URL? {
      guard id.hasPrefix("link"), text.utf8.count <= 2048,
        let u = URLComponents(string: text), u.scheme == "https",
        u.user == nil, u.password == nil, u.port == nil, u.query == nil,
        let host = u.host, host.range(of: #"^(?:[a-z0-9-]+\.)+[a-z]{2,}$"#, options: .regularExpression) != nil,
        !host.hasSuffix(".local"), !host.hasSuffix(".internal"), !host.hasSuffix(".localhost"),
        u.percentEncodedHost == host, !u.path.contains("\\")
      else { return nil }
      return u.url
    }
  }
  var isEvidence: Bool { kind == "direction" && blocks.first?.id == "claim" }
  struct Media: Codable, Equatable { let file, label: String }
  let id, subject, title, kind, show, season, episode, details: String
  let revision: Int
  let refs: [String]
  let blocks: [Block]
  let questions: [Block]?
  enum DecisionMode: String, Codable { case draft = "draft-v1", stage = "stage-v1" }
  let decisionMode: DecisionMode?
  let media: [Media]
  let reviewAccess: ReviewAccess?
  var readingCopy: String { blocks.map(\.text).joined(separator: "\n\n") }
  var path: String { [show, season, episode].filter { !$0.isEmpty }.joined(separator: "  /  ") }
  var icon: String {
    switch kind {
    case "story", "direction": "doc.text"
    case "classification": "lock.shield"
    case "asset", "catalog": "photo.stack"
    case "model", "simulation": "cube"
    case "audio": "waveform"
    case "casting": "person.2"
    case "projection": "videoprojector"
    default: "film"
    }
  }
}
// An omitted mode preserves legacy forms. Explicit null is a malformed scope.
private extension KeyedDecodingContainer {
  func decodeIfPresent(_ type: [String: ExecutionSummary].Type, forKey key: Key) throws
    -> [String: ExecutionSummary]? {
    contains(key) ? try decode(type, forKey: key) : nil
  }
  func decodeIfPresent(_ type: [String: ApplicationResult].Type, forKey key: Key) throws
    -> [String: ApplicationResult]? {
    contains(key) ? try decode(type, forKey: key) : nil
  }
  func decodeIfPresent(_ type: DeskItem.DecisionMode.Type, forKey key: Key) throws
    -> DeskItem.DecisionMode?
  {
    contains(key) ? try decode(type, forKey: key) : nil
  }
}

extension DeskItem.DecisionMode {
  static func removingPassage(_ anchor: [String: String]) -> [String: String] {
    anchor.filter { $0.key != "block" && $0.key != "quote" }
  }

  var approval: String { self == .draft ? "Approve for draft" : "Approve this stage" }

  func submission(_ requested: String, reviewed: Bool, comment: String, anchor: [String: String])
    throws -> (text: String, anchor: [String: String])
  {
    let note = comment.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let result = choice(requested, reviewed: reviewed, note: note) else {
      throw ReviewError("Confirm your review and complete the required note.")
    }
    // A stage pass covers the assignment. Opening a player, model or passage
    // automatically captures a position, even if the reviewer wrote nothing.
    var fields = anchor
    if self == .stage && result == "pass" {
      let position: Set<String> = [
        "block", "quote", "file", "seconds", "layer", "opacity", "x", "y",
        "camera", "object", "point", "hidden",
      ]
      fields = anchor.filter { !position.contains($0.key) }
    }
    fields["decision"] = result
    fields["reviewed"] = rawValue
    fields["note"] = note.isEmpty ? nil : note
    return (note.isEmpty ? approval : note, fields)
  }

  func choice(_ requested: String, reviewed: Bool, note: String) -> String? {
    guard reviewed else { return nil }
    let blank = note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    if requested == "pass" { return blank ? "pass" : "notes" }
    guard !blank, ["notes", "rework", "uncertain"].contains(requested)
      || (self == .draft && requested == "check")
    else { return nil }
    return requested
  }
}

struct DeskEvent: Codable, Identifiable {
  let version: Int
  let library, id, author, item, action, text: String
  let revision: Int
  let parent: String?
  let created: Double
  let anchor: [String: String]
  let attachments: [String]

  func matchesPriority(_ key: String, library current: String?, row: DeskItem, author reviewer: String) -> Bool {
    library == current && item == row.id && revision == row.revision && author == reviewer &&
      action == "note" && parent == nil && attachments.isEmpty && anchor == ["priorityV1": key]
  }
}
struct DeskRequest: Codable, Identifiable {
  enum State: String, Codable { case action, waiting, library, history }
  let item, label: String
  let state: State
  var id: String { item }
}
// A production snapshot is informational. Only DeskRequest controls review authority.
struct DeskActivity: Codable {
  enum State: String, Codable { case queued, running, stalled, checking }
  enum Display: String, CaseIterable {
    case review = "Ready to review", listener = "Needs a listener", research = "Needs a researcher"
    case access = "Access needed", sent = "Awaiting update", production = "With production"
    case queued = "Queued", running = "In progress", stalled = "Blocked", repair = "Production needs repair"
    case checking = "Checking results", stale = "Update overdue", unknown = "Waiting on production"

    // Use the assignment state for the heading. A production report can
    // contain instructions for an operator, even when no review is due.
    var stepTitle: String {
      switch self {
      case .review: "Ready for review"
      case .listener: "Independent listener needed"
      case .research: "Researcher needed"
      case .sent: "Submission status"
      case .queued: "Queued for production"
      case .running: "Production in progress"
      case .checking: "Production is checking results"
      case .stalled: "Production blocked"
      case .stale: "Production update overdue"
      case .access, .production, .unknown, .repair: rawValue
      }
    }

    var icon: String {
      switch self {
      case .review: "checklist"
      case .listener: "headphones"
      case .research: "book"
      case .access: "lock"
      case .sent: "tray"
      case .production: "desktopcomputer"
      case .queued: "clock"
      case .running: "gearshape.2"
      case .stalled, .repair: "exclamationmark.triangle"
      case .checking: "doc.text.magnifyingglass"
      case .stale: "clock.badge.exclamationmark"
      case .unknown: "hourglass"
      }
    }
  }
  let state: State
  let since, checked: Int

  func display(at now: Date) -> Display {
    switch state {
    case .running: return .running
    case .queued: return .queued
    case .stalled: return .stalled
    case .checking: return .checking
    }
  }
}

enum PerformanceAction: String, CaseIterable {
  case keep, reading, script, edit
  var title: String {
    switch self {
    case .keep: "Keep performance"
    case .reading: "Request new reading"
    case .script: "Return to script"
    case .edit: "Request editing change"
    }
  }
  var detail: String {
    switch self {
    case .keep: "Tell production what to preserve. Final take selection stays separate."
    case .reading: "Keep the words. Describe how the delivery should change. No credits are spent."
    case .script: "Ask for a revised draft. This pauses new recording orders for this episode revision once production receives it. Existing orders may finish."
    case .edit: "Keep the recording. Describe a change to timing, cuts or the mix."
    }
  }
}

struct PerformanceMark {
  let offer: String
  let cue: Int
  let ms: Int
  var label: String {
    let time = String(format: "%d:%02d.%03d", ms / 60000, (ms / 1000) % 60, ms % 1000)
    return (cue == 0 ? "Mix" : "Cue \(cue)") + " · " + time
  }
  func valid(_ current: AudioDeskOffer) -> Bool {
    guard current.token == offer, current.outcome == nil, (0...86_400_000).contains(ms) else { return false }
    if current.listen { return cue == 0 && ms * current.fps < current.frames * 1000 }
    return cue > 0 && current.lines.contains { $0.number == cue && $0.take != nil }
  }
}

struct AudioDeskOffer: Codable {
  struct Line: Codable, Identifiable {
    let number: Int
    let role, text: String
    let take: String?
    let flags: Int
    var id: Int { number }
  }

  let token, sha256: String
  let lines: [Line]
  let questions: [String: String]
  let frames, fps: Int
  var outcome: String?
  var listen: Bool { lines.isEmpty }
  var filename: String {
    (listen ? "Listen-" : "Takes-") + String(token.prefix(12)).uppercased() + (listen ? ".wav" : ".zip")
  }
  var required: [String] { listen ? [sha256] : lines.compactMap(\.take) }

  func valid(_ job: DeskAssignment) -> Bool {
    func digest(_ s: String) -> Bool { DeskStore.blob(s + ".wav") }
    guard job.state == .ready, digest(token),
      outcome == nil || ["recorded","rework","held","requested","selected","blocked"].contains(outcome),
      questions.count <= 16, questions.allSatisfy({ DeskStore.valid($0.key) && (1...500).contains($0.value.count) })
      else { return false }
    if listen {
      return job.cues.isEmpty && digest(sha256) && (1...240).contains(fps)
        && (2...100_000_000).contains(frames)
    }
    guard frames == 0, fps == 0, questions.isEmpty,
      lines.map(\.number) == job.cues.map(\.number),
      required.isEmpty ? sha256.isEmpty : digest(sha256) else { return false }
    return zip(lines, job.cues).allSatisfy { line, cue in
      line.role.count <= 160 && line.text.count <= 5000 && (0...1000).contains(line.flags)
        && (line.take.map(digest) ?? true)
        && ((cue.state == .fits || cue.state == .timing) == (line.take != nil))
    }
  }
}

// One protected draft per library, episode, revision, assignment and audio digest.
struct ListenDraft: Codable, Equatable {
  let binding: String
  var answers: [String:String] = [:]
  var page = 0
  var complete = false
  var position = 0.0
  struct Moment: Codable, Equatable {
    let frame: Int
    var text: String
  }
  // Optional for drafts saved before timed observations were supported.
  var moments: [Moment]?
  var note: String?
  var ratings: [String:String]?
  var reviewerID: String?
  // The nil slot is the protected draft written by older clients.
  var slot: UUID?
  var hasWriting: Bool {
    ratings?.values.contains(where: { !$0.isEmpty }) == true ||
      !(reviewerID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
      !answers.isEmpty || !(moments ?? []).isEmpty || !(note ?? "").isEmpty
  }
  struct Saved: Identifiable {
    let slot: UUID?
    let modified: Date
    var id: String { slot?.uuidString ?? "original" }
  }
  static func saved(_ root: URL, _ key: String) throws -> [Saved] {
    let prefix = "listen-" + key + "-"
    return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])
      .compactMap { url -> Saved? in
        let name = url.lastPathComponent
        guard name.hasSuffix(".json") else { return nil }
        let slot = UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(5)))
        guard name == file(root, key, slot: slot).lastPathComponent else { return nil }
        let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return Saved(slot: slot, modified: date ?? .distantPast)
      }.sorted { $0.modified > $1.modified }
  }

  static func key(_ item: DeskItem, _ offer: AudioDeskOffer) -> String {
    let parts = [item.id, String(item.revision), offer.token + (offer.outcome == "held" ? "-fresh" : ""), offer.sha256,
                 String(offer.frames), String(offer.fps)] +
      offer.questions.keys.sorted().flatMap { [$0, offer.questions[$0] ?? ""] }
    return DeskStore.hash(Data(parts.map { "\($0.utf8.count):\($0)" }.joined().utf8))
  }
  static func file(_ root: URL, _ key: String, slot: UUID? = nil) -> URL {
    root.appendingPathComponent("listen-" + key + (slot.map { "-" + $0.uuidString } ?? "") + ".json")
  }
  static func load(_ root: URL, _ key: String, slot: UUID? = nil) throws -> Self {
    let url = file(root, key, slot: slot)
    guard FileManager.default.fileExists(atPath: url.path) else { return Self(binding: key) }
    let candidate = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    guard candidate.binding == key, candidate.slot == slot, candidate.position >= 0, candidate.page >= 0 else {
      throw ReviewError("The saved listen belongs to a different assignment.")
    }
    return candidate
  }
  func persist(_ root: URL) throws {
    try JSONEncoder().encode(self).write(to: Self.file(root, binding, slot: slot), options: [.atomic, .completeFileProtection])
  }
  func payload(_ item: DeskItem, _ offer: AudioDeskOffer, forConfirmation: Bool = false) throws -> [String:String] {
    let required = ["retelling", "heard", "score"] + Array(offer.questions.keys)
    guard offer.listen, binding == Self.key(item, offer), complete || forConfirmation,
      required.allSatisfy({ answers[$0]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }),
      ["3","2","1","0","?"].contains(answers["score"] ?? "") else {
      throw ReviewError("Answer each question for this edition.")
    }
    var result = answers.filter { required.contains($0.key) }
    if let fix = answers["correction"], !fix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      result["correction"] = fix
    }
    if let time = answers["frame"], let n = Int(time), (0..<offer.frames).contains(n) {
      result["frame"] = time
    }
    if let moments, !moments.isEmpty {
      guard moments.count <= 32, moments.allSatisfy({
        (0..<offer.frames).contains($0.frame) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && $0.text.utf8.count <= 1000
      }) else { throw ReviewError("Finish or remove each timestamped note before submitting.") }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      result["$moments"] = String(decoding: try encoder.encode(moments), as: UTF8.self)
    }
    result["$playback"] = offer.sha256
    return result
  }
}

struct EpisodeResponse: Codable {
  struct Review: Codable {
    let format, reviewer: String
    let choices: [String:String]
    let feedback: String
    let moments: [ListenDraft.Moment]
    let audio_only, first_viewing, full_playback, independent: Bool
  }
  let mix: String
  let review: Review

  // Keep display labels separate from the versioned answer codes.
  static let options = [
    ["clear","mostly","lost"], ["loved","liked","okay","disliked"],
    ["great","improve","distracting"], ["yes","concerns","no"], ["as-is","minor","revise"]
  ]
  static let keys = ["clarity","enjoyment","quality","suitability","recommendation"]

  init(_ draft: ListenDraft, offer: AudioDeskOffer, confirmed: Bool) throws {
    let id = (draft.reviewerID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let answers = draft.ratings ?? [:]
    guard confirmed, offer.listen, offer.outcome == nil, (1...100).contains(id.unicodeScalars.count),
      answers.count == Self.keys.count, Self.keys.indices.allSatisfy({
        Self.options[$0].contains(answers[Self.keys[$0]] ?? "")
      }) else { throw ReviewError("Choose five answers, identify yourself and confirm the full listen.") }
    let moments = draft.moments ?? []
    guard (draft.note ?? "").utf8.count <= 8000, moments.count <= 32,
      moments.allSatisfy({ (0..<offer.frames).contains($0.frame) && $0.text.utf8.count <= 1000
        && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    else { throw ReviewError("Shorten the feedback and finish or remove each timed note.") }
    mix = offer.sha256
    review = Review(format: "episode-v1", reviewer: id, choices: answers,
                    feedback: draft.note ?? "", moments: moments, audio_only: true,
                    first_viewing: confirmed, full_playback: confirmed, independent: confirmed)
  }
}

// The final attestation must be made again after reopening. Never store it here.
struct ListenerDetails: Codable, Equatable {
  let binding: String
  var reviewer = "", evidence = "", seconds = "", setup = "", repair = "", kind = "edit"

  static func key(_ item: DeskItem, _ offer: AudioDeskOffer, original: String, author: String) -> String {
    let parts = [ListenDraft.key(item, offer), original, author]
    return DeskStore.hash(Data(parts.map { "\($0.utf8.count):\($0)" }.joined().utf8))
  }
  static func file(_ root: URL, _ key: String) -> URL {
    root.appendingPathComponent("confirmation-" + key + ".json")
  }
  static func load(_ root: URL, _ key: String) throws -> Self {
    let url = file(root, key)
    guard FileManager.default.fileExists(atPath: url.path) else { return Self(binding: key) }
    let draft = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    guard draft.binding == key else { throw ReviewError("These details belong to another listen.") }
    return draft
  }
  func persist(_ root: URL) throws {
    try JSONEncoder().encode(self).write(to: Self.file(root, binding), options: [.atomic, .completeFileProtection])
  }
}

struct RightsChecklist: Codable {
  struct Detail: Codable {
    let title, origin, preview, basis, need, credit, lane: String
    var outcome: String? = nil
    var territory: String? = nil
    var fileCheck: String? = nil
    var credits: Int? = nil
    var estimate: String? = nil
    var until: String? = nil
    var sourceEnd: String? = nil
    var needsRenewal: Bool {
      guard let sourceEnd else { return false }
      return sourceEnd < Terms.dayFormatter().string(from: Date())
    }
    static func clean(_ s: String, limit: Int = 240) -> Bool {
      !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && s.unicodeScalars.count <= limit &&
        s.range(of: #"[/\\{}<>\p{C}]|(?i:file|data|javascript):|[\w.-]+@[\w.-]+|\b[A-Fa-f0-9]{40,}\b"#,
          options: .regularExpression) == nil
    }
    var valid: Bool {
      guard ["evidence","check","decision"].contains(lane), Self.clean(credit, limit: 72),
        sourceEnd.map({ $0.range(of: #"^\d{4}-\d{2}-\d{2}\z"#, options: .regularExpression) != nil &&
          Terms.dayFormatter().date(from: $0) != nil }) != false,
        fileCheck.map({ ["matched","missing","changed","unknown"].contains($0) }) != false,
        territory.map({ Self.clean($0, limit: 80) && fileCheck == "matched" }) != false,
        [title,origin,preview,basis,need,outcome,estimate,until].compactMap({ $0 }).allSatisfy({ Self.clean($0) })
      else { return false }
      if let credits {
        return (1...10_000_000).contains(credits) && estimate != nil &&
          until?.range(of: #"^\d{4}-\d{2}-\d{2}\z"#, options: .regularExpression) != nil
      }
      return estimate == nil && until == nil
    }
  }
  struct Source: Codable, Identifiable {
    let id, kind, reason: String
    let shots: [Int]
    var detail: Detail? = nil
    var name: String {
      if let detail { return detail.title }
      let category = kind == "voice" ? "Voice" : kind == "sound" ? "Music or sound" : "Visual"
      return category + " · " + id
    }
    var explanation: String {
      switch reason {
      case "study": "Reference use only. Provide production permission or replace it."
      case "territory": "Permission does not cover the planned territory."
      case "expired": "Permission has expired."
      default: "The production rights review is incomplete."
      }
    }
  }
  let token, state, last: String
  let count: Int
  let sources: [Source]
  var openChoices: [Source] {
    sources.filter { $0.detail?.lane == "decision" && $0.detail?.outcome == nil }
  }
  func sharedTerritory(_ selected: Set<String>) -> String? {
    let rows = sources.filter { selected.contains($0.id) }
    guard !rows.isEmpty, rows.count == selected.count,
      let region = rows.first?.detail?.territory,
      rows.allSatisfy({ $0.detail?.territory == region && $0.detail?.fileCheck == "matched" })
    else { return nil }
    return region
  }
  var progress: String {
    let count = openChoices.count
    if count > 0 { return count == 1 ? "One source needs your decision" : "\(count) sources need your decision" }
    switch state {
    case "blocked": return "Production checks · \(sources.count) open"
    case "unavailable": return "Source report needs a refresh"
    default: return "Source checks complete"
    }
  }
  var valid: Bool {
    DeskStore.blob(token + ".wav") && ["blocked","unavailable","enrollment"].contains(state)
      && ["none","evidence","replace","refresh","multiple"].contains(last) && (0...500).contains(count)
      && (state == "blocked") == !sources.isEmpty && sources.count <= 500
      && Set(sources.map { $0.id }).count == sources.count && sources.allSatisfy { s in
        s.id.range(of: #"^S[0-9]{3}\z"#, options: .regularExpression) != nil
          && s.detail?.valid != false && ["voice","sound","visual"].contains(s.kind)
          && ["study","territory","expired","review"].contains(s.reason)
          && s.shots.count <= 100 && s.shots.allSatisfy { $0 > 0 && $0 <= 100000 }
      }
  }
  struct Terms: Codable {
    let scope, territory, evidence, conditions, expires: String
    static func dayFormatter() -> DateFormatter {
      let fmt = DateFormatter()
      fmt.locale = Locale(identifier: "en_US_POSIX")
      fmt.calendar = Calendar(identifier: .gregorian)
      fmt.dateFormat = "yyyy-MM-dd"
      return fmt
    }
    func valid(in place: String?, renewal: Bool = false) -> Bool {
      guard scope == "screening", place == territory, Detail.clean(evidence), Detail.clean(conditions) else { return false }
      if renewal && evidence.hasPrefix("Producer override ") { return false }
      if expires == "perpetual" { return !renewal }
      guard expires.range(of: #"^\d{4}-\d{2}-\d{2}\z"#, options: .regularExpression) != nil else { return false }
      let fmt = Self.dayFormatter()
      return fmt.date(from: expires) != nil && expires >= fmt.string(from: Date())
    }
  }
  // The producer sets a limit on this private use. It is not a provider expiry.
  func privateOverride(_ ids: Set<String>, through day: Date? = nil, now: Date = Date()) throws -> [Decision] {
    guard valid, state == "blocked", let place = sharedTerritory(ids) else {
      throw ReviewError("Sync and check the selected files and territory.")
    }
    let format = Terms.dayFormatter()
    let end = day.map { format.string(from: $0) } ?? "perpetual"
    let duration = day == nil ? "with no added expiry" : "through " + end
    let stamp = ISO8601DateFormatter().string(from: now)
    let decisions = try sources.filter { ids.contains($0.id) }.map { source -> Decision in
      guard source.reason == "study", let card = source.detail, card.lane == "decision", !card.needsRenewal, card.outcome == nil else {
        throw ReviewError("Check this source individually before changing its terms.")
      }
      let terms = Terms(scope: "screening", territory: place,
        evidence: "Producer override \(stamp) · \(source.id). I confirm permission for this edit and private use \(duration).",
        conditions: "Private production and screening only. Keep source conditions and credit · \(card.credit). No public release or spending.",
        expires: end)
      let data = try JSONEncoder().encode(terms)
      return Decision(target: source.id, operation: "screen", note: String(decoding: data, as: UTF8.self))
    }
    guard allowsBatch(decisions) else { throw ReviewError("Check the use date and refresh the source report.") }
    return decisions
  }
  func allows(_ operation: String, target: String, note: String) -> Bool {
    if operation == "refresh" { return target == "all" }
    guard state == "blocked", accepts(target) else { return false }
    if ["evidence","replace"].contains(operation) { return true }
    guard let detail = sources.first(where: { $0.id == target })?.detail else { return false }
    switch operation {
    case "screen":
      guard detail.fileCheck == "matched", detail.territory != nil else { return false }
      return (try? JSONDecoder().decode(Terms.self, from: Data(note.utf8)))?.valid(in: detail.territory, renewal: detail.needsRenewal) == true
    case "generate", "remove", "verify": return true
    case "own": return note.hasPrefix("I control the rights needed for this use, including commercial video.")
    case "permit": return note.hasPrefix("I have permission for this use, including commercial video.")
    case "credit": return Detail.clean(note, limit: 72)
    case "authorize":
      guard let credits = detail.credits else { return false }
      return note == "Authorize up to \(credits) credits for this replacement."
    default: return false
    }
  }
  func accepts(_ target: String) -> Bool {
    target == "all" || sources.contains { $0.kind == target || $0.id == target }
  }
  struct Decision: Codable {
    let target, operation, note: String
  }
  func targets(_ target: String) -> Set<String> {
    Set(sources.filter { target == "all" || $0.id == target || $0.kind == target }.map(\.id))
  }
  func overlaps(_ lhs: String, _ rhs: String) -> Bool {
    if lhs == "all" || rhs == "all" { return true }
    let left = targets(lhs), right = targets(rhs)
    return left.isEmpty || right.isEmpty || !left.isDisjoint(with: right)
  }
  func allowsBatch(_ decisions: [Decision]) -> Bool {
    guard !decisions.isEmpty, decisions.count <= max(1, sources.count) else { return false }
    var covered = Set<String>()
    for decision in decisions {
      let text = decision.note.trimmingCharacters(in: .whitespacesAndNewlines)
      let scope = targets(decision.target)
      guard accepts(decision.target), (1...1000).contains(text.unicodeScalars.count),
        allows(decision.operation, target: decision.target, note: text),
        covered.isDisjoint(with: scope), decision.operation != "refresh" || decisions.count == 1
      else { return false }
      covered.formUnion(scope)
    }
    return true
  }
}

struct RecordingEstimate: Codable {
  let token, state: String
  let credits, reserved, limit: Int
  let numbers, preserved: [Int]
  struct Recovery: Codable {
    let token, kind: String
    let missing: [Int]
    let cost: Int
    var title: String {
      switch kind {
      case "rate": return "Rate limited by ElevenLabs"
      case "checks": return "Recordings saved · checks paused"
      default: return "Provider history needs review"
      }
    }
  }
  var recovery: Recovery? = nil
  var ceiling: Int? = nil
  var rights: RightsChecklist? = nil
  var mayApprove: Bool { ceiling == nil && (state == "ready" || state == "setup") }
  var minimum: Int { reserved + credits }
  func valid(_ job: DeskAssignment) -> Bool {
    if let ceiling {
      guard state == "held", (0...100_000_000).contains(ceiling), recovery == nil else { return false }
    }
    if let r = recovery {
      guard state == "held", DeskStore.blob(r.token + ".wav"), ["rate","checks","history"].contains(r.kind),
        (0...credits).contains(r.cost), Set(r.missing).isSubset(of: Set(numbers)),
        Set(r.missing).count == r.missing.count,
        (r.kind == "checks") == r.missing.isEmpty,
        r.kind != "rate" || r.cost > 0 else { return false }
    }
    guard rights == nil || (state == "requested" && rights?.valid == true),
      let audio = job.mobile, !audio.listen, DeskStore.blob(token + ".wav"),
      ["ready","setup","rights","requested","queued","running","held","complete"].contains(state),
      (1...10_000_000).contains(credits), (0...100_000_000).contains(reserved),
      (0...100_000_000).contains(limit), !numbers.isEmpty,
      Set(numbers + preserved).count == numbers.count + preserved.count else { return false }
    return Set(numbers + preserved) == Set(audio.lines.filter { $0.take == nil }.map(\.number))
  }
}

struct DeskAssignment: Codable {
  struct Cue: Codable, Identifiable {
    enum State: String, Codable { case fits, timing, source, unchecked }
    let number: Int
    let state: State
    var overMS: Int? = nil
    var id: Int { number }
    var label: String {
      switch state {
      case .fits: "Fits the slot · Verify performance"
      case .timing: "\(overMS ?? 0) ms over"
      case .source: "Find a recording"
      case .unchecked: "Archive check pending"
      }
    }
  }
  enum State: String, Codable { case available, ready }
  let token: String
  let state: State
  let cues: [Cue]
  var code: String? = nil
  var mobile: AudioDeskOffer? = nil
  var generation: RecordingEstimate? = nil
  enum RemoteStatus: String, Codable {
    case clearance, transfer, repair
    var message: String {
      switch self {
      case .clearance: "Production needs to clear this exact copy. Your request is on file."
      case .transfer: "Production is sending this copy. Sync again shortly."
      case .repair: "Production needs to repair this copy or its transfer. Your request is on file."
      }
    }
  }
  var deliveryKey: String? = nil
  var remoteStatus: RemoteStatus? = nil
  var remoteRequested: Bool? = nil
  var scriptHold: Bool? = nil
  var episodeReview: String? = nil
  var remoteHint: String? {
    guard mobile == nil else { return nil }
    if remoteRequested == true, remoteStatus == .clearance, !cues.isEmpty {
      if cues.allSatisfy({ $0.state == .unchecked }) {
        return "Your request arrived. Production needs to check the archive for these lines. No recordings are ready here yet."
      }
      if cues.allSatisfy({ $0.state == .source }) {
        return "Your request arrived. Production needs recordings for these lines. This request placed no order."
      }
      if cues.allSatisfy({ $0.state == .source || $0.state == .unchecked }) {
        return "Production needs to check the archive and find missing recordings. No recordings are ready here yet."
      }
      if cues.contains(where: { $0.state == .unchecked || $0.state == .source }) {
        let archive = cues.contains { $0.state == .unchecked }
        let source = cues.contains { $0.state == .source }
        let task = archive && source ? "check the archive and find missing recordings" :
          (archive ? "check the archive" : "find missing recordings")
        return "Production needs to " + task + " and clear the available takes for playback."
      }
      return "Your request arrived. Production needs to verify the available takes and clear a private copy."
    }
    if let remoteStatus { return remoteStatus.message }
    return remoteRequested == true ? "Waiting for production to clear a private copy." :
      "Open to request a private copy on this device."
  }
  func valid(for kind: DeskStep.Kind) -> Bool {
    if let key = deliveryKey {
      guard remoteStatus == .clearance, kind == .listen, DeskStore.blob(key + ".wav") else { return false }
    }
    guard episodeReview == nil || (episodeReview == "episode-v1" && kind == .listen &&
      mobile?.listen == true && mobile?.outcome == nil),
      remoteStatus == nil || remoteRequested == true,
      scriptHold == nil || (scriptHold == true && generation == nil),
      remoteRequested == nil || (remoteRequested == true && state == .ready && mobile == nil && generation == nil),
      generation?.valid(self) != false, mobile?.valid(self) != false, token.utf8.count == 64, token.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }),
      code == (state == .ready ? String(token.prefix(12)).uppercased() : nil),
      kind == .listen || kind == .recordings,
      (kind == .listen) == cues.isEmpty, cues.count <= 5000 else { return false }
    var last = 0
    for cue in cues {
      guard cue.number > last, cue.number <= 100000,
        cue.state == .timing ? (1...86400000).contains(cue.overMS ?? 0) : cue.overMS == nil
      else { return false }
      last = cue.number
    }
    return true
  }
}

struct DeskStep: Codable {
  enum Kind: String, Codable {
    case research, recordings, listen, inspect
    var title: String {
      switch self {
      case .research: "Prepare research review"
      case .recordings: "Prepare recording checklist"
      case .listen: "Check listening package"
      case .inspect: "Run production diagnostics"
      }
    }
    var handoff: String {
      switch self {
      case .research: "A researcher must check the original sources and record the findings."
      case .recordings: "Production must select current takes before the audio check."
      case .listen: "Production is preparing a separate listening assignment."
      case .inspect: "The operator must inspect the production report and resolve the first unmet prerequisite."
      }
    }
  }
  let kind: Kind
  let key: String?
  let claims: [String: [String]]?
  let checked: Int?
  let ok: Bool?

  var assignment: DeskAssignment? = nil

  // The legacy wire state "stalled" also carries normal handoffs. A published
  // assignment describes what can happen next. It never grants permission.
  func handoff(paired: Bool, submitted: Bool = false, generationAllowed: Bool? = nil) -> DeskActivity.Display {
    if assignment?.scriptHold == true { return .production }
    if submitted { return .sent }
    if assignment == nil && ok == false { return .stalled }
    guard let job = assignment else {
      switch kind {
      case .inspect: return .stalled
      case .research: return .research
      case .recordings: return .production
      case .listen: return .listener
      }
    }
    let action: DeskActivity.Display = paired ? .review : .access
    if kind == .listen, job.deliveryKey != nil { return action }
    guard let offer = job.mobile else { return job.remoteRequested == true ? .production : action }
    if let outcome = offer.outcome {
      if outcome == "blocked" { return .stalled }
      if outcome == "held" { return offer.listen ? action : .stalled }
      return .production
    }
    if offer.listen { return paired ? .listener : .access }
    guard let plan = job.generation else { return action }
    // An existing take remains independently reviewable during generation.
    if !offer.required.isEmpty && paired { return .review }
    let order: DeskActivity.Display = (generationAllowed ?? paired) ? .review : .access
    switch plan.state {
    case "ready", "setup", "rights": return order
    case "held": return plan.recovery == nil ? .stalled : order
    case "queued": return .queued
    case "running": return .running
    case "requested":
      guard let report = plan.rights else { return .production }
      if !report.openChoices.isEmpty { return order }
      return report.state == "enrollment" ? .production : .stalled
    default: return .production
    }
  }

  // Rechecking cannot stand in for a person. A new blocker receives a fresh step.
  var needsHuman: Bool { kind != .inspect }
  var canRequestCheck: Bool { assignment == nil && key != nil && !(needsHuman && ok == true) }
  var heading: String {
    if assignment?.scriptHold == true { return "Script revision requested" }
    if let assignment {
      if let offer = assignment.mobile {
        if offer.outcome == "blocked" { return "Production needs to check the return" }
        if offer.listen && offer.outcome == "held" { return "Confirm who listened" }
        if offer.outcome != nil { return "Review received by production" }
        if let plan = assignment.generation {
          switch plan.state {
          case "ready", "setup": return "Approve new recordings"
          case "rights": return "Production rights needed"
          case "requested":
            if let report = plan.rights {
              if report.state == "blocked" {
                return report.progress
              }
              return report.state == "unavailable" ? "Refresh rights report" : "Recording setup needed"
            }
            return "Rights review requested"
          case "queued": return "Generation authorized"
          case "running": return "Recording in progress"
          case "held": return plan.recovery?.title ?? (plan.ceiling == nil ? "Production must check the recording job" : "Episode credit cap reached")
          case "complete": return "Recordings prepared"
          default: break
          }
        }
        if offer.listen { return "Episode audio" }
        return offer.required.isEmpty ? "Request recordings" : "Audition and choose takes"
      }
      if assignment.remoteRequested == true {
        switch assignment.remoteStatus {
        case .repair: return "Audio delivery needs attention"
        case .transfer: return "Sending review audio"
        default: return assignment.deliveryKey == nil ? "With production" : "Approve private copy"
        }
      }
      return kind == .listen ? "Independent first listen" : "Review recording candidates"
    }
    if ok == false { return "Mac check failed" }
    switch kind {
    case .research: return "Researcher sign-off required"
    case .recordings: return "Production must select recordings"
    case .listen: return "Independent listening required"
    case .inspect: return ok == true ? "Diagnostics complete" : "Production follow-up"
    }
  }
}

struct DeskAdministration: Codable {
  var episodeBudgets: EpisodeBudgets? = nil
  struct Scope: Codable, Identifiable { let id, title: String }
  struct Member: Codable, Identifiable {
    let id, user, label: String
    let enabled, owner: Bool
    let rules: [String:[String:Bool]]
    let research: [String]
  }
  struct Change: Codable, Identifiable {
    let id, by, target, scope, role, value: String
    let at: TimeInterval
  }
  let token: String
  let admins: [String]
  let scopes: [Scope]
  let members: [Member]
  let limits: [String:Int]
  let history: [Change]
  func denies(_ member: Member, role: String, show: String, episode: String) -> Bool {
    if !member.enabled { return true }
    let matches = scopes.filter { $0.title == show && !$0.id.contains("/") }
    guard matches.count == 1, let series = matches.first?.id else { return !matches.isEmpty }
    if role == "research" && !member.research.contains(series) { return true }
    return (member.rules[series + "/" + episode]?[role] ?? member.rules[series]?[role]) == false
  }
}

struct ApplicationResult: Codable {
  enum State: String, Codable { case applied, held, rejected, superseded, pending }
  let state: State
  let sha256: String
  init(state: State, sha256: String) {
    self.state = state
    self.sha256 = sha256
  }
  init(from decoder: Decoder) throws {
    let fields = try decoder.singleValueContainer().decode([String: String].self)
    guard fields.count == 2, let raw = fields["state"], let status = State(rawValue: raw),
          let hash = fields["sha256"], hash.utf8.count == 64,
          hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw ReviewError("Invalid application receipt.") }
    self.init(state: status, sha256: hash)
  }
}

struct PictureDispatch: Codable {
  enum State: String, Codable { case ready, queued, failed, complete }
  let key: String
  let state: State
  let shots: Int
  var actionable: Bool { state == .ready || state == .failed }
  var heading: String {
    switch state {
    case .ready: "Ready for dispatch"
    case .queued: "Dispatched to the Mac"
    case .failed: "Storyboard assembly failed"
    case .complete: "Storyboard cut ready"
    }
  }
}

extension PictureDispatch {
  fileprivate struct Field: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
  }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Field.self)
    guard Set(fields.allKeys.map(\.stringValue)) == ["key", "shots", "state"] else {
      throw ReviewError("Invalid storyboard dispatch fields.")
    }
    let data = try decoder.container(keyedBy: CodingKeys.self)
    key = try data.decode(String.self, forKey: .key)
    state = try data.decode(State.self, forKey: .state)
    shots = try data.decode(Int.self, forKey: .shots)
  }
}

struct StoryboardReview: Equatable {
  enum Choice: String, Codable { case pass, rework, uncertain, conflict }
  let choice: Choice
  let received: Bool
  let detail: String
  var title: String {
    switch choice {
    case .pass: received ? "Storyboard passed" : "Storyboard pass saved"
    case .rework: received ? "Storyboard changes requested" : "Change request saved"
    case .uncertain: received ? "Storyboard on hold" : "Hold saved"
    case .conflict: "Conflicting storyboard decisions"
    }
  }
  var icon: String {
    if !received { return "clock" }
    return choice == .pass ? "checkmark.circle.fill" : "exclamationmark.circle"
  }
}

struct ProductionWork: Codable, Equatable {
  enum Kind: String, Codable {
    case preview, scenes, mix, archive, casting, verification, changes, conflict, script, inspect
    var title: String {
      switch self {
      case .preview: "Private storyboard copy"
      case .scenes: "Animation and scene checks"
      case .mix: "The mix needs rebuilding"
      case .archive: "Recording archive search"
      case .casting: "Casting needed before recording"
      case .verification: "Decision awaiting verification"
      case .changes: "Requested changes awaiting review"
      case .conflict: "Conflicting decisions need reconciliation"
      case .script: "Script revision pending"
      case .inspect: "Production check"
      }
    }
  }
  enum State: String, Codable { case open, queued, prepared, failed, claimed, overdue }
  let kind: Kind
  let state: State
  let due: Int
  var key: String?
  var preview: String?
  var boardReview: StoryboardReview.Choice?
  var sceneCount: Int?
  struct Motion: Codable, Equatable {
    let shots, briefs, references, prompts, clips: Int
    func valid(_ scenes: Int?, _ total: Int?) -> Bool {
      guard let scenes, (1...5000).contains(scenes), (1...100000).contains(shots), shots == total, scenes <= shots,
        (0...scenes).contains(briefs) else { return false }
      return [references,prompts,clips].allSatisfy { (0...shots).contains($0) }
    }
    func request(_ count: Int) -> String {
      if briefs < count { return "Request scene briefs" }
      if references < shots || prompts < shots { return "Request shot preparation" }
      return clips == shots ? "Request scene review" : "Request animation estimate"
    }
  }
  var motion: Motion?
  enum ShotStage: String, Codable { case review, references, changes, verify }
  var shotStage: ShotStage?
  var shotCard: String?
  enum DispatchStage: String, Codable {
    case references, editorial, briefs, revision, feedback, verify, access
    var title: String {
      switch self {
      case .references: "Review reference plan"
      case .editorial: "Review script repair plan"
      case .briefs: "Reference briefs ready · Art director to select artwork"
      case .revision: "Repair draft ready · Editor to revise the script"
      case .feedback: "Plan changes requested · Editor to review feedback"
      case .verify: "Production lead to verify the work plan"
      case .access: "Owner to check producer permissions"
      }
    }
  }
  var dispatchStage: DispatchStage?
  var dispatchCard: String?
  var reviewCard: String? { dispatchCard ?? shotCard }
  var validDispatch: Bool {
    guard let stage = dispatchStage else { return dispatchCard == nil }
    guard shotCard == nil, (kind == .inspect || shotStage == .references),
          (stage == .references || stage == .editorial) == (dispatchCard != nil) else { return false }
    if stage == .references || stage == .briefs { guard shotStage == .references else { return false } }
    if stage == .editorial || stage == .revision { guard kind == .inspect else { return false } }
    return dispatchCard == nil || (state == .prepared && key == nil && raised == nil && acceptedAt == nil)
  }
  var validShotStage: Bool {
    guard let shotStage else { return shotCard == nil }
    guard kind == .scenes, boardReview == .pass, let motion, motion.briefs == sceneCount,
          [.prepared, .claimed, .overdue].contains(state) else { return false }
    if shotStage == .review {
      return shotCard != nil && key == nil && state == .prepared && acceptedAt == nil && raised == nil
    }
    return shotCard == nil
  }
  enum TimingCheck: String, Codable { case picture, dialogue, verify, inspect }
  var overrunCue: String?
  var timingCheck: TimingCheck?
  var affectedLines: Int?
  var found: Int?
  var unmatched: Int?
  var raised: Int?
  var openedAt: Int?
  var acceptedAt: Int?
  var requestedAt: Int?
  var validHistory: Bool {
    if state == .claimed && raised != nil { return false }
    guard [openedAt, requestedAt, acceptedAt, raised].compactMap({ $0 }).allSatisfy({ (1..<100_000_000_000).contains($0) }) else { return false }
    if let requestedAt {
      guard let openedAt, requestedAt >= openedAt,
            acceptedAt.map({ $0 >= requestedAt }) ?? true,
            raised.map({ $0 >= requestedAt }) ?? true else { return false }
    }
    if let acceptedAt {
      guard let openedAt, acceptedAt >= openedAt, state == .claimed || state == .overdue,
            raised == nil else { return false }
    }
    if let openedAt, let raised, raised < openedAt { return false }
    return true
  }
  var isArchive: Bool { kind == .archive || kind == .casting }
  var validInventory: Bool {
    guard let found else { return unmatched == nil }
    guard isArchive, [.prepared, .claimed, .overdue].contains(state), (0...5000).contains(found) else { return false }
    guard let unmatched else { return true } // Older receiver
    return (0...5000).contains(unmatched) && (1...5000).contains(found + unmatched)
  }
  // A production deadline is independent of a reviewer's available decision.
  var reviewerAction: Bool {
    guard dispatchStage == nil, shotStage == nil, key != nil, acceptedAt == nil, raised == nil, state != .claimed, state != .failed, state != .queued,
          overrunCue == nil else { return false }
    if isArchive { return requestedAt == nil && (state == .open || found != nil) }
    if kind == .scenes { return state != .open && boardReview != nil }
    return (kind == .preview || kind == .mix) && state == .open
  }
  var productionTask: String {
    if let dispatchStage { return dispatchStage.title }
    switch shotStage {
    case .review: return "Review shot instructions"
    case .references: return "Shot instructions passed · Production to prepare references"
    case .changes: return "Shot feedback received · Production to revise instructions"
    case .verify: return "Production must verify the shot review"
    case nil: break
    }
    if let motion, let count = sceneCount, boardReview == .pass {
      if motion.briefs < count { return "Scene briefs outstanding" }
      if motion.references < motion.shots || motion.prompts < motion.shots {
        return "References and shot instructions pending"
      }
      return motion.clips == motion.shots ? "Animated scenes awaiting review" : "Animation estimate pending"
    }
    if kind == .scenes, let boardReview, boardReview != .pass { return "Storyboard feedback awaiting review" }
    if overrunCue != nil { return "Dialogue timing needs attention" }
    if isArchive { return archiveTitle }
    return kind.title
  }
  var archiveTitle: String {
    if state == .failed { return "Recording search stopped" }
    if state == .queued { return "Checking earlier recordings" }
    if found != nil { return "Recording search complete" }
    if state == .claimed || raised != nil { return "Recording check with production" }
    return kind.title
  }
  var archiveDetail: String {
    if state == .failed { return "Production needs to check the recording search before retrying." }
    if state == .queued { return "The search is queued. Sync for the result." }
    guard let found else {
      return "Production checks for matching takes before a new recording request."
    }
    let count = found == 0 ? "No matching takes found." :
      found == 1 ? "Matching take found for one line." : "Matching takes found for \(found) lines."
    if kind == .casting {
      let gaps = unmatched.map { $0 == 1 ? " One line needs a recording." : " Lines without a match · \($0)." } ?? ""
      return count + gaps + " Production needs to confirm casting."
    }
    if unmatched == 0 { return count + " Production needs to verify the takes for playback." }
    if let unmatched {
      let missing = unmatched == 1 ? "One line needs a recording." : "\(unmatched) lines need recordings."
      return count + " " + missing + (found > 0 ? " Production must also verify the matches." : "")
    }
    return count + (found == 0 ? " New recordings are needed." : " Production needs to verify the matches.")
  }
  var button: String {
    if shotStage != nil || acceptedAt != nil || (isArchive && requestedAt != nil) { return "Follow up with production" }
    if raised == nil && state != .claimed {
      if kind == .scenes, let boardReview {
        if boardReview != .pass { return "Request feedback review" }
        if let motion, let sceneCount { return motion.request(sceneCount) }
      }
      if overrunCue != nil { return "Request timing review" }
    }
    if isArchive && found != nil && raised == nil && state != .claimed {
      if kind == .casting { return "Request casting review" }
      if found == 0 { return "Request recording estimate" }
      if (unmatched ?? 0) > 0 { return "Request takes and estimate" }
      return "Request take review"
    }
    if state == .open {
      if kind == .preview { return "Approve private storyboard" }
      if kind == .mix { return "Rebuild and check mix" }
      if kind == .archive || kind == .casting { return "Check recording archive" }
    }
    return "Escalate to production"
  }
}

struct DeskRecovery: Codable {
  enum State: String, Codable { case ready, checked, attention, interrupted, expired }
  let token: String
  let state: State
  let checked, shows, failed: Int
  var valid: Bool {
    DeskStore.blob(token + ".wav") && (0...10000).contains(shows) && (0...shows).contains(failed) &&
      (0...253402300799).contains(checked) && (state == .ready ? checked == 0 : checked > 0) &&
      (state == .attention ? failed > 0 : failed == 0) && (state != .checked || shows > 0)
  }
}

struct ArtworkReview: Codable, Equatable, Identifiable {
  struct Panel: Codable, Equatable, Identifiable {
    enum Suggestion: String, Codable { case keep, check, replace }
    enum Choice: String, Codable { case keep, replace, conflict }
    let shot, scene, gallery, file: String
    let suggestion: Suggestion
    var flagged: Bool? = nil
    var choice: Choice? = nil
    struct Version: Codable, Equatable {
      let gallery, file, shot, scene: String
      let number, total: Int
      var pick: String { gallery + ":" + file }
    }
    var previous: [Version]? = nil
    func allows(_ pick: String) -> Bool {
      choice == nil && (pick == "keep" || pick == "replace" || previous?.contains { $0.pick == pick } == true)
    }
    func name(_ index: Int) -> String {
      index == 0 ? "Original" : "Redraw \(index)"
    }
    func summary(_ pick: String) -> String {
      if pick == "replace" { return "Request redraw" }
      if let index = previous?.firstIndex(where: { $0.pick == pick }) { return "Use " + name(index) }
      return previous == nil ? "Use image" : "Use latest"
    }
    var id: String { shot }
  }
  let key: String
  let owners: [String]
  let rows: [Panel]
  var id: String { key }
  var remaining: Int { rows.filter { $0.choice == nil }.count }
  var conflicted: Bool { rows.contains { $0.choice == .conflict } }
  var title: String {
    if conflicted { return "Conflicting artwork choices · Production to reconcile" }
    if remaining > 0 { return "Review artwork · \(remaining) left" }
    let count = rows.filter { $0.choice == .replace }.count
    return count > 0 ? "Production to replace \(count) images" : "Production to check rights and continuity"
  }
  func valid(_ doc: DeskManifest, parent: String) -> Bool {
    guard let work = doc.productionWork?[parent], work.dispatchStage == .briefs,
      work.boardReview == .pass, let preview = work.preview,
      let item = doc.items.first(where: { $0.id == parent }), work.motion?.shots == rows.count,
      (1...500).contains(rows.count), Set(rows.map(\.shot)).count == rows.count,
      DeskStore.blob(key + ".jpg"), !owners.isEmpty, Set(owners).count == owners.count,
      owners.allSatisfy({ device in
        doc.processingDevices?.contains(device) == true && doc.administration?.admins.contains(device) == true &&
          doc.administration?.members.contains { $0.id == device && $0.enabled && $0.owner } == true
      })
      else { return false }
    let groups = Dictionary(grouping: rows, by: \.gallery)
    return groups.count == work.sceneCount && Set(rows.map(\.scene)).count == groups.count && groups.allSatisfy { id, group in
      guard let card = doc.items.first(where: { $0.id == id }), card.refs == [parent, preview],
        doc.requests[id]?.state == .library, card.show == item.show, card.season == item.season,
        card.episode == item.episode, card.revision == item.revision, card.kind == "direction",
        card.media.map(\.file) == group.map(\.file), Set(group.map(\.scene)).count == 1 else { return false }
      return group.enumerated().allSatisfy { index, panel in
        if let versions = panel.previous {
          var seen = Set([id])
          guard panel.choice == nil, (1...64).contains(versions.count) else { return false }
          for (n, version) in versions.enumerated() {
            guard version.shot == panel.shot, version.scene == panel.scene, version.number == n,
              version.total == versions.count, seen.insert(version.gallery).inserted, DeskStore.blob(version.file), version.file.hasSuffix(".jpg"),
              let prior = doc.items.first(where: { $0.id == version.gallery }),
              doc.requests[prior.id]?.state == .library, prior.kind == card.kind, prior.refs == card.refs,
              prior.show == card.show, prior.season == card.season, prior.episode == card.episode,
              prior.revision == card.revision, prior.media.count == group.count,
              prior.media[index].label == card.media[index].label, prior.media[index].file == version.file
              else { return false }
          }
        }
        return DeskStore.blob(panel.file) && panel.file.hasSuffix(".jpg") &&
        panel.shot.range(of: #"^[A-Za-z0-9_.-]{1,96}\z"#, options: .regularExpression) != nil &&
        panel.scene.range(of: #"^[A-Za-z0-9_.-]{1,32}\z"#, options: .regularExpression) != nil
      }
    }
  }
  func draft(_ picks: [String:String]) -> [String:[String]] {
    var saved = [String:[String]]()
    for panel in rows where panel.choice == nil {
      if let pick = picks[panel.shot], panel.allows(pick) { saved[panel.shot] = [panel.file, pick] }
    }
    return saved
  }
  func restore(_ saved: [String:[String]]) -> [String:String] {
    var result = [String:String]()
    for panel in rows where panel.choice == nil {
      if let pair = saved[panel.shot], pair.count == 2, pair[0] == panel.file,
         panel.allows(pair[1]) { result[panel.shot] = pair[1] }
    }
    return result
  }
  static func verifiedImage(_ file: String, at dir: URL) -> Data? {
    guard DeskStore.blob(file), file.hasSuffix(".jpg"),
      let data = try? DeskStore.bytes(dir.appendingPathComponent(file)),
      DeskStore.hash(data) + ".jpg" == file, UIImage(data: data) != nil else { return nil }
    return data
  }
  func available(_ picks: [String:String], at dir: URL) -> [String:String] {
    var verified = [String:String]()
    for row in rows {
      guard let value = picks[row.shot], row.allows(value),
        Self.verifiedImage(row.file, at: dir) != nil else { continue }
      if let earlier = row.previous?.first(where: { $0.pick == value }),
         Self.verifiedImage(earlier.file, at: dir) == nil { continue }
      verified[row.shot] = value
    }
    return verified
  }
  func pending(_ entries: [[String]], refused: Bool) -> Bool {
    !refused && entries.contains { p in
      p.count == 3 && rows.contains { $0.shot == p[0] && $0.file == p[1] && $0.allows(p[2]) }
    }
  }
  func payload(_ picks: [String:String]) throws -> String {
    let selected = rows.filter { picks[$0.shot] != nil }
    guard !conflicted, !selected.isEmpty, selected.count == picks.count,
      selected.allSatisfy({ $0.allows(picks[$0.shot] ?? "") })
    else { throw ReviewError("Sync and check the remaining artwork choices.") }
    return String(decoding: try JSONEncoder().encode(selected.map { [$0.shot, $0.file, picks[$0.shot]!] }), as: UTF8.self)
  }
}

// A snapshot for the reviewer. It carries no decision, command or capability.
struct ExecutionSummary: Codable {
  enum Phase: String, Codable {
    case review, queued, running, retry, verify, reconcile, operatorWork = "operator"
    var title: String {
      switch self {
      case .review: "Review needed"
      case .queued: DeskActivity.Display.queued.stepTitle
      case .running: DeskActivity.Display.running.stepTitle
      case .retry: "Automatic retry scheduled"
      case .verify: DeskActivity.Display.checking.stepTitle
      case .reconcile: "Production must confirm the result"
      case .operatorWork: DeskActivity.Display.production.stepTitle
      }
    }
  }
  // Retry and reconciliation share a lane with other work. Retain the
  // more specific state when displaying the operator’s report.
  var productionReport: String {
    switch phase {
    case .retry, .reconcile: phase.title + ". " + next
    default: next
    }
  }
  // Older readers accept only the existing phases. These two operator
  // prefixes distinguish a failed handoff from an ordinary dependency.
  var needsRepair: Bool {
    phase == .operatorWork && (next.hasPrefix("Unassigned - ") || next.hasPrefix("Production blocked - "))
  }
  var reportsWorker: Bool { needsRepair || phase == .queued || phase == .running }
  func display(at date: Date) -> DeskActivity.Display {
    switch phase {
    case .running: return .running
    case .retry, .queued: return .queued
    case .verify, .reconcile: return .checking
    case .operatorWork: return needsRepair ? .repair : .production
    case .review: return .review
    }
  }
  var revision: Int
  let phase: Phase
  let next: String
  let since, due: Int
}
extension ExecutionSummary {
  init(from decoder: Decoder) throws {
    let keys = try decoder.container(keyedBy: PictureDispatch.Field.self)
    guard Set(keys.allKeys.map(\.stringValue)) == ["revision","phase","next","since","due"] else {
      throw ReviewError("Unknown progress fields.")
    }
    let data = try decoder.container(keyedBy: CodingKeys.self)
    revision = try data.decode(Int.self, forKey: .revision)
    phase = try data.decode(Phase.self, forKey: .phase)
    next = try data.decode(String.self, forKey: .next)
    since = try data.decode(Int.self, forKey: .since)
    due = try data.decode(Int.self, forKey: .due)
    guard (1..<100_000_000_000).contains(revision), since > 0, since < due, due < 100_000_000_000, (1...150).contains(next.utf8.count),
          next.utf8.allSatisfy({ (32...126).contains($0) }), !next.allSatisfy(\.isWhitespace)
    else { throw ReviewError("Invalid progress.") }
  }
}

struct DeskManifest: Codable {
  // Older publishers identify a fresh complete snapshot by its report sequence.
  // A publisher without that field can explicitly retire IDs instead.
  var retiredItemsV1: [String]? = nil
  var withdrawnMediaV1: [String]? = nil
  var visibleItems: [DeskItem] {
    guard let hidden = withdrawnMediaV1 else { return items }
    let ids = Set(hidden)
    return items.filter { !ids.contains($0.id) }
  }
  var episodeChangesV1: EpisodePhaseReport? = nil
  var episodePhasesV1: EpisodePhaseReport? = nil
  var executionV1: [String: ExecutionSummary]? = nil
  // A route locates the review. Only the assignment and device permissions enable a decision.
  var reviewTargetsV1: [String: String]? = nil
  var groupedReviewTargetsV1: [String: String]? = nil
  func reviewTarget(_ parent: DeskItem, validating: Bool = false) -> DeskItem? {
    let direct = reviewTargetsV1?[parent.id]
    let requests = self.requests
    guard let id = direct ?? groupedReviewTargetsV1?[parent.id], id != parent.id, parent.kind == "direction",
      parent.decisionMode == nil,
      let state = requests[id]?.state, state == .action || state == .history,
      let card = items.first(where: { $0.id == id }), card.kind == "direction",
      parent.show == card.show, parent.season == card.season, !parent.episode.isEmpty,
      !items.contains(where: { $0.subject == card.subject && $0.revision > card.revision })
    else { return nil }
    if requests[parent.id]?.state != .waiting {
      // A primary episode may advance while the shared checkpoint is still
      // offered to another episode. Never show its archived link as work.
      guard validating, requests[parent.id]?.state == .history, state == .action,
        direct != nil, groupedReviewTargetsV1?.values.contains(id) == true,
        parent.episode == card.episode, parent.revision == card.revision,
        let kind = DeskCheckpoint(card)?.kind, kind == .exception || kind == .cast else { return nil }
      return card
    }
    if direct == nil {
      // Companion editions have their own revision numbers. Follow the
      // explicit link to the current checkpoint independently of its siblings.
      guard !card.episode.isEmpty, card.episode != parent.episode,
        !items.contains(where: { $0.subject == parent.subject && $0.revision > parent.revision }),
        let kind = DeskCheckpoint(card)?.kind, kind == .exception || kind == .cast else { return nil }
      return card
    }
    if let form = DeskCheckpoint(card) {
      if card.episode == parent.episode { return card.revision == parent.revision ? card : nil }
      return form.kind == .cast && !card.episode.isEmpty ? card : nil
    }
    guard !card.isCheckpoint, card.decisionMode == .stage, !card.isEvidence,
          card.episode == parent.episode, card.revision == parent.revision else { return nil }
    return card
  }
  var artworkReviews: [String: ArtworkReview]? = nil
  var productionWork: [String: ProductionWork]? = nil
  func preview(for row: DeskItem) -> DeskItem? {
    guard let id = productionWork?[row.id]?.preview, pictureDispatch?[row.id]?.state == .complete,
      let cut = items.first(where: { $0.id == id }), cut.kind == "cut", cut.refs == [row.id],
      cut.revision == row.revision, cut.episode == row.episode, cut.season == row.season,
      cut.show == row.show, cut.media.count == 1, cut.media[0].file.hasSuffix(".mp4"),
      requests[id]?.state == .library else { return nil }
    return cut
  }
  var pictureDispatch: [String: PictureDispatch]? = nil
  var applications: [String: ApplicationResult]? = nil
  var administration: DeskAdministration? = nil
  var productionRecovery: DeskRecovery? = nil
  // The receiver assigns production decisions to exact paired devices. Other stages keep their own roles.
  var producerStages: [String: [String]]? = nil
  let work: [DeskRequest]?
  let acknowledgments: [String: String]?
  var processingDevices: [String]? = nil
  var activity: [String: DeskActivity]? = nil
  var steps: [String: DeskStep]? = nil
  var reported: Int? = nil
  var workerSeen: Int? = nil
  var followUps: [String: String]? = nil
  var pairingAdmins: [String]? = nil
  var pairingResults: [String: String]? = nil
  // The manifest validator binds progress to a waiting direction and revision.
  func productionStep(_ row: DeskItem) -> ExecutionSummary? {
    guard let step = executionV1?[row.id], step.revision == row.revision,
          step.phase != .review else { return nil }
    return step
  }
  func inspectionStep(_ item: DeskItem) -> ExecutionSummary? {
    guard let step = productionStep(item), let work = productionWork?[item.id],
          work.kind == .inspect || (work.kind == .mix && work.key == nil),
          work.reviewCard == nil, work.dispatchStage == nil, work.shotStage == nil,
          work.overrunCue == nil, work.state != .failed, work.state != .queued, work.state != .prepared,
          work.state != .claimed, work.acceptedAt == nil, work.raised == nil,
          artworkReviews?[item.id] == nil, !work.reviewerAction else { return nil }
    return step
  }

  var requests: [String: DeskRequest] {
    Dictionary(uniqueKeysWithValues: (work ?? []).map { ($0.item, $0) })
  }
  func isArchived(_ item: DeskItem) -> Bool {
    guard let work else { return false }
    return (work.first { $0.item == item.id }?.state ?? .history) == .history
  }
  func resumable(_ id: String) -> DeskItem? {
    guard let item = items.first(where: { $0.id == id }), !isArchived(item),
      requests[id]?.state != .waiting else { return nil }
    return item
  }
  func archivedForm(_ item: DeskItem) -> Bool {
    (item.questions?.isEmpty == false || item.decisionMode != nil) && isArchived(item)
  }
  func assigned(_ notes: [DeskEvent], author: String, rejected: (DeskEvent) -> Bool = { _ in false }) -> [DeskItem] {
    let decided = Set(notes.filter { $0.library == id && $0.action == "decision" && $0.author == author && !rejected($0) }.map(\.item))
    let active = requests
    return latest.filter {
      $0.kind != "classification" && !decided.contains($0.id)
        && (work == nil || active[$0.id]?.state == .action)
    }
  }

  let version: Int
  let id, title: String
  let items: [DeskItem]
  var latest: [DeskItem] {
    let versions = Dictionary(grouping: items, by: \.subject).mapValues { $0.map(\.revision).max() }
    return items.filter { versions[$0.subject] == $0.revision }
  }
  func previous(_ item: DeskItem) -> DeskItem? {
    visibleItems.filter { $0.subject == item.subject && $0.revision < item.revision }.max {
      $0.revision < $1.revision
    }
  }
}
struct DeskStore {
  struct Receipt: Codable { let event, sha256: String }
  static let fm = FileManager.default
  static var base: URL {
    URL.applicationSupportDirectory.appendingPathComponent("ProductionDesk", isDirectory: true)
  }
  static func valid(_ s: String) -> Bool {
    s.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,95}\z"#, options: .regularExpression) != nil
  }
  static func blob(_ s: String) -> Bool {
    s.range(
      of: #"^[a-f0-9]{64}\.(jpg|jpeg|png|mov|mp4|m4a|wav|glb|usdz|zip|fesrev)\z"#,
      options: .regularExpression) != nil
  }
  static func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  static func bytes(_ file: URL) throws -> Data {
    let f = try Review.regularFile(file)
    guard let size = try f.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16_000_000
    else { throw ReviewError("This manifest is too large.") }
    return try Data(contentsOf: f)
  }
  static func received(_ id: String, in folder: URL) -> Bool {
    guard let data = try? bytes(folder.appendingPathComponent("receipt-\(id).json")),
      let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.event == id,
      let event = try? bytes(folder.appendingPathComponent("event-\(id).json")) else { return false }
    return receipt.sha256 == hash(event)
  }
  // Repair only the local receipt cache after matching the exact immutable event.
  static func acceptReceipt(_ data: Data, id: String, in folder: URL) throws {
    let receipt = try JSONDecoder().decode(Receipt.self, from: data)
    guard receipt.event == id,
      receipt.sha256 == (try hash(bytes(folder.appendingPathComponent("event-\(id).json"))))
    else { throw ReviewError("Invalid receipt. Feedback remains pending.") }
    let url = folder.appendingPathComponent("receipt-\(id).json")
    if fm.fileExists(atPath: url.path) {
      if received(id, in: folder) { return }
      _ = try Review.regularFile(url)
      try data.write(to: url, options: .atomic)
    } else {
      try immutable(data, url)
    }
  }
  static func manifest(_ data: Data) throws -> DeskManifest {
    let doc = try JSONDecoder().decode(DeskManifest.self, from: data)
    let bad = ReviewError("Invalid production index. Check revision IDs, media and dependencies.")
    guard doc.version == 1, valid(doc.id), !doc.title.isEmpty, doc.productionRecovery?.valid != false else { throw bad }
    let actionable = Set((doc.work ?? []).filter { $0.state == .action }.map(\.item))
    for (id, devices) in doc.producerStages ?? [:] {
      guard let row = doc.items.first(where: { $0.id == id }), row.decisionMode == .stage,
        row.kind == "direction", !row.isEvidence, actionable.contains(id),
        Set(devices).count == devices.count, devices.allSatisfy({ device in
          doc.processingDevices?.contains(device) == true && doc.administration?.admins.contains(device) == true &&
            doc.administration?.members.contains { $0.id == device && $0.enabled && $0.owner } == true
        }) else { throw bad }
    }
    for (id, result) in doc.applications ?? [:] {
      guard valid(id), result.sha256.count == 64, result.sha256.allSatisfy({ $0.isHexDigit }),
            doc.acknowledgments?[id] == result.sha256 else { throw bad }
    }
    var seen = Set<String>()
    var versions = Set<String>()
    for i in doc.items {
      guard valid(i.id), valid(i.subject), i.revision > 0, i.refs.allSatisfy(seen.contains),
        seen.insert(i.id).inserted, versions.insert(i.subject + "/" + String(i.revision)).inserted,
        [
          "classification", "story", "direction", "asset", "catalog", "audio", "simulation",
          "model", "projection",
          "scene", "cut", "casting",
        ].contains(i.kind),
        Set(i.blocks.map(\.id)).count == i.blocks.count,
        Set((i.questions ?? []).map(\.id)).count == (i.questions ?? []).count,
        (i.questions ?? []).allSatisfy({ valid($0.id) && !$0.text.isEmpty }),
        i.blocks.allSatisfy({ valid($0.id) && !$0.text.isEmpty }),
        i.media.allSatisfy({ blob($0.file) && !$0.label.isEmpty })
      else { throw bad }
      if i.decisionMode != nil {
        guard i.kind != "story", i.kind != "classification", let questions = i.questions,
          (1...64).contains(questions.count),
          questions.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw bad }
      }
      if let access = i.reviewAccess {
        guard i.kind != "story", valid(access.asset), valid(access.previous),
          !access.fixed || access.access == .local
        else { throw bad }
      }
      if i.kind == "classification" {
        guard i.reviewAccess != nil, i.media.isEmpty, i.blocks.isEmpty,
          (i.questions ?? []).isEmpty, i.refs.isEmpty
        else { throw bad }
      } else if ["story", "direction"].contains(i.kind) {
        guard !i.blocks.isEmpty,
          i.kind != "story" || (i.details.isEmpty && i.media.isEmpty && i.refs.isEmpty)
        else { throw bad }
      } else if i.media.count < (i.kind == "projection" ? 2 : 1) {
        throw bad
      }
    }
    if let hidden = doc.withdrawnMediaV1 {
      guard doc.work != nil, Set(hidden).isSubset(of: seen),
            Set(hidden).isDisjoint(with: (doc.work ?? []).map(\.item)),
            !doc.items.contains(where: { !Set(hidden).isDisjoint(with: $0.refs) }) else { throw bad }
    }
    if let retired = doc.retiredItemsV1 {
      guard retired.allSatisfy(valid), Set(retired).count == retired.count,
            seen.isDisjoint(with: retired) else { throw bad }
    }
    if let work = doc.work {
      let current = Set(doc.latest.map(\.id))
      guard Set(work.map(\.item)).count == work.count,
        work.allSatisfy({
          seen.contains($0.item) && $0.label.count <= 320
            && ($0.state == .history || current.contains($0.item))
        })
      else { throw bad }
    }
    let requests = doc.requests
    for (item, update) in doc.activity ?? [:] {
      guard requests[item]?.state == .waiting, update.since > 0,
        update.since <= update.checked, update.checked < 100_000_000_000
      else { throw bad }
    }
    for date in [doc.reported, doc.workerSeen].compactMap({ $0 }) {
      guard date > 0, date < 100_000_000_000 else { throw bad }
    }
    for (item, step) in doc.steps ?? [:] {
      guard doc.activity?[item]?.state == .stalled,
        let row = doc.items.first(where: { $0.id == item }), row.kind == "direction",
        (step.checked == nil) == (step.ok == nil) else { throw bad }
      if let checked = step.checked, !(1..<100_000_000_000).contains(checked) { throw bad }
      if let key = step.key, key.range(of: "^[0-9a-f]{64}$", options: .regularExpression) == nil {
        throw bad
      }
      if let task = step.assignment {
        guard step.key != nil, task.valid(for: step.kind) else { throw bad }
      }
      if let claims = step.claims {
        let lines = Set(row.blocks.map(\.id))
        guard step.kind == .research, claims.count <= 1000,
          claims.allSatisfy({ name, ids in
            name.range(of: "^C[0-9]{1,8}$", options: .regularExpression) != nil
              && ids.count <= lines.count && Set(ids).isSubset(of: lines)
          }) else { throw bad }
      }
    }
    for (id, _) in doc.reviewTargetsV1 ?? [:] {
      guard let parent = doc.items.first(where: { $0.id == id }), doc.reviewTarget(parent, validating: true) != nil else { throw bad }
    }
    for (id, step) in doc.executionV1 ?? [:] {
      guard requests[id]?.state == .waiting, let row = doc.items.first(where: { $0.id == id }),
            row.kind == "direction", row.decisionMode == nil, step.revision == row.revision else { throw bad }
    }
    for (item, work) in doc.productionWork ?? [:] {
      guard requests[item]?.state == .waiting, let row = doc.items.first(where: { $0.id == item }),
            row.kind == "direction", row.decisionMode == nil, (1..<100_000_000_000).contains(work.due),
            work.key.map({ DeskStore.blob($0 + ".wav") }) ?? true,
            work.validInventory,
            work.validHistory, work.validShotStage, work.validDispatch,
            work.motion.map({ work.boardReview == .pass && $0.valid(work.sceneCount, doc.pictureDispatch?[item]?.shots) }) ?? true,
            work.sceneCount.map({ work.preview != nil && (1...5000).contains($0) }) ?? true,
            work.timingCheck == nil || work.overrunCue != nil,
            work.affectedLines.map({ work.timingCheck != nil && (1...5000).contains($0) }) ?? true,
            work.overrunCue.map({ work.kind == .mix && [.failed, .claimed, .overdue].contains(work.state) && $0.range(of: #"^C-E[0-9]{2,3}-S[0-9]{2,3}-[0-9]{3,5}\z"#, options: .regularExpression) != nil }) ?? true,
            work.boardReview == nil || work.preview != nil,
            work.preview == nil || (work.kind == .scenes && doc.preview(for: row) != nil)
      else { throw bad }
    }
    for (parent, art) in doc.artworkReviews ?? [:] {
      guard art.valid(doc, parent: parent) else { throw bad }
    }
    var linkedReviews = Set<String>()
    for (parent, work) in doc.productionWork ?? [:] {
      guard let id = work.reviewCard else { continue }
      guard linkedReviews.insert(id).inserted else { throw bad }
      let question = work.dispatchStage?.rawValue ?? "shots"
      guard let row = doc.items.first(where: { $0.id == parent }),
            let card = doc.items.first(where: { $0.id == id }), card.decisionMode == .stage,
            card.kind == "direction", card.questions?.map(\.id) == [question], card.show == row.show, card.season == row.season,
            card.episode == row.episode, card.revision == row.revision,
            requests[id]?.state == .action, doc.producerStages?[id]?.isEmpty == false else { throw bad }
    }
    for (item, job) in doc.pictureDispatch ?? [:] {
      guard requests[item]?.state == .waiting,
        let row = doc.items.first(where: { $0.id == item }), row.kind == "direction", row.decisionMode == nil,
        doc.steps?[item] == nil, doc.activity?[item] == nil, doc.followUps?[item] == nil,
        (1...100000).contains(job.shots), job.key.utf8.count == 64,
        job.key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { throw bad }
    }
    for (item, key) in doc.followUps ?? [:] {
      guard requests[item]?.state == .waiting, key.count == 64,
        key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { throw bad }
    }
    return doc
  }
  static func event(_ data: Data, _ doc: DeskManifest) throws -> DeskEvent {
    let e = try JSONDecoder().decode(DeskEvent.self, from: data)
    guard e.version == 1, valid(e.id), valid(e.author), e.library == doc.id,
      doc.items.contains(where: { $0.id == e.item && $0.revision == e.revision }),
      [
        "note", "acknowledged", "working", "ready", "verified", "retained", "deferred", "reopen",
        "decision", "snapshot", "reply", "withdrawn",
      ].contains(e.action),
      e.created >= 0, e.created < 1e12, !e.text.isEmpty, e.text.unicodeScalars.count <= 64000,
      e.attachments.count <= 8,
      e.attachments.allSatisfy(blob), e.parent.map(valid) ?? true, e.parent != e.id
    else { throw ReviewError("Unrecognized feedback. Your local notes are safe.") }
    if e.action == "decision", let item = doc.items.first(where: { $0.id == e.item }),
      let mode = item.decisionMode
    {
      let a = e.anchor
      guard let choice = a["decision"], a["reviewed"] == mode.rawValue,
        ["pass", "notes", "rework", "uncertain"].contains(choice)
          || (mode == .draft && choice == "check"),
        !e.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        (choice == "pass"
          ? a["note"] == nil && e.text == mode.approval
          : a["note"]?.utf8.elementsEqual(e.text.utf8) == true),
        (a["block"] == nil && a["quote"] == nil)
          || item.blocks.contains(where: { $0.id == a["block"] && a["quote"]?.utf8.elementsEqual($0.text.utf8) == true })
      else { throw ReviewError("Confirm the decision, note and original passage.") }
    }
    if let proposed = e.anchor["proposedAccess"] {
      guard let current = doc.items.first(where: { $0.id == e.item })?.reviewAccess,
        !current.fixed, e.action == "note", ReviewAccess.Level(rawValue: proposed) != nil,
        proposed != current.access.rawValue, e.anchor["accessAsset"] == current.asset,
        e.anchor["accessPrevious"] == current.previous,
        !e.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw ReviewError("This classification proposal needs the original asset revision.") }
    }
    return e
  }
  // Remember identity, never the withdrawn script or media. A missing row must
  // not let another work inherit an old decision by reusing an ID or revision.
  private struct Retired: Codable {
    let revision: Int
    let edition, content: String
    init(_ item: DeskItem) throws {
      revision = item.revision
      edition = DeskStore.hash(Data((item.subject + "/" + String(revision)).utf8))
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      content = DeskStore.hash(try encoder.encode(item))
    }
  }

  static func reconcile(_ old: DeskManifest, _ doc: DeskManifest, in dir: URL, commit: Bool = true) throws {
    let conflict = ReviewError("The library is older or a revision changed. Sync the latest published copy.")
    guard old.id == doc.id else { throw conflict }
    let file = dir.appendingPathComponent(".retired-items.json")
    var retired = fm.fileExists(atPath: file.path)
      ? try JSONDecoder().decode([String:Retired].self, from: bytes(file)) : [:]
    let rows = Dictionary(uniqueKeysWithValues: doc.items.map { ($0.id, $0) })
    let prior = Set(old.items.map(\.id))
    let newer = doc.reported.map { $0 > (old.reported ?? 0) } ?? false
    let explicit = Set(doc.retiredItemsV1 ?? [])
    if !retired.isEmpty || old.withdrawnMediaV1 != nil || old.retiredItemsV1 != nil {
      guard (doc.reported ?? 0) >= (old.reported ?? 0),
        Set(old.retiredItemsV1 ?? []).isSubset(of: explicit) else { throw conflict }
    }
    var changed = false
    for item in old.items {
      if let current = rows[item.id] {
        guard item == current else { throw conflict }
      } else {
        guard explicit.contains(item.id) || (newer && doc.work != nil) else { throw conflict }
        retired[item.id] = try Retired(item)
        changed = true
      }
    }
    if !retired.isEmpty {
      let editions = Set(retired.values.map(\.edition))
      for item in doc.items where !prior.contains(item.id) {
        let key = try Retired(item)
        if let previous = retired[item.id] {
          guard newer && previous.content == key.content else { throw conflict }
        } else if editions.contains(key.edition) { throw conflict }
      }
    }
    if commit && changed {
      try JSONEncoder().encode(retired).write(to: file, options: [.atomic, .completeFileProtection])
    }
  }

  // The outbox remains immutable. Only eligible events enter the current
  // library, signed upload and feedback counts. Others are exportable locally.
  static func indexedEvent(_ data: Data, name: String, doc: DeskManifest, removed: Bool = false) throws -> DeskEvent? {
    let e = try JSONDecoder().decode(DeskEvent.self, from: data)
    guard e.library == doc.id, e.version == 1, valid(e.item), valid(e.id), e.revision > 0,
      name == "event-\(e.id).json", e.attachments.allSatisfy(blob) else {
      throw ReviewError("Invalid feedback identity.")
    }
    if doc.withdrawnMediaV1?.contains(e.item) == true || !doc.items.contains(where: { $0.id == e.item }) {
      return removed ? e : nil
    }
    return removed ? nil : try event(data, doc)
  }

  struct FeedbackGroups {
    var active = [DeskEvent]()
    var held = [DeskEvent]()
    var damaged = [String]()
  }

  static func feedbackGroups(_ local: URL, _ doc: DeskManifest) throws -> FeedbackGroups {
    var group = FeedbackGroups()
    var withheld = Set<String>()
    var children = [String:[String]]()
    var rows = [DeskEvent]()
    for name in try fm.contentsOfDirectory(atPath: local.path)
      where name.hasPrefix("event-") && name.hasSuffix(".json") {
      let data = try bytes(local.appendingPathComponent(name))
      do {
        let e: DeskEvent
        if let active = try indexedEvent(data, name: name, doc: doc) { e = active }
        else {
          e = try JSONDecoder().decode(DeskEvent.self, from: data)
          withheld.insert(e.id)
        }
        rows.append(e)
        if let parent = e.parent { children[parent,default: []].append(e.id) }
      } catch {
        // Keep the original local file. A bad event cannot become an approval
        // or prevent a different episode from receiving its current work.
        let id = String(name.dropFirst(6).dropLast(5))
        if valid(id) { withheld.insert(id) }
        group.damaged.append(name)
      }
    }
    var pending = Array(withheld)
    while let id = pending.popLast() {
      for child in children[id] ?? [] where withheld.insert(child).inserted { pending.append(child) }
    }
    for e in rows.sorted(by: { $0.created > $1.created }) {
      if withheld.contains(e.id) { group.held.append(e) } else { group.active.append(e) }
    }
    return group
  }

  static func events(_ local: URL, _ doc: DeskManifest, removed: Bool = false) throws -> [DeskEvent] {
    let group = try feedbackGroups(local, doc)
    return removed ? group.held : group.active
  }
  static func immutable(_ data: Data, _ dest: URL) throws {
    if fm.fileExists(atPath: dest.path) {
      guard try bytes(dest) == data else {
        throw ReviewError("Conflicting version. Both copies were kept.")
      }
    } else {
      let tmp = dest.deletingLastPathComponent().appendingPathComponent(
        ".pending-" + UUID().uuidString)
      defer { try? fm.removeItem(at: tmp) }
      try data.write(to: tmp, options: .withoutOverwriting)
      try fm.moveItem(at: tmp, to: dest)
    }
  }
  static func cachedBoard(_ file: String, in dir: URL,
                          validate: @MainActor @Sendable () throws -> Void) async throws -> Bool {
    guard blob(file), file.hasSuffix(".mp4") else { throw ReviewError("Invalid storyboard.") }
    let cached = dir.appendingPathComponent(file)
    guard fm.fileExists(atPath: cached.path) else { return false }
    let original = try fm.attributesOfItem(atPath: cached.path)
    let actual = try Source.identify(Review.regularFile(cached), name: file)
    if actual.sha256 == String(file.prefix(64)) { return true }
    // Preserve one damaged cache entry per movie. Never touch the original in the library.
    try Task.checkCancellation()
    try await validate()
    try Task.checkCancellation()
    let current = try fm.attributesOfItem(atPath: Review.regularFile(cached).path)
    guard let inode = original[.systemFileNumber] as? NSNumber,
          current[.systemFileNumber] as? NSNumber == inode,
          current[.modificationDate] as? Date == original[.modificationDate] as? Date,
          current[.size] as? NSNumber == original[.size] as? NSNumber
    else { throw ReviewError("Storyboard changed. Try opening it again.") }
    let backup = dir.appendingPathComponent(".damaged-" + file)
    if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: Review.regularFile(backup)) }
    try fm.moveItem(at: cached, to: backup)
    return false
  }

  static func copy(_ file: String, from source: URL, to folder: URL, resolved: URL? = nil) throws {
    guard blob(file) else { throw ReviewError("Invalid file reference.") }
    let dest = folder.appendingPathComponent(file)
    if fm.fileExists(atPath: dest.path) {
      guard
        try Source.identify(Review.regularFile(dest), name: file).sha256 == String(file.prefix(64))
      else { throw ReviewError("Stored content differs. Keep both copies and check the original.") }
      return
    }
    let tmp = folder.appendingPathComponent(".pending-" + UUID().uuidString)
    defer { try? fm.removeItem(at: tmp) }
    try coordinatedRead(resolved ?? source.appendingPathComponent(file)) {
      try fm.copyItem(at: Review.regularFile($0), to: tmp)
    }
    guard try Source.identify(tmp, name: file).sha256 == String(file.prefix(64)) else {
      throw ReviewError("Transfer incomplete. Retry sync.")
    }
    try fm.moveItem(at: tmp, to: dest)
  }
  static func refresh(_ source: URL, local: URL, expected: String?, request: String? = nil) throws
    -> DeskManifest
  {
    try VideoFolder.scoped(source) {
      let raw = try coordinatedRead(source.appendingPathComponent("production.json")) {
        try bytes($0)
      }
      let doc = try manifest(raw)
      guard expected == nil || expected == doc.id else {
        throw ReviewError("Choose the original production folder.")
      }
      try LocalReviews.ensureDirectory(local)
      let file = local.appendingPathComponent("production.json")
      if fm.fileExists(atPath: file.path) {
        let old = try manifest(bytes(file))
        try reconcile(old, doc, in: local)
      }
      if let request, let row = doc.items.first(where: { $0.id == request }) {
        for m in row.media { try copy(m.file, from: source, to: local) }
      }
      try raw.write(to: file, options: .atomic)
      for e in try events(local, doc) where e.author == ProductionDesk.author {
        let name = "event-\(e.id).json"
        let payload = try bytes(local.appendingPathComponent(name))
        let receipt = "receipt-\(e.id).json"
        if received(e.id, in: local) { continue }
        for blob in e.attachments { try copy(blob, from: local, to: source) }
        try immutable(payload, source.appendingPathComponent(name))
        let remote = source.appendingPathComponent(receipt)
        if fm.fileExists(atPath: remote.path) {
          try acceptReceipt(bytes(remote), id: e.id, in: local)
        }
      }
      for name in try fm.contentsOfDirectory(atPath: source.path)
      where name.hasPrefix("event-") && name.hasSuffix(".json") {
        let data = try bytes(source.appendingPathComponent(name))
        guard let e = try indexedEvent(data, name: name, doc: doc) else { continue }
        let target = local.appendingPathComponent(name)
        if !fm.fileExists(atPath: target.path) {
          for blob in e.attachments { try copy(blob, from: source, to: local) }
        }
        try immutable(data, target)
      }
      return doc
    }
  }
}

// A directory grant supplies reads only. Feedback still uses the paired device file.
enum ReviewLibraryFolder {
  static func key(_ library: String) -> String { "readRoot." + library }
  static func saved(_ library: String) -> Data? { UserDefaults.standard.data(forKey: key(library)) }

  static func resolve(_ data: Data) throws -> (URL, Bool) {
    var stale = false
    let url = try URL(resolvingBookmarkData: data, options: .withoutUI,
      relativeTo: nil, bookmarkDataIsStale: &stale)
    return (url, stale)
  }

  // A starting location is only a hint to Files. It grants no access.
  static func startingLocation(_ library: String?) -> URL? {
    guard let library else { return nil }
    if let data = saved(library), let (folder, _) = try? resolve(data) { return folder }
    if let data = UserDefaults.standard.data(forKey: "index." + library),
      let (index, _) = try? resolve(data) { return index.deletingLastPathComponent() }
    return nil
  }

  // File providers can vend an opaque URL for each child. Keep the parent scope
  // open through coordination of individual children. Never download a whole tree.
  static func children(_ url: URL) throws -> [URL] {
    try coordinatedRead(url, options: .immediatelyAvailableMetadataOnly) { folder in
      let info = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard info.isDirectory == true, info.isSymbolicLink != true else {
        throw ReviewError("Select the review folder containing production.json.")
      }
      return try FileManager.default.contentsOfDirectory(at: folder,
        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    }
  }

  static func child(_ name: String, in files: [URL]) throws -> URL {
    let matches = files.filter { $0.lastPathComponent == name }
    guard matches.count == 1, let url = matches.first else {
      throw ReviewError("The folder needs one current copy of " + name + ". Check the folder and sync.")
    }
    return url
  }

  static func manifest(_ files: [URL]) throws -> DeskManifest {
    try coordinatedRead(child("production.json", in: files)) { try DeskStore.manifest(DeskStore.bytes($0)) }
  }
}

@MainActor
final class ProductionDesk: ObservableObject {
  nonisolated static var author: String {
    let key = "reviewer.device"
    if let value = UserDefaults.standard.string(forKey: key) { return value }
    let value = UUID().uuidString
    UserDefaults.standard.set(value, forKey: key)
    return value
  }
  private(set) var auditions = DeskAuditionIndex()
  @Published var doc: DeskManifest? {
    didSet {
      auditions = DeskAuditionIndex(items: doc?.visibleItems ?? [], requests: doc?.requests ?? [:])
      if productionSystemScope != nil, !systemReportScopeIsCurrent { clearProductionSystem() }
    }
  }
  @Published var productionSystem: ProductionReport?
  @Published var systemIssue: ProductionSystemIssue?
  @Published var productionSystemRefresh: UUID?
  var productionSystemScope: String?
  var lastSystemChecks: [String: Int] = [:]
  var productionSystemData: Data?
  var productionSystemTransfer: Task<Data, Error>?
  @Published var notes: [DeskEvent] = []
  @Published private(set) var removedFeedback: [DeskEvent] = []
  var removedFiles: [URL] {
    Set(removedFeedback.flatMap { $0.attachments + ["event-\($0.id).json"] }).sorted().map(file)
  }
  @Published private(set) var damagedFeedbackCount = 0
  private func loadRemovedFeedback(_ library: DeskManifest) throws {
    removedFeedback = []
    damagedFeedbackCount = 0
    let grouped = try DeskStore.feedbackGroups(root, library)
    damagedFeedbackCount = grouped.damaged.count
    removedFeedback = grouped.held.filter { $0.author == Self.author && !received($0) }
  }
  @Published var importingAudio = false
  @Published var audioImportMessage: String?
  @Published var missing: DeskItem?
  @Published var busy = false
  #if REVIEW_SMOKE
    private(set) var scheduledSends = 0
  #endif
  @Published var sendIssue: String?
  @Published var indexIssue: String?
  @Published var refreshIssue: String?
  #if REVIEW_SMOKE && targetEnvironment(simulator)
  var afterFeedbackExport: (() -> Void)?
  var simulateReadInterruptions = 0
  var simulateSendInterruptions = 0
  #endif

  // Retry only a dropped Files helper connection. Authentication, data conflicts,
  // changed libraries and malformed documents must retain their original errors.
  static func interruptedProvider(_ error: Error) -> Bool {
    var current: NSError? = error as NSError
    for _ in 0..<5 {
      guard let value = current else { break }
      if value.domain == NSCocoaErrorDomain, [4097, 4099, 4101].contains(value.code) {
        return true
      }
      current = value.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return false
  }

  private func retryProvider<T>(_ operation: () async throws -> T) async throws -> T {
    do { return try await operation() }
    catch {
      guard Self.interruptedProvider(error) else { throw error }
      try await Task.sleep(for: .milliseconds(900))
      try Task.checkCancellation()
      return try await operation()
    }
  }
  var indexOnly: Bool {
    guard let id = doc?.id else { return false }
    return DriveLibrary.active(id) || UserDefaults.standard.data(forKey: "index." + id) != nil || ReviewLibraryFolder.saved(id) != nil
  }
  var outgoing: [URL] {
    let files = notes.filter {
      $0.author == Self.author
        && !received($0)
    }
    return Set(files.flatMap { $0.attachments + ["event-\($0.id).json"] }).sorted().map(file)
  }
  // Reuse only an index fully validated in this session, including its receipts.
  private var verifiedIndex: Data?
  // The disk cache may already contain a newer index while readIndex is
  // still validating receipts. Bind report reads to the applied snapshot.
  private(set) var systemIndexDigest: String?
  private var sendingGeneration = UUID()
  private var unchangedChecks = 0
  private var canIdle: Bool {
    guard indexOnly, pending == 0, sendIssue == nil, indexIssue == nil, !pairingPending else { return false }
    guard let link = autoLink else { return true }
    return doc?.processingDevices?.contains(link.identifier) == true
  }
  var pollSeconds: Int {
    guard canIdle, doc?.activity?.values.contains(where: {
      $0.display(at: Date()) == .running
    }) != true else { return 45 }
    return [45, 90, 180, 300][unchangedChecks]
  }
  func pollWhileActive() async {
    unchangedChecks = 0
    while !Task.isCancelled {
      // Leaving the scene stops polling. Work already started keeps its own lifetime.
      if backgroundEnabled {
        await Task {
          await DriveTransfers.$scheduled.withValue(true) { await sync(quiet: true) }
        }.value
      } else {
        await DriveTransfers.$visiblePoll.withValue(true) { await sync(quiet: true) }
      }
      // Wake sooner when a save, reconnect or manual refresh resets the interval.
      let start = ContinuousClock.now
      while !Task.isCancelled {
        let left = ContinuousClock.now.duration(to: start.advanced(by: .seconds(pollSeconds)))
        if left <= .zero { break }
        do { try await Task.sleep(for: min(left, .seconds(45))) }
        catch { return }
      }
    }
  }
  @discardableResult
  func readIndex(_ url: URL, expected: String? = nil, stale: Bool = false, reuse: Bool = false,
                 directory: Bool = false, native: DriveLibrary? = nil, enrolling: Bool = false) async throws -> Bool {
    let generation = sendingGeneration
    let previous = reuse && !stale && expected == doc?.id && expected != nil ? verifiedIndex : nil
    let cached = file("production.json")
    let result = try await Task.detached { () throws -> (DeskManifest, Data)? in
      try VideoFolder.scoped(url) {
        let index = directory
          ? try ReviewLibraryFolder.child("production.json", in: ReviewLibraryFolder.children(url)) : url
        let data = try coordinatedRead(index) { try DeskStore.bytes($0) }
        if let expected, DeskCredential.read(expected) != nil
          || UserDefaults.standard.data(forKey: "folder." + expected) != nil
        { throw ReviewError("Disconnect the other library connection first.") }
        if let previous, data == previous, FileManager.default.fileExists(atPath: cached.path),
          try DeskStore.bytes(cached) == data { return nil }
        let doc = try DeskStore.manifest(data)
        guard expected == nil || expected == doc.id, DeskCredential.read(doc.id) == nil,
          UserDefaults.standard.data(forKey: "folder." + doc.id) == nil
        else {
          throw ReviewError("Check the library or disconnect its existing folder first.")
        }
        let dir = DeskStore.base.appendingPathComponent(doc.id, isDirectory: true)
        try LocalReviews.ensureDirectory(dir)
        let dest = dir.appendingPathComponent("production.json")
        let stored = FileManager.default.fileExists(atPath: dest.path) ? try DeskStore.bytes(dest) : nil
        if let stored, stored != data {
          let old = try DeskStore.manifest(stored)
          try DeskStore.reconcile(old, doc, in: dir)
        }
        let key = directory ? ReviewLibraryFolder.key(doc.id) : "index." + doc.id
        // A valid saved bookmark doesn't need another round trip to Files.
        let refresh = native == nil && (expected == nil || stale || UserDefaults.standard.data(forKey: key) == nil)
        let bookmark = refresh ? try url.bookmarkData(
          options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) : nil
        if stored != data { try data.write(to: dest, options: .atomic) }
        if let bookmark { UserDefaults.standard.set(bookmark, forKey: key) }
        if !directory && expected == nil && native == nil {
          // An explicit file reconnect must supersede an unavailable folder.
          UserDefaults.standard.removeObject(forKey: ReviewLibraryFolder.key(doc.id))
        }
        let feedback = try DeskStore.feedbackGroups(dir, doc)
        for e in feedback.active + feedback.held where e.author == ProductionDesk.author {
          if let hash = doc.acknowledgments?[e.id],
            try DeskStore.hash(DeskStore.bytes(dir.appendingPathComponent("event-\(e.id).json")))
              == hash
          {
            if !DeskStore.received(e.id, in: dir) {
              try DeskStore.acceptReceipt(
                JSONEncoder().encode(DeskStore.Receipt(event: e.id, sha256: hash)), id: e.id, in: dir)
            }
          }
        }
        return (doc, data)
      }
    }.value
    indexIssue = nil
    guard let (current, bytes) = result else { return false }
    if let native, !DriveLibrary.active(current.id) || !reuse {
      guard generation == sendingGeneration else { throw CancellationError() }
      try native.save(current.id, enrolling: enrolling)
    }
    if expected == nil { path = [] }
    if doc?.id != current.id { sendIssue = nil }
    let digest = DeskStore.hash(bytes)
    if systemIndexDigest != digest { clearProductionSystem() }
    systemIndexDigest = digest
    doc = current
    if var link = autoLink, let request = link.pairing {
      link.pairing = canPair ? request.reconciled(in: current) : nil
      if link.pairing == nil || request.result != link.pairing?.result {
        UserDefaults.standard.set(try JSONEncoder().encode(link), forKey: "send." + current.id)
      }
    }
    UserDefaults.standard.set(current.id, forKey: "desk.library")
    defaultBackgroundIfConnected()
    notes = try DeskStore.events(root, current)
    try loadRemovedFeedback(current)
    verifiedIndex = bytes
    status = autoLink == nil ? "Manual export" : "Auto-Send"
    return true
  }
  func attachMedia(_ urls: [URL], to row: DeskItem) async {
    guard !busy, doc?.items.contains(row) == true else { return }
    busy = true
    defer { busy = false }
    do {
      let dir = root
      try await BackgroundTransfer.run("Import review media") {
        for url in urls {
          try VideoFolder.scoped(url) {
            try coordinatedRead(url) { input in
              let hash = try Source.identify(Review.regularFile(input), name: url.lastPathComponent)
                .sha256
              guard let media = row.media.first(where: { $0.file.hasPrefix(hash + ".") }) else {
                throw ReviewError("This file does not match the selected review.")
              }
              let dest = dir.appendingPathComponent(media.file)
              if !FileManager.default.fileExists(atPath: dest.path) {
                let tmp = dir.appendingPathComponent(".pending-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: tmp) }
                try FileManager.default.copyItem(at: input, to: tmp)
                guard try Source.identify(tmp, name: media.file).sha256 == hash else {
                  throw ReviewError("Incomplete media.")
                }
                try FileManager.default.moveItem(at: tmp, to: dest)
              }
            }
          }
        }
      }
      if available(row) { path.append(row.id) } else { missing = row }
    } catch { self.error = error.localizedDescription }
  }
  @Published var error: String?
  @Published var status = "On this device"
  @Published var path = [String]()
  var root: URL { DeskStore.base.appendingPathComponent(doc?.id ?? "none", isDirectory: true) }
  func hasPending(_ events: [DeskEvent]) -> Bool {
    events.contains { $0.library == doc?.id && $0.author == Self.author && !received($0) }
  }

  var pending: Int {
    notes.filter {
      $0.author == Self.author
        && !received($0)
    }.count
  }
  struct LibraryTitle: Decodable { let id, title: String }
  var libraries: [LibraryTitle] {
    ((try? FileManager.default.contentsOfDirectory(
      at: DeskStore.base, includingPropertiesForKeys: nil)) ?? []).compactMap {
        guard DeskStore.valid($0.lastPathComponent) else { return nil }
        if let doc, doc.id == $0.lastPathComponent {
          return LibraryTitle(id: doc.id, title: doc.title)
        }
        guard
          let header = try? JSONDecoder().decode(
            LibraryTitle.self,
            from:
              DeskStore.bytes($0.appendingPathComponent("production.json"))),
          header.id == $0.lastPathComponent
        else { return nil }
        return header
      }.sorted { $0.title < $1.title }
  }
  init() {
    _ = Self.author
    if let id = UserDefaults.standard.string(forKey: "desk.library"), DeskStore.valid(id) {
      select(id)
    }
  }
  func disconnect() {
    guard !busy, let doc else { return }
    setBackground(false)
    DriveTransfers.shared.cancel(library: doc.id)
    stopSending()
    DriveLibrary.forget(doc.id)
    DeskCredential.clear(doc.id)
    UserDefaults.standard.removeObject(forKey: "audio." + doc.id)
    UserDefaults.standard.removeObject(forKey: ReviewLibraryFolder.key(doc.id))
    UserDefaults.standard.removeObject(forKey: "index." + doc.id)
    UserDefaults.standard.removeObject(forKey: "folder." + doc.id)
    indexIssue = nil
    status = "Offline · disconnected"
  }
  func select(_ id: String) {
    guard !busy, DeskStore.valid(id) else { return }
    do {
      let folder = DeskStore.base.appendingPathComponent(id)
      let bytes = try DeskStore.bytes(folder.appendingPathComponent("production.json"))
      let d = try DeskStore.manifest(bytes)
      let feedback = try DeskStore.events(folder, d)
      verifiedIndex = nil
      clearProductionSystem()
      systemIndexDigest = DeskStore.hash(bytes)
      refreshIssue = nil
      unchangedChecks = 0
      path = []
      doc = d
      indexIssue = nil
      sendIssue = nil
      notes = feedback
      try loadRemovedFeedback(d)
      UserDefaults.standard.set(id, forKey: "desk.library")
      defaultBackgroundIfConnected()
      status = "On this device"
    } catch { self.error = error.localizedDescription }
  }
  func file(_ name: String) -> URL { root.appendingPathComponent(name) }
  func available(_ row: DeskItem) -> Bool {
    row.media.allSatisfy { FileManager.default.fileExists(atPath: file($0.file).path) }
  }
  func open(_ item: DeskItem, navigate: Bool = true) async {
    guard doc?.visibleItems.contains(item) == true else {
      error = "Production removed this review. Return to the library for the latest work."
      return
    }
    let transfer = !available(item) ? BackgroundTransfer.hold("Download review") : nil
    defer { transfer?.finish() }
    if usesDrive, !item.media.isEmpty, let id = doc?.id {
      guard !busy, doc?.items.contains(item) == true else {
        error = busy ? "A transfer is in progress. Open this review when it finishes." : "Sync and open the current review."
        return
      }
      busy = true
      defer { busy = false }
      let generation = sendingGeneration
      do {
        try await DriveLibrary.openMedia(item, root: root, state: doc?.requests[item.id]?.state) {
          guard self.sendingGeneration == generation, self.doc?.id == id, self.doc?.items.contains(item) == true
          else { throw CancellationError() }
          return Set(self.notes.flatMap(\.attachments))
        }
        guard generation == sendingGeneration, doc?.id == id, doc?.items.contains(item) == true else { return }
      } catch { self.error = error.localizedDescription; return }
    }
    if !available(item) && indexOnly, let id = doc?.id, let grant = ReviewLibraryFolder.saved(id) {
      guard !busy, doc?.items.contains(item) == true else { return }
      busy = true
      let dir = root
      do {
        try await Task.detached {
          let (folder, _) = try ReviewLibraryFolder.resolve(grant)
          try VideoFolder.scoped(folder) {
            let files = try ReviewLibraryFolder.children(folder)
            let current = try ReviewLibraryFolder.manifest(files)
            guard current.id == id, current.items.contains(item) else {
              throw ReviewError("Check the connected review folder and sync.")
            }
            for media in item.media where !FileManager.default.fileExists(atPath: dir.appendingPathComponent(media.file).path) {
              let source = try ReviewLibraryFolder.child(media.file, in: files)
              try DeskStore.copy(media.file, from: folder, to: dir, resolved: source)
            }
          }
        }.value
      } catch {
        busy = false
        missing = item
        return
      }
      busy = false
    }
    if !available(item) && indexOnly {
      missing = item
      return
    }
    if !available(item) { await sync(request: item.id) }
    if navigate && doc?.items.contains(item) == true && available(item) {
      UserDefaults.standard.set(item.id, forKey: "last." + (doc?.id ?? ""))
      path.append(item.id)
    }
  }
  private func syncFiles(index: URL?, bookmark: Data?, existing: String?, quiet: Bool, directory: Bool = false) async {
    let changed: Bool
    do {
      changed = try await retryProvider {
        #if REVIEW_SMOKE && targetEnvironment(simulator)
        if simulateReadInterruptions > 0 {
          simulateReadInterruptions -= 1
          throw NSError(domain: NSCocoaErrorDomain, code: 4097)
        }
        #endif
        if let index {
          if directory {
            return try await readIndex(index, expected: indexOnly ? existing : nil, stale: true, directory: true)
          }
          guard !index.lastPathComponent.hasSuffix("-feedback.json") else {
            throw ReviewError("Choose production.json. Device feedback files are selected in Auto-Send.")
          }
          return try await readIndex(index)
        }
        guard let bookmark, let existing else { throw ReviewError("Open the library again.") }
        let (url, stale) = try ReviewLibraryFolder.resolve(bookmark)
        return try await readIndex(url, expected: existing, stale: stale,
          reuse: quiet && canIdle, directory: directory)
      }
    } catch {
      unchangedChecks = 0
      if error is CancellationError { return }
      let interrupted = Self.interruptedProvider(error)
      var message = interrupted
        ? "Files couldn’t refresh the library or check receipts. In the library’s More (…) menu, choose Open library and select production.json again, then tap Sync."
        : error.localizedDescription
      if index == nil {
        // A separate, already paired return file can still accept the exact saved events.
        // Never fall back after an integrity failure or send a cached pairing request.
        if interrupted, existing == doc?.id, paired, pending > 0, !pairingPending,
          !Task.isCancelled {
          do {
            try await sendFeedback()
            message = "Feedback file checked. Receipts are unavailable. In the library’s More (…) menu, choose Open library and select production.json again."
          } catch {
            if error is CancellationError { return }
            sendIssue = Self.interruptedProvider(error)
              ? "Files couldn’t reach the feedback file. Your feedback is saved. Reconnect this device’s feedback file in Connection."
              : error.localizedDescription
          }
        }
        indexIssue = message
        status = "Library refresh failed"
      }
      if !quiet { self.error = index == nil ? (sendIssue ?? message) : message }
      return
    }
    let idle = quiet && index == nil && !changed && canIdle
    unchangedChecks = idle ? min(3, unchangedChecks + 1) : 0
    if idle {
      status = autoLink == nil ? "Index unchanged · Manual export" : "Up to date · Auto-Send"
      return
    }
    do { try await sendFeedback() }
    catch {
      if error is CancellationError { return }
      let message = Self.interruptedProvider(error)
        ? "Files couldn’t confirm delivery. Your feedback is saved. Tap the sync status, choose Change feedback file and reselect this device’s feedback file."
        : error.localizedDescription
      sendIssue = message
      if !quiet { self.error = message }
    }
  }

  func refreshDrive(_ binding: DriveLibrary, connecting: Bool, quiet: Bool, indexOnlyRead: Bool = false) async throws {
    let generation = sendingGeneration
    let api = try await binding.session()
    let files = try await api.list(native: true, library: connecting ? nil : doc?.id)
    guard let manifest = files["production.json"] else { throw ReviewError("No accessible production.json in this Drive folder.") }
    let mirror = DeskStore.base.appendingPathComponent(".drive-" + DeskStore.hash(Data(binding.drive.folder.utf8)), isDirectory: true)
    try LocalReviews.ensureDirectory(mirror)
    try await api.fetch(manifest, to: mirror, library: connecting ? nil : doc?.id)
    try Task.checkCancellation()
    let path = mirror.appendingPathComponent(manifest.name)
    if indexOnlyRead {
      // The owner panel can recheck access but must never enroll, select a
      // return file or start an upload, even when feedback is pending.
      guard generation == sendingGeneration, !connecting, let id = doc?.id else { throw CancellationError() }
      try await readIndex(path, expected: id, reuse: true, native: binding)
      return
    }
    var checked = binding
    let selected = files.values.first(where: { $0.id == binding.replyID })
    if connecting {
      let incoming = try DeskStore.manifest(DeskStore.bytes(path))
      if let id = doc?.id, id != incoming.id { throw ReviewError("Choose the Drive folder for the current library.") }
      if DriveLibrary.active(incoming.id) {
        let old = try DriveLibrary.load(incoming.id)
        guard old.drive.folder == binding.drive.folder else { throw ReviewError("Reconnect the original Drive folder.") }
        if binding.replyID != nil { checked.replySlot = old.replySlot }
      }
      if binding.replyID != nil {
        guard let selected else { throw ReviewError("Select your dedicated feedback file.") }
        // The incoming library can already have a saved slot before its index is open.
        checked = try await checked.checkReturn(selected, api: api, doc: incoming,
                                                previous: FeedbackLink.stored(incoming.id))
      }
    } else if binding.replyName == nil, let selected, let doc, let previous = autoLink,
      let verified = try? await binding.checkReturn(selected, api: api, doc: doc, previous: previous) {
      // Upgrade the original ID on a quiet refresh without requiring a new upload.
      checked = verified
    }
    try Task.checkCancellation()
    guard generation == sendingGeneration else { throw CancellationError() }
    let enrolling = connecting && checked.replyID != nil
    let reuse = !connecting && quiet && canIdle && checked.replyName == binding.replyName
    let changed = try await readIndex(path, expected: doc?.id, reuse: reuse, native: checked, enrolling: enrolling)
    guard generation == sendingGeneration else { throw CancellationError() }
    if autoLink == nil, checked.replyID != nil {
      status = "Index refreshed · Auto-Send off. Choose your Drive feedback file to resume."
      return
    }
    if quiet && !changed && canIdle {
      unchangedChecks = min(3, unchangedChecks + 1)
      status = "Google Drive up to date"
      return
    }
    unchangedChecks = 0
    do {
      try await sendFeedback(enrollDrive: enrolling)
      status = "Google Drive up to date"
    } catch {
      sendIssue = error.localizedDescription
      if !quiet { throw error }
    }
  }

  func sync(
    folder: URL? = nil, index: URL? = nil, libraryFolder: URL? = nil, request: String? = nil, quiet: Bool = false,
    drive: DeskDrive? = nil
  ) async {
    if busy, libraryFolder != nil {
      error = "Sync is still running. Connect the review folder when it finishes."
      return
    }
    guard !busy, folder != nil || index != nil || libraryFolder != nil || doc != nil || drive != nil else { return }
    busy = true
    let transfer = BackgroundTransfer.hold("Sync reviews")
    defer { defaultBackgroundIfConnected() }
    defer { transfer.finish(); busy = false }
    do {
      let existing = doc?.id
      if !quiet || index != nil || folder != nil || drive != nil { unchangedChecks = 0 }
      if usesDrive, let id = existing {
        guard folder == nil, libraryFolder == nil, index == nil, drive == nil else {
          throw ReviewError("Use Connection → Switch back to Files before changing the library.")
        }
        do { try await refreshDrive(DriveLibrary.load(id), connecting: false, quiet: quiet) }
        catch {
          if error is DriveAccessDenied { clearProductionSystem(.message(error.localizedDescription)) }
          if sendIssue == nil { indexIssue = error.localizedDescription }
          if !quiet { self.error = error.localizedDescription }
        }
        return
      }
      if let libraryFolder {
        await syncFiles(index: libraryFolder, bookmark: nil, existing: existing, quiet: false, directory: true)
        return
      }
      if let index {
        await syncFiles(index: index, bookmark: nil, existing: existing, quiet: quiet)
        return
      }
      if folder == nil, drive == nil, let existing,
        indexOnly
      {
        let grant = ReviewLibraryFolder.saved(existing)
        let data = grant ?? UserDefaults.standard.data(forKey: "index." + existing)
        await syncFiles(index: nil, bookmark: data, existing: existing, quiet: quiet, directory: grant != nil)
        return
      }
      if folder == nil,
        let binding = try drive
          ?? existing.flatMap({ DeskCredential.read($0) }).map({
            try JSONDecoder().decode(DeskDrive.self, from: $0)
          })
      {
        let fresh = try await binding.sync(
          expected: drive == nil ? existing : nil, request: request)
        if drive != nil {
          try DeskCredential.save(fresh.id, JSONEncoder().encode(binding))
          UserDefaults.standard.removeObject(forKey: "send." + fresh.id)
          UserDefaults.standard.removeObject(forKey: ReviewLibraryFolder.key(fresh.id))
          UserDefaults.standard.removeObject(forKey: "index." + fresh.id)
          path = []
        }
        doc = fresh
        notes = try DeskStore.events(root, fresh)
        try loadRemovedFeedback(fresh)
        UserDefaults.standard.set(fresh.id, forKey: "desk.library")
        status = "Drive checked"
        return
      }
      if folder == nil, let existing,
        UserDefaults.standard.data(forKey: "folder." + existing) == nil
      {
        indexIssue = nil
        status = "Offline · disconnected"
        if !quiet { self.error = "Reconnect this library to sync." }
        return
      }
      let result = try await Task.detached {
        let url: URL
        if let folder {
          url = folder
        } else {
          guard let id = existing, let data = UserDefaults.standard.data(forKey: "folder." + id)
          else {
            throw ReviewError("Reconnect the production folder to sync.")
          }
          var stale = false
          url = try URL(
            resolvingBookmarkData: data, options: .withoutUI, relativeTo: nil,
            bookmarkDataIsStale: &stale)
        }
        return try VideoFolder.scoped(url) {
          let id = try DeskStore.manifest(
            DeskStore.bytes(url.appendingPathComponent("production.json"))
          ).id
          guard DeskCredential.read(id) == nil else {
            throw ReviewError("This library already uses Drive.")
          }
          if folder != nil, UserDefaults.standard.data(forKey: "index." + id) != nil || ReviewLibraryFolder.saved(id) != nil {
            throw ReviewError("This library already uses a file. Keep Auto-Send or disconnect before switching to folder access.")
          }
          if folder != nil, let old = UserDefaults.standard.data(forKey: "folder." + id) {
            var stale = false
            let known = try URL(
              resolvingBookmarkData: old, options: .withoutUI, relativeTo: nil,
              bookmarkDataIsStale: &stale)
            guard known.standardizedFileURL == url.standardizedFileURL else {
              throw ReviewError(
                "This ID is already connected. Disconnect before changing destinations.")
            }
          }
          let local = DeskStore.base.appendingPathComponent(id, isDirectory: true)
          let bookmark = try url.bookmarkData(
            options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
          let current = try DeskStore.refresh(
            url, local: local, expected: folder == nil ? existing : id, request: request)
          let events = try DeskStore.events(local, current)
          UserDefaults.standard.set(bookmark, forKey: "folder." + id)
          UserDefaults.standard.removeObject(forKey: "send." + id)
          UserDefaults.standard.removeObject(forKey: "index." + id)
          return (current, events)
        }
      }.value
      if folder != nil { path = [] }
      doc = result.0
      UserDefaults.standard.set(result.0.id, forKey: "desk.library")
      notes = try DeskStore.events(root, result.0)
      try loadRemovedFeedback(result.0)
      status = "Folder checked"
    } catch {
      unchangedChecks = 0
      if index == nil && folder == nil && drive == nil { status = "Offline · retry sync" }
      if !quiet { self.error = error.localizedDescription }
    }
  }
  // The review belongs to the cut. Its parent and the subsequent scene job
  // are separate items. Never infer a pass from playback or a planning ticket.
  func storyboardReview(_ row: DeskItem) -> StoryboardReview? {
    guard let doc, row.kind == "direction" || row.kind == "cut" else { return nil }
    let parent: DeskItem
    if row.kind == "cut" {
      guard row.refs.count == 1, let source = doc.items.first(where: { $0.id == row.refs[0] }),
            doc.productionWork?[source.id]?.preview == row.id else { return nil }
      parent = source
    } else {
      guard doc.productionWork?[row.id]?.preview != nil, doc.items.contains(row) else { return nil }
      parent = row
    }
    guard let cut = doc.preview(for: parent), row == parent || row == cut else { return nil }
    let published = doc.productionWork?[parent.id]?.boardReview
    let events = notes.filter {
      $0.library == doc.id && $0.item == cut.id && $0.revision == cut.revision &&
      $0.author == Self.author && $0.action == "decision" && $0.parent == nil &&
      $0.anchor["file"] == cut.media[0].file && ["pass","rework","uncertain"].contains($0.anchor["decision"] ?? "") &&
      !refused($0)
    }
    var choices = Set(events.compactMap { $0.anchor["decision"] })
    if let published { choices.insert(published.rawValue) }
    guard let value = choices.first, let choice = StoryboardReview.Choice(rawValue: value) else { return nil }
    if choices.count > 1 || choice == .conflict {
      return .init(choice: .conflict, received: published == .conflict,
                   detail: "Ask production to reconcile the decisions before proceeding.")
    }
    if published != nil {
      return .init(choice: choice, received: true, detail: "Received by production · R\(cut.revision)")
    }
    guard let event = events.first else { return nil }
    return .init(choice: choice, received: false, detail: transferStatus(event))
  }

  // Scope decisions to this exact assignment and reviewer. Other editions can share a title.
  // Only a digest-confirmed refusal with the original form still open
  // can be corrected. A hold, pending transfer or retired edition stays closed.
  func rejectedDecision(_ event: DeskEvent) -> Bool {
    event.action == "decision" && doc?.requests[event.item]?.state == .action &&
      confirmedResult(event, delivered: received(event)) == .rejected
  }

  func decisionStatus(_ row: DeskItem) -> String? {
    guard let doc else { return nil }
    if row.kind == "cut", let result = storyboardReview(row) { return result.title }
    if doc.archivedForm(row) { return "Previous form · See My Work" }
    if doc.requests[row.id]?.state == .waiting { return "Waiting on production" }
    if let work = doc.work, row.kind == "story" || row.kind == "direction" || row.decisionMode != nil,
      work.first(where: { $0.item == row.id })?.state != .action
    { return "No decision requested" }
    guard row.decisionMode != nil,
      let event = notes.first(where: {
        $0.library == doc.id && $0.author == Self.author && $0.action == "decision"
          && $0.item == row.id && $0.revision == row.revision && !rejectedDecision($0)
      })
    else { return decisionRestricted(row) ? "Access needed · Ask the owner to check your role." : nil }
    if received(event) {
      if confirmedResult(event, delivered: true) != nil { return transferStatus(event) }
      return "Decision received"
    }
    return indexOnly && autoLink == nil ? "Decision saved · Export feedback" : "Decision saved · Awaiting receipt"
  }

  func finishDecision(_ row: DeskItem) {
    guard (row.decisionMode != nil || (row.kind == "cut" && storyboardReview(row) != nil)),
          path.last == row.id, decisionStatus(row) != nil else { return }
    path.removeLast()
  }

  func add(
    _ row: DeskItem, action: String, text: String, anchor: [String: String], parent: String? = nil,
    attachments: [String] = []
  ) throws {
    guard anchor["checkpointV1"] == nil, !row.isCheckpoint || action != "decision" else {
      throw ReviewError("Open the assigned review to record your response.")
    }
    try saveEvent(row, action: action, text: text, anchor: anchor, parent: parent, attachments: attachments)
  }

  func checkpointEvent(_ item: DeskItem) -> DeskEvent? {
    notes.first { event in
      event.library == doc?.id && event.item == item.id && event.revision == item.revision &&
        event.author == Self.author && event.action == "note" && event.anchor["checkpointV1"] == item.id &&
        confirmedResult(event, delivered: received(event)) != .rejected
    }
  }

  func canReviewCheckpoint(_ item: DeskItem) -> Bool {
    mayDeliver(item) && (!(["cast","readers"].contains(item.blocks.first?.text ?? "")) || !restricted(item, "creative"))
  }
  func pendingAccessChange(_ event: DeskEvent, _ item: DeskItem) -> Bool {
    !received(event) && !canReviewCheckpoint(item)
  }
  func checkpointOpen(_ item: DeskItem) -> Bool {
    doc?.items.contains(item) == true && doc?.requests[item.id]?.state == .action &&
      canReviewCheckpoint(item) && checkpointEvent(item) == nil
  }
  func submitCheckpoint(_ row: DeskItem, _ answer: DeskCheckpoint.Answer, played: Set<String>) throws {
    guard checkpointOpen(row), let form = DeskCheckpoint(row),
      let response = form.response(answer, played: played)
    else { throw ReviewError("Complete the review and check that it’s still assigned to this device.") }
    try saveEvent(row, action: "note", text: response.text, anchor: response.anchor)
  }

  private func saveEvent(
    _ row: DeskItem, action: String, text: String, anchor: [String: String], parent: String? = nil,
    attachments: [String] = []
  ) throws {
    guard let doc, doc.visibleItems.contains(row),
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { throw ReviewError("Enter feedback for this item.") }
    if action == "note" {
      let audio = anchor["soundNotesV1"] != nil || anchor["listenNoteV1"] != nil || anchor["releaseListenV1"] != nil || anchor["performanceV1"] != nil || anchor["audioV1"] != nil || anchor["listenerV1"] != nil
        || anchor["assignmentV1"] != nil || anchor["remoteReviewV1"] != nil
      let order = ["recoverV1", "generationV1", "rightsV1", "rightsV2"].contains { anchor[$0] != nil }
      if (order || (anchor["audioV1"] != nil && doc.steps?[row.id]?.kind == .recordings)) && scriptHeld(row) {
        throw ReviewError("Script revision requested. Keep your choices until production updates the assignment.")
      }
      if (audio && restricted(row, "audio")) || (order && restricted(row, "generation")) {
        throw ReviewError("Ask the owner to enable this role in Users & Permissions.")
      }
    }
    // A sync can retire a form while the composer is open. Keep existing events readable.
    if action == "decision", let reason = decisionStatus(row) {
      throw ReviewError(reason)
    }
    if action == "decision", row.decisionMode == .stage,
      parent != nil || !attachments.isEmpty || (anchor["decision"] == "pass" && Set(anchor.keys) != ["reviewed", "decision"]) {
      throw ReviewError("Send annotations separately. A stage approval covers the whole assignment.")
    }
    let e = DeskEvent(
      version: 1, library: doc.id, id: UUID().uuidString, author: Self.author, item: row.id,
      action: action, text: text,
      revision: row.revision, parent: parent, created: Date().timeIntervalSince1970, anchor: anchor,
      attachments: attachments)
    let data = try JSONEncoder().encode(e)
    _ = try DeskStore.event(data, doc)
    guard data.count <= 16_000_000 else {
      throw ReviewError("Feedback is too large. Split it into smaller notes.")
    }
    try DeskStore.immutable(data, file("event-\(e.id).json"))
    notes.insert(e, at: 0)
    unchangedChecks = 0
    #if REVIEW_SMOKE
      scheduledSends += 1
    #endif
    Task {
      #if REVIEW_SMOKE
        defer { scheduledSends -= 1 }
      #endif
      // A foreground refresh may already be awaiting Files when the editor saves.
      for _ in 0..<60 where busy { try? await Task.sleep(for: .milliseconds(250)) }
      if self.doc?.id == e.library { await sync(quiet: true) }
    }
  }
  func save(_ data: Data, ext: String) throws -> String {
    let name = DeskStore.hash(data) + "." + ext
    guard DeskStore.blob(name) else { throw ReviewError("Unsupported attachment.") }
    if !FileManager.default.fileExists(atPath: file(name).path) {
      try data.write(to: file(name), options: .atomic)
    }
    return name
  }
}

// A provider can grant one editable document even when it cannot grant a folder.
// The catalog is never written. The Mac acknowledges immutable event bytes there.
struct FeedbackLink: Codable {
  static func stored(_ library: String) throws -> Self? {
    guard let data = UserDefaults.standard.data(forKey: "send." + library) else { return nil }
    return try JSONDecoder().decode(Self.self, from: data)
  }

  let bookmark: Data
  let slot, code: String
  var identifier: String { DeskStore.hash(Data((slot + code).utf8)) }
  struct Pairing: Codable {
    let id, code: String
    let created: TimeInterval
    var result: String? = nil
    func reconciled(in doc: DeskManifest) -> Self {
      var copy = self
      if let decision = doc.pairingResults?[id], ["paired", "declined"].contains(decision) {
        if let result, ["paired", "declined", "conflict"].contains(result), result != decision { copy.result = "conflict" }
        else { copy.result = decision }
      } else if result == nil && !pending(in: doc) { copy.result = "expired" }
      return copy
    }
    func pending(in doc: DeskManifest) -> Bool {
      let age = Date().timeIntervalSince1970 - created
      return (0..<600).contains(age) && result == nil &&
        !["paired", "declined"].contains(doc.pairingResults?[id] ?? "")
    }
    static func normalize(_ raw: String) -> String? {
      let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard value.utf8.count == 20, value.utf8.allSatisfy({
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
      }) else { return nil }
      return value.uppercased()
    }
  }
  var pairing: Pairing? = nil
  // Contains only the immutable event IDs included in this successful write.
  var delivered: [String]? = nil
  var direct: Bool? = nil
  private struct Envelope: Codable {
    let format, library, slot: String
    var key, body, signature: Data?
  }
  // Security-scoped Files bookmarks can stop resolving if we rename the
  // provider's document. Journal a write locally and recover only its exact
  // interrupted prefix. Never restore a previous pairing request or event set.
  struct WriteIntent: Codable {
    let before, after: Data

    func matches(_ current: Data) -> Bool {
      if current == after || current == before { return true }
      if current.count > before.count { return after.starts(with: current) }
      guard current.count == before.count else { return false }
      let prefix = zip(current, after).prefix(while: { $0 == $1 }).count
      return prefix > 0 && current.dropFirst(prefix) == before.dropFirst(prefix)
    }
  }

  private struct Batch: Codable {
    let format, library, slot, author: String
    let events: [Data]
    let attachments: [String: Data]
    let pairing: Pairing?
  }

  func matchesSignedReturn(_ bytes: Data, library: String, author: String) throws -> Bool {
    let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
    let device = try Self.key(library, create: false).publicKey
    guard envelope.format == "feedback-v1", envelope.library == library,
      envelope.slot == slot, UUID(uuidString: slot) != nil, envelope.key == device.derRepresentation,
      code == String(DeskStore.hash(device.derRepresentation).prefix(20)).uppercased(),
      let body = envelope.body, let signature = envelope.signature,
      device.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: signature), for: body)
    else { return false }
    let batch = try JSONDecoder().decode(Batch.self, from: body)
    return batch.format == envelope.format && batch.library == library && batch.slot == slot && batch.author == author
      && batch.events.isEmpty && batch.attachments.isEmpty && batch.pairing == nil
  }

  static func key(_ id: String, create: Bool = true) throws -> P256.Signing.PrivateKey {
    let name = "feedback.signing." + id
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    // The ad-hoc test bundle has no Keychain entitlement. Use only its disposable test container.
    if let data = UserDefaults.standard.data(forKey: name) {
      return try P256.Signing.PrivateKey(rawRepresentation: data)
    }
    guard create else { throw ReviewError("Feedback recovery requires the original device.") }
    let key = P256.Signing.PrivateKey()
    UserDefaults.standard.set(key.rawRepresentation, forKey: name)
    #else
    if let data = DeskCredential.read(name) {
      return try P256.Signing.PrivateKey(rawRepresentation: data)
    }
    guard create else { throw ReviewError("Feedback recovery requires the original device.") }
    let key = P256.Signing.PrivateKey()
    try DeskCredential.save(name, key.rawRepresentation)
    #endif
    return key
  }

  static func send(_ doc: DeskManifest, from folder: URL, author: String,
                   selecting url: URL? = nil, link: FeedbackLink? = nil, staged: URL? = nil) throws -> FeedbackLink {
    let target: URL
    var stale = false
    if let staged { target = staged }
    else if let url { target = url }
    else if let link {
      target = try URL(resolvingBookmarkData: link.bookmark, options: .withoutUI,
                       relativeTo: nil, bookmarkDataIsStale: &stale)
    } else { throw ReviewError("Choose your device’s feedback file.") }
    var attempt: Pairing?
    if url == nil, let link, doc.processingDevices?.contains(link.identifier) == true,
      doc.pairingAdmins?.contains(link.identifier) == true {
      attempt = link.pairing?.reconciled(in: doc)
    }
    let pairing = attempt.flatMap { $0.pending(in: doc) ? $0 : nil }
    let signing = try key(doc.id)
    let publicKey = signing.publicKey.derRepresentation
    let code = String(DeskStore.hash(publicKey).prefix(20)).uppercased()
    let waiting = try DeskStore.events(folder, doc).filter {
      $0.author == author && !DeskStore.received($0.id, in: folder)
    }.sorted { $0.id < $1.id }
    var events = [Data](), attachments = [String: Data]()
    var total = 0
    func next(_ name: String) throws -> Data {
      let f = try Review.regularFile(folder.appendingPathComponent(name))
      guard let size = try f.resourceValues(forKeys: [.fileSizeKey]).fileSize,
        total + size <= 32_000_000, waiting.count <= 512 else {
        throw ReviewError("Large feedback batch. Use Export feedback or connect a folder.")
      }
      total += size
      return try Data(contentsOf: f)
    }
    for event in waiting {
      for name in event.attachments where attachments[name] == nil {
        let bytes = try next(name)
        guard name.hasPrefix(DeskStore.hash(bytes) + ".") else {
          throw ReviewError("Feedback attachment changed.")
        }
        attachments[name] = bytes
      }
      events.append(try next("event-\(event.id).json"))
    }
    return try VideoFolder.scoped(target) {
      var failure: NSError?
      var result: Result<FeedbackLink, Error>?
      let coordinator = NSFileCoordinator()
      coordinator.coordinate(writingItemAt: target, options: [], error: &failure) { file in
        result = Result {
          let value = try Review.regularFile(file)
          guard let size = try value.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size <= 64_000_000, target.lastPathComponent.hasSuffix("-feedback.json")
          else { throw ReviewError("Choose the dedicated feedback file for this device.") }
          let original = try Data(contentsOf: value)
          let intent = folder.appendingPathComponent(".feedback-write-" + code)
          var packet: Envelope
          if let decoded = try? JSONDecoder().decode(Envelope.self, from: original) {
            packet = decoded
          } else {
            guard let link, url == nil, staged == nil, link.code == code,
                  let journal = try? JSONDecoder().decode(WriteIntent.self,
                    from: Data(contentsOf: Review.regularFile(intent))),
                  journal.matches(original)
            else { throw ReviewError("Check the feedback file. Your pending notes remain on this device.") }
            packet = try JSONDecoder().decode(Envelope.self, from: journal.after)
            guard packet.key == publicKey, packet.slot == link.slot else {
              throw ReviewError("Feedback recovery requires the original device.")
            }
          }
          guard packet.format == "feedback-v1", packet.library == doc.id,
            UUID(uuidString: packet.slot) != nil,
            link == nil || (link?.slot == packet.slot && link?.code == code),
            packet.key == nil || packet.key == publicKey
          else { throw ReviewError("Wrong library or device. Choose a separate feedback file.") }
          let batch = Batch(format: packet.format, library: doc.id, slot: packet.slot,
                            author: author, events: events, attachments: attachments, pairing: pairing)
          let encoder = JSONEncoder()
          encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
          let data = try encoder.encode(batch)
          let signatureOK = packet.signature.flatMap { try? P256.Signing.ECDSASignature(derRepresentation: $0) }
            .map { signing.publicKey.isValidSignature($0, for: data) } ?? false
          if packet.body != data || packet.key != publicKey || !signatureOK || url != nil || FileManager.default.fileExists(atPath: intent.path) {
            packet.key = publicKey
            packet.body = data
            packet.signature = try signing.signature(for: data).derRepresentation
            let raw = try encoder.encode(packet)
            guard raw.count <= 64_000_000 else { throw ReviewError("Use Export feedback for this batch.") }
            if staged == nil {
              try encoder.encode(WriteIntent(before: original, after: raw)).write(to: intent, options: .atomic)
            }
            let handle = try FileHandle(forWritingTo: value)
            defer { try? handle.close() }
            try handle.write(contentsOf: raw)
            try handle.truncate(atOffset: UInt64(raw.count))
            try handle.synchronize()
            guard try Data(contentsOf: value) == raw else { throw ReviewError("Could not verify the write.") }
            if staged == nil { try FileManager.default.removeItem(at: intent) }
          }
          if staged != nil {
            return FeedbackLink(bookmark: link?.bookmark ?? Data(), slot: packet.slot, code: code, pairing: attempt, delivered: waiting.map(\.id), direct: staged != nil)
          }
          if url == nil, !stale, let link {
            return FeedbackLink(bookmark: link.bookmark, slot: packet.slot, code: code, pairing: attempt, delivered: waiting.map(\.id), direct: staged != nil)
          }
          var refreshed = target
          refreshed.removeAllCachedResourceValues()
          return FeedbackLink(bookmark: try refreshed.bookmarkData(options: .minimalBookmark,
            includingResourceValuesForKeys: nil, relativeTo: nil), slot: packet.slot, code: code, pairing: attempt, delivered: waiting.map(\.id), direct: staged != nil)
        }
      }
      if let failure { throw failure }
      guard let result else { throw ReviewError("Feedback file unavailable.") }
      return try result.get()
    }
  }
}

extension ProductionDesk {
  var autoLink: FeedbackLink? {
    guard indexOnly, let id = doc?.id else { return nil }
    return try? FeedbackLink.stored(id)
  }
  func stopSending() {
    clearProductionSystem()
    sendingGeneration = UUID()
    unchangedChecks = 0
    guard let id = doc?.id else { return }
    DriveTransfers.shared.cancel(library: id, uploadsOnly: true)
    if let link = autoLink, let request = link.pairing, pairingPending,
      let data = try? JSONEncoder().encode(request) {
      UserDefaults.standard.set(data, forKey: "stoppedPair." + id + "." + link.identifier)
    }
    UserDefaults.standard.removeObject(forKey: "send." + id)
    sendIssue = nil
    status = "Manual export"
  }
  var deviceDisabled: Bool {
    guard let id = autoLink?.identifier else { return false }
    return doc?.administration?.members.contains { $0.id == id && !$0.enabled } == true
  }
  var paired: Bool {
    guard let link = autoLink, !deviceDisabled else { return false }
    return doc?.processingDevices?.contains(link.identifier) == true
  }
  var canPair: Bool {
    guard paired, let link = autoLink else { return false }
    return doc?.pairingAdmins?.contains(link.identifier) == true
  }
  var pairingPending: Bool {
    guard let doc else { return false }
    return autoLink?.pairing?.pending(in: doc) == true
  }
  var syncSummary: String {
    let count = pending
    if indexOnly && indexIssue != nil {
      let issue = sendIssue == nil ? "Refresh paused" : "Sync paused"
      return count > 0 ? "\(issue) · \(count) unconfirmed" : "\(issue) · Retry"
    }
    if sendIssue != nil { return count > 0 ? "Send paused · \(count) unconfirmed" : "Auto-Send paused · Retry" }
    if status.hasPrefix("Offline") { return count > 0 ? "Offline · \(count) pending" : status }
    if pending > 0 { return indexOnly && autoLink == nil ? "\(pending) to export" : "\(pending) awaiting receipt" }
    if !indexOnly { return status }
    if autoLink == nil { return "Read only · Enable Auto-Send" }
    return paired ? "Auto-Send · Paired" : "Auto-Send · Pair device"
  }
  func requestPairing(_ raw: String, library: String) async {
    guard !busy, canPair, !pairingPending, doc?.id == library, let link = autoLink,
      let code = FeedbackLink.Pairing.normalize(raw), code != link.code
    else { error = "Check the library and the other device’s pairing ID."; return }
    busy = true
    defer { busy = false }
    do {
      var saved = link
      saved.pairing = .init(id: UUID().uuidString, code: code, created: Date().timeIntervalSince1970)
      UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: "send." + library)
      unchangedChecks = 0
      try await sendFeedback()
    } catch {
      sendIssue = "Pairing pending · Retry Sync"
      self.error = error.localizedDescription
    }
  }
  func pendingRights(_ row: DeskItem, _ token: String) -> Set<String> {
    var result = Set<String>()
    for event in notes where event.library == doc?.id && event.item == row.id &&
      event.revision == row.revision && event.author == Self.author && event.action == "note" {
      if event.anchor["rightsV1"] == token { result.insert(event.anchor["target"] ?? "all") }
      if event.anchor["rightsV2"] == token, let json = event.anchor["decisions"],
         let batch = try? JSONDecoder().decode([RightsChecklist.Decision].self, from: Data(json.utf8)) {
        result.formUnion(batch.map(\.target))
      }
    }
    return result
  }
  func sentRights(_ row: DeskItem, _ token: String) -> Bool { !pendingRights(row, token).isEmpty }
  func resolveRights(_ row: DeskItem, _ token: String, target: String, operation: String, note: String) throws {
    try resolveRightsBatch(row, token, decisions: [.init(target: target, operation: operation, note: note)])
  }
  func resolveRightsBatch(_ row: DeskItem, _ token: String, decisions: [RightsChecklist.Decision]) throws {
    guard paired, doc?.requests[row.id]?.state == .waiting,
      doc?.items.contains(row) == true,
      let plan = doc?.steps?[row.id]?.assignment?.generation, plan.state == "requested",
      let report = plan.rights, report.token == token, report.valid, !sentRights(row, token),
      report.allowsBatch(decisions)
    else { throw ReviewError("Check your choices and sync for the current rights report.") }
    // One immutable event prevents an interrupted save or sync from splitting the batch.
    if decisions.count == 1, let only = decisions.first, only.operation != "screen" {
      try add(row, action: "note", text: only.note,
              anchor: ["rightsV1":token, "operation":only.operation, "target":only.target])
    } else {
      let data = try JSONEncoder().encode(decisions)
      guard data.count <= 4_000_000 else { throw ReviewError("Shorten the source notes.") }
      try add(row, action: "note", text: "Submitted \(decisions.count) source decisions",
              anchor: ["rightsV2":token, "decisions":String(decoding: data, as: UTF8.self)])
    }
  }
  func sentEstimate(_ row: DeskItem, _ quote: RecordingEstimate) -> Bool {
    notes.contains { $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision
      && $0.action == "note" && $0.anchor["generationV1"] == quote.token }
  }
  func respondToEstimate(_ row: DeskItem, _ quote: RecordingEstimate, limit: Int?) throws {
    let rights = quote.state == "rights"
    guard paired, doc?.requests[row.id]?.state == .waiting,
      let job = doc?.steps?[row.id]?.assignment, let current = job.generation,
      current.token == quote.token, current.state == quote.state, current.credits == quote.credits,
      current.valid(job), job.mobile?.outcome == nil, !sentEstimate(row, quote),
      (rights && limit == nil) || (quote.mayApprove && (limit.map { $0 >= quote.minimum && $0 <= 100_000_000 } ?? true))
    else { throw ReviewError("Check the episode limit or sync for a current estimate.") }
    let action = rights ? "rights" : limit == nil ? "once" : "episode"
    let title = rights ? "Review production rights" : "Authorize generation · estimated \(quote.credits) credits"
    try add(row, action: "note", text: title, anchor: ["generationV1":quote.token, "scope":action,
      "estimate":String(quote.credits), "limit":String(limit ?? 0)])
  }

  func audioEvent(_ row: DeskItem, token: String, confirmation: Bool = false,
                  statusOnly: Bool = false) -> DeskEvent? {
    notes.first { $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision
      && (confirmation || statusOnly || $0.author == Self.author)
      && $0.action == "note" && $0.anchor[confirmation ? "listenerV1" : "audioV1"] == token }
  }
  // A held response and its confirmation share a token, but have separate event IDs and receipts.
  func listenStatus(_ row: DeskItem, offer: AudioDeskOffer) -> String? {
    audioStatus(row, token: offer.token, confirmation: offer.listen && offer.outcome == "held")
  }
  func audioStatus(_ row: DeskItem, token: String, confirmation: Bool = false) -> String? {
    guard let event = audioEvent(row, token: token, confirmation: confirmation, statusOnly: true) else { return nil }
    return transferStatus(event)
  }
  func rightsStatus(_ row: DeskItem, token: String) -> String? {
    guard let event = notes.first(where: {
      $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision &&
      $0.action == "note" && $0.author == Self.author &&
      ($0.anchor["rightsV1"] == token || $0.anchor["rightsV2"] == token)
    }) else { return nil }
    return transferStatus(event)
  }
  private func received(_ event: DeskEvent) -> Bool {
    DeskStore.received(event.id, in: root)
  }
  private func confirmedResult(_ event: DeskEvent, delivered: Bool) -> ApplicationResult.State? {
    guard delivered, event.library == doc?.id, let result = doc?.applications?[event.id],
      let receipt = try? DeskStore.bytes(file("receipt-\(event.id).json")),
      let proof = try? JSONDecoder().decode(DeskStore.Receipt.self, from: receipt),
      proof.event == event.id, proof.sha256 == result.sha256,
      doc?.acknowledgments?[event.id] == result.sha256 else { return nil }
    return result.state
  }

  func transferStatus(_ event: DeskEvent) -> String {
    guard event.library == doc?.id else { return "Reopen the original library to check delivery" }
    let delivered = received(event)
    if delivered, event.action == "reopen", let kind = event.anchor["episodeRedo"],
       let report = doc?.episodeChangesV1?.entries[event.id], let sha = report["sha256"],
       let receipt = try? DeskStore.bytes(file("receipt-\(event.id).json")),
       let proof = try? JSONDecoder().decode(DeskStore.Receipt.self, from: receipt),
       proof.event == event.id, proof.sha256 == sha, doc?.acknowledgments?[event.id] == sha {
      switch (kind, report["state"] ?? "") {
      case ("cast", "sides"): return "Audition sides prepared · waiting for approved samples"
      case ("script", "edited"): return "Line replaced in a private draft · original unchanged"
      case ("script", "annotated"): return "Direction added to a private draft · needs editing"
      case ("scene", "rendering"): return "Rendering private scene preview"
      case ("scene", "rendered"): return "Silent scene preview rendered · original unchanged"
      case (_, "target"): return "Check the exact name, line or scene and send a new request"
      case (_, "held"): return "On hold · production must check access and source files"
      default: break
      }
    }
    if let state = confirmedResult(event, delivered: delivered) {
      switch state {
      case .applied: return "Applied to this revision · reported by the library"
      case .held where event.anchor["recastV1"] != nil:
        return "Recast received · Check My Work for the next round"
      case .held: return "Library reports a hold · check with production"
      case .rejected: return "Library reports rejection · check with production"
      case .superseded: return "Library reports an earlier revision · check My Work"
      case .pending: return "Received · library reports processing pending"
      }
    }
    if delivered { return "Received by production · application status unknown" }
    let link = autoLink
    if link?.delivered?.contains(event.id) == true {
      return link?.direct == true ? "Sent to Google Drive · awaiting receipt" : "Saved to Files · awaiting receipt"
    }
    return "Saved on this device · awaiting receipt"
  }
  // Use only explicit restrictions in the current directory. Matching a title
  // never grants a role. The receiver verifies each signed return independently.
  func restricted(_ item: DeskItem, _ role: String) -> Bool {
    guard let id = autoLink?.identifier, let panel = doc?.administration,
      let member = panel.members.first(where: { $0.id == id }) else { return false }
    return panel.denies(member, role: role, show: item.show, episode: item.episode)
  }
  func decisionRestricted(_ item: DeskItem) -> Bool {
    if item.isCheckpoint { return !canReviewCheckpoint(item) }
    guard let mode = item.decisionMode else { return false }
    if mode == .stage, !item.isEvidence, let devices = doc?.producerStages?[item.id] {
      guard let id = autoLink?.identifier, devices.contains(id) else { return true }
      return !mayDeliver(item)
    }
    return restricted(item, mode == .stage ? "research" : "creative")
  }

  func refused(_ event: DeskEvent) -> Bool {
    let state = confirmedResult(event, delivered: received(event))
    return state == .rejected || state == .superseded
  }
  func expiredAdmin(_ token: String) -> Bool {
    guard let event = notes.last(where: { $0.library == doc?.id && $0.author == Self.author &&
      $0.anchor["adminV1"] == token }) else { return false }
    return refused(event)
  }
  func sentRecovery(_ item: DeskItem, _ token: String) -> Bool {
    notes.contains { $0.library == doc?.id && $0.item == item.id && $0.revision == item.revision &&
      $0.action == "note" && $0.anchor["recoverV1"] == token && !refused($0) }
  }

  // A current mobile assignment or script hold supersedes an older search ticket.
  func currentWork(_ item: DeskItem) -> ProductionWork? {
    guard let work = doc?.productionWork?[item.id] else { return nil }
    if work.isArchive, let job = doc?.steps?[item.id]?.assignment,
       job.mobile != nil || job.scriptHold == true { return nil }
    return work
  }

  // A storyboard decision stays visible while production works on its outcome.
  // An optional follow-up is never a second reviewer assignment.
  func boardHandoff(_ item: DeskItem) -> ExecutionSummary? {
    guard let doc, item.kind == "direction", doc.requests[item.id]?.state == .waiting,
          let work = currentWork(item), work.kind == .scenes, work.reviewCard == nil,
          work.state != .open, work.state != .failed, work.overrunCue == nil, !scriptHeld(item),
          let result = storyboardReview(item), result.received, result.choice != .conflict,
          let step = doc.executionV1?[item.id], step.revision == item.revision, step.phase != .review
    else { return nil }
    if let art = doc.artworkReviews?[item.id] {
      guard result.choice == .pass, art.remaining == 0, !art.conflicted,
            artworkEvent(item, art) == nil else { return nil }
    } else if result.choice == .pass || work.dispatchStage != nil || work.shotStage != nil {
      return nil
    }
    return step
  }

  func boardFollowUp(_ item: DeskItem) -> DeskEvent? {
    guard let key = currentWork(item)?.key else { return nil }
    return workEvent(item, key: key)
  }

  // An informational inspection can have a different deadline from its
  // original ticket. Keep interactive, failed and specialist controls intact.
  func inspectionStep(_ item: DeskItem) -> ExecutionSummary? {
    doc?.inspectionStep(item)
  }

  func productionPhase(_ item: DeskItem, at date: Date) -> DeskActivity.Display {
    if let next = nextStep(for: item, at: date) { return next.lane }
    if let step = boardHandoff(item) {
      if !step.reportsWorker, boardFollowUp(item) != nil { return .sent }
      return step.display(at: date)
    }
    if let art = doc?.artworkReviews?[item.id] {
      if art.conflicted { return .stalled }
      if art.remaining == 0 { return .production }
      if artworkEvent(item, art) != nil { return .sent }
      return artworkAccess(item, art) ? .review : .access
    }
    if let work = currentWork(item) {
      if let id = work.reviewCard, let card = doc?.items.first(where: { $0.id == id }) {
        if notes.contains(where: { $0.library == doc?.id && $0.item == id && $0.revision == card.revision &&
          $0.author == Self.author && $0.action == "decision" && !rejectedDecision($0) }) { return .sent }
        return decisionRestricted(card) ? .access : .review
      }
      if work.state == .queued { return .queued }
      if work.state == .failed || work.overrunCue != nil { return .stalled }
      if let key = work.key, workEvent(item, key: key) != nil { return .sent }
      if work.reviewerAction { return mayDeliver(item) ? .review : .access }
      if work.kind == .scenes, work.state == .prepared || work.state == .overdue,
         work.raised == nil, work.acceptedAt == nil, work.overrunCue == nil,
         storyboardReview(item) == nil, doc?.preview(for: item) != nil {
        return mayDeliver(item) ? .review : .access
      }
      if let step = inspectionStep(item) { return step.display(at: date) }
      if work.raised != nil || work.state == .claimed { return .production }
      return .production
    }
    guard let activity = doc?.activity?[item.id] else { return .unknown }
    let phase: DeskActivity.Display = activity.state == .stalled && doc?.steps?[item.id]?.assignment != nil
      ? .stalled : activity.display(at: date)
    guard phase == .stalled, let step = doc?.steps?[item.id] else { return phase }
    let job = step.assignment
    var submitted = pendingAudio(item) != nil
    if let job, job.mobile == nil {
      submitted = job.remoteRequested != true && (remoteRequest(item, job) != nil ||
        (job.state == .available && requestedAssignment(item, job)))
    }
    if let key = step.key, step.canRequestCheck, requestedCheck(item, key: key) {
      submitted = true
    }
    if let offer = job?.mobile, offer.listen, offer.outcome == "held" {
      submitted = listenStatus(item, offer: offer) != nil
    }
    if let job, let key = job.deliveryKey, step.kind == .listen {
      if deliveryEvent(item, key: key) != nil { return .sent }
      return mayDeliver(item) ? .review : .access
    }
    let audio = paired && !restricted(item, "audio")
    let generation = paired && !restricted(item, "generation")
    if let plan = job?.generation, !audio || job?.mobile?.required.isEmpty == true {
      if plan.mayApprove || plan.state == "rights" { submitted = submitted || sentEstimate(item, plan) }
      if let report = plan.rights { submitted = submitted || sentRights(item, report.token) }
      if let recovery = plan.recovery { submitted = submitted || sentRecovery(item, recovery.token) }
    }
    let lane = step.handoff(paired: audio, submitted: submitted, generationAllowed: generation)
    if lane == .running || lane == .queued {
      return DeskActivity(state: lane == .running ? .running : .queued, since: activity.since,
                          checked: activity.checked).display(at: date)
    }
    return lane
  }

  func pendingAudio(_ row: DeskItem) -> String? {
    guard let offer = doc?.steps?[row.id]?.assignment?.mobile, offer.outcome == nil else { return nil }
    return audioStatus(row, token: offer.token)
  }
  func audioSubmitted(_ row: DeskItem, token: String) -> Bool { audioStatus(row, token: token) != nil }
  // A self-report can accompany an ordinary note without consuming the story
  // questionnaire. The checkbox is transient and never restored from a draft.
  func saveListeningNote(_ row: DeskItem, offer: AudioDeskOffer, text: String, firstTime: Bool) throws {
    let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard paired, doc?.requests[row.id]?.state == .waiting, let step = doc?.steps?[row.id],
      step.kind == .listen, let current = step.assignment?.mobile, current.outcome == nil,
      current.listen, offer.listen, offer.outcome == nil, !audioSubmitted(row, token: offer.token),
      ListenDraft.key(row, current) == ListenDraft.key(row, offer), !note.isEmpty || firstTime
    else { throw ReviewError("Add a note or check the current listening assignment.") }
    let anchor = ["listenNoteV1": offer.token, "mix": offer.sha256, "firstTime": firstTime ? "independent-first-listen" : "no"]
    let label = firstTime ? "Independent first listen reported" : "Listening note"
    let body = note.isEmpty ? label : label + "\n" + note
    guard !notes.contains(where: {
      $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision &&
      $0.author == Self.author && $0.anchor == anchor && $0.text == body
    }) else { throw ReviewError("This response is already saved.") }
    try add(row, action: "note", text: body, anchor: anchor)
  }

  func submitEpisode(_ row: DeskItem, offer: AudioDeskOffer, draft: ListenDraft, confirmed: Bool) throws {
    guard paired, !restricted(row, "audio"), doc?.requests[row.id]?.state == .waiting,
      let step = doc?.steps?[row.id], step.kind == .listen, step.assignment?.episodeReview == "episode-v1",
      let current = step.assignment?.mobile, current.outcome == nil, offer.outcome == nil,
      draft.binding == ListenDraft.key(row, current), draft.binding == ListenDraft.key(row, offer),
      !audioSubmitted(row, token: current.token),
      try ListenDraft.load(root, draft.binding, slot: draft.slot) == draft
    else { throw ReviewError("Sync to check this assignment and any previous submission.") }
    let packet = try EpisodeResponse(draft, offer: current, confirmed: confirmed)
    let body = try JSONEncoder().encode(packet)
    let response = try JSONEncoder().encode(["$episodeV1":String(decoding: body, as: UTF8.self)])
    guard response.count < 64000 else { throw ReviewError("Shorten the feedback before submitting.") }
    try add(row, action: "note", text: "Independent episode review",
      anchor: ["audioV1":current.token, "response":String(decoding: response, as: UTF8.self)])
    // The immutable outbox now owns this response. Never remove another writer's slot.
    let source = ListenDraft.file(root, draft.binding, slot: draft.slot)
    if draft.answers.isEmpty {
      try? FileManager.default.removeItem(at: source)
    } else {
      // Preserve unsent detailed answers privately outside the resume menu.
      let archive = root.appendingPathComponent("archived-" + UUID().uuidString + ".json")
      try? FileManager.default.moveItem(at: source, to: archive)
    }
  }

  func confirmListen(_ row: DeskItem, offer: AudioDeskOffer, original: String,
                     answers: [String:String], fields: [String:String], slot: UUID? = nil) throws {
    let repair = !["3", "?"].contains(answers["score"] ?? "")
    var expected: Set<String> = ["confirmed", "reviewer", "evidence", "frame"]
    if repair { expected.formUnion(["setup", "action", "correction"]) }
    guard Set(fields.keys) == expected, fields.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
      let frame = Int(fields["frame"] ?? ""), (0..<offer.frames).contains(frame) else {
      throw ReviewError("Give your listener ID and a timed example.")
    }
    if repair {
      guard let setup = Int(fields["setup"] ?? ""), (0...frame).contains(setup),
        ["voice", "edit"].contains(fields["action"] ?? "") else { throw ReviewError("Check the suggested repair.") }
    }
    guard paired, doc?.requests[row.id]?.state == .waiting, let step = doc?.steps?[row.id],
      step.kind == .listen, let current = step.assignment?.mobile, current.outcome == offer.outcome,
      (current.outcome == "held" || (current.outcome == nil && original == "fresh" && !audioSubmitted(row, token: offer.token))),
      offer.listen, current.listen, fields["confirmed"] == "complete-first-listen",
      ListenDraft.key(row, current) == ListenDraft.key(row, offer),
      audioEvent(row, token: offer.token, confirmation: true) == nil
    else { throw ReviewError("This listen changed or was confirmed. Sync to check its status.") }
    if original == "fresh" {
      let draft = try ListenDraft.load(root, ListenDraft.key(row, current), slot: slot)
      guard try draft.payload(row, current, forConfirmation: true) == answers else {
        throw ReviewError("Save this listener’s answers before confirming.")
      }
    } else {
      guard let event = audioEvent(row, token: offer.token), event.id == original,
        let raw = event.anchor["response"],
        try JSONDecoder().decode([String:String].self, from: Data(raw.utf8)) == answers
      else { throw ReviewError("Open the original response on its device.") }
    }
    let data = try JSONEncoder().encode(["answers":answers,"fields":fields])
    guard data.count < 64000 else { throw ReviewError("Shorten your example.") }
    if current.outcome == nil {
      let response = try JSONEncoder().encode(["$confirmation": String(decoding: data, as: UTF8.self)])
      guard response.count < 64000 else { throw ReviewError("Shorten the story review.") }
      try add(row, action: "note", text: "Independent story review",
        anchor: ["audioV1":offer.token, "response":String(decoding:response,as:UTF8.self)])
      return
    }
    try add(row, action: "note", text: "Independent listener confirmation",
      anchor: ["listenerV1":offer.token, "original":original, "response":String(decoding:data,as:UTF8.self)])
  }
  func returnAudio(_ row: DeskItem, offer: AudioDeskOffer, fields: [String: String]) throws {
    guard paired, doc?.requests[row.id]?.state == .waiting,
      let current = doc?.steps?[row.id]?.assignment?.mobile, current.token == offer.token,
      current.outcome == nil, ListenDraft.key(row, current) == ListenDraft.key(row, offer),
      !audioSubmitted(row, token: offer.token)
    else { throw ReviewError("This assignment changed or was submitted. Sync to see its status.") }
    if offer.listen {
      let saved = try ListenDraft.load(root, ListenDraft.key(row, offer))
      guard try saved.payload(row, current) == fields else { throw ReviewError("Reopen the saved first listen.") }
    }
    let data = try JSONEncoder().encode(fields)
    guard data.count < 64_000 else { throw ReviewError("Please shorten the feedback.") }
    try add(row, action: "note", text: offer.listen ? "First listen submitted" : "Recording choices submitted",
      anchor: ["audioV1": offer.token, "response": String(decoding: data, as: UTF8.self)])
  }

  func performanceNotes(_ row: DeskItem, _ token: String) -> [DeskEvent] {
    notes.filter { $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision &&
      $0.author == Self.author && $0.action == "note" && $0.anchor["performanceV1"] == token }
  }

  func scriptHeld(_ row: DeskItem) -> Bool {
    guard let doc else { return false }
    if doc.steps?[row.id]?.assignment?.scriptHold == true { return true }
    return notes.contains { event in
      guard event.library == doc.id, event.revision == row.revision, event.action == "note",
        event.author == Self.author, event.anchor["performanceV1"] != nil,
        event.anchor["change"] == "script" else { return false }
      if event.item != row.id {
        guard !row.show.isEmpty, !row.episode.isEmpty,
          let original = doc.items.first(where: { $0.id == event.item }),
          original.show == row.show, original.season == row.season, original.episode == row.episode
        else { return false }
      }
      if let state = confirmedResult(event, delivered: received(event)) {
        return state != .rejected && state != .superseded
      }
      return true
    }
  }

  func sendPerformance(_ row: DeskItem, mark: PerformanceMark, change: PerformanceAction,
                       note: String, attachments: [String]) throws {
    guard paired, doc?.items.contains(row) == true, doc?.requests[row.id]?.state == .waiting,
      let step = doc?.steps?[row.id], let job = step.assignment, job.valid(for: step.kind),
      let offer = job.mobile, mark.valid(offer), !audioSubmitted(row, token: offer.token),
      attachments.count <= 1, attachments.allSatisfy({ $0.hasSuffix(".m4a") && DeskStore.blob($0) })
    else { throw ReviewError("Sync and open the current recording to send feedback.") }
    if let name = attachments.first {
      let url = file(name)
      guard DeskStore.hash(try DeskStore.bytes(url)) + ".m4a" == name,
        let audio = try? AVAudioPlayer(contentsOf: url), audio.duration > 0, audio.prepareToPlay()
      else { throw ReviewError("Record a playable voice note or send text only.") }
    }
    if !offer.listen {
      guard let sha = offer.lines.first(where: { $0.number == mark.cue })?.take,
        let audio = try? AVAudioPlayer(contentsOf: file(sha + ".wav")),
        Double(mark.ms) < audio.duration * 1000 else {
        throw ReviewError("Open this take and mark a moment within the recording.")
      }
    }
    let detail = note.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !detail.isEmpty || !attachments.isEmpty || change == .keep else {
      throw ReviewError("Add a note or voice recording about the change.")
    }
    let text = change.title + " · " + mark.label + (detail.isEmpty ? "" : "\n" + detail)
    let anchor = ["performanceV1": mark.offer, "change": change.rawValue,
                  "cue": String(mark.cue), "ms": String(mark.ms)]
    guard !performanceNotes(row, mark.offer).contains(where: { event in
      guard event.anchor == anchor, event.text == text, event.attachments == attachments else { return false }
      let state = confirmedResult(event, delivered: received(event))
      return state != .rejected && state != .superseded
    }) else { throw ReviewError("This feedback is already saved.") }
    try add(row, action: "note", text: text, anchor: anchor, attachments: attachments)
  }

  func artworkAccess(_ item: DeskItem, _ art: ArtworkReview) -> Bool {
    guard let id = autoLink?.identifier, art.owners.contains(id),
      doc?.artworkReviews?[item.id] == art, doc?.items.contains(item) == true else { return false }
    return mayDeliver(item) && !scriptHeld(item)
  }
  func artworkEvent(_ item: DeskItem, _ art: ArtworkReview) -> DeskEvent? {
    notes.first { event in
      guard event.library == doc?.id, event.item == item.id, event.revision == item.revision,
        event.action == "note", event.author == Self.author, event.anchor["artworkV1"] == art.key,
        let raw = event.anchor["picks"],
        let entries = try? JSONDecoder().decode([[String]].self, from: Data(raw.utf8)) else { return false }
      return art.pending(entries, refused: refused(event))
    }
  }
  func submitArtwork(_ item: DeskItem, _ art: ArtworkReview, picks: [String:String]) throws {
    guard artworkAccess(item, art), artworkEvent(item, art) == nil else {
      throw ReviewError("Sync and check the current assignment and producer access.")
    }
    let keep = picks.values.filter { $0 != "replace" }.count
    try add(item, action: "note", text: "Artwork · Use \(keep) · Replace \(picks.count - keep)",
            anchor: ["artworkV1": art.key, "picks": try art.payload(picks)])
  }

  func workEvent(_ row: DeskItem, key: String) -> DeskEvent? {
    notes.first { $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision &&
      $0.author == Self.author && $0.action == "note" && $0.parent == nil && $0.attachments.isEmpty &&
      $0.anchor == ["productionWorkV1": key] && !refused($0) }
  }
  func requestWork(_ row: DeskItem, key: String, approvingCopy: Bool = false) throws {
    guard doc?.items.contains(row) == true, mayDeliver(row), doc?.requests[row.id]?.state == .waiting,
          let step = currentWork(row), step.key == key,
          doc?.reviewTarget(row) == nil, productionPhase(row, at: Date()) != .repair,
          !(step.isArchive && nextStep(for: row, at: Date()) != nil),
          !(step.kind == .scenes && step.state == .open),
          approvingCopy == (step.kind == .preview && step.state == .open),
          !scriptHeld(row) || step.kind == .script, workEvent(row, key: key) == nil else {
      throw ReviewError("Check the current task and your production access.")
    }
    let message = boardHandoff(row) == nil ? step.button + " · " + (step.isArchive ? step.archiveTitle : step.kind.title)
      : "Follow up with production · Storyboard"
    try add(row, action: "note", text: message,
            anchor: ["productionWorkV1": key])
  }

  func pictureEvent(_ row: DeskItem, key: String) -> DeskEvent? {
    notes.first { $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision &&
      $0.author == Self.author && $0.action == "note" && $0.parent == nil && $0.attachments.isEmpty &&
      $0.anchor == ["pictureDispatchV1": key] }
  }

  func dispatchPicture(_ row: DeskItem, key: String) throws {
    guard mayDeliver(row), !scriptHeld(row), doc?.requests[row.id]?.state == .waiting,
      let job = doc?.pictureDispatch?[row.id], job.actionable, job.key == key,
      pictureEvent(row, key: key) == nil else {
      throw ReviewError("Sync and check the current picture task and your permissions.")
    }
    try add(row, action: "note", text: "Prepare the private storyboard cut and shot list on the production Mac.",
            anchor: ["pictureDispatchV1": key])
  }

  func mayDeliver(_ row: DeskItem) -> Bool {
    guard paired, let id = autoLink?.identifier, let panel = doc?.administration,
      panel.admins.contains(id), let member = panel.members.first(where: { $0.id == id }),
      member.enabled, member.owner else { return false }
    return !restricted(row, "producer") && !restricted(row, "audio")
  }

  func deliveryEvent(_ row: DeskItem, key: String) -> DeskEvent? {
    notes.first { event in
      guard event.library == doc?.id, event.item == row.id, event.revision == row.revision,
        event.author == Self.author, event.action == "note", event.anchor == ["releaseListenV1": key]
      else { return false }
      let state = confirmedResult(event, delivered: received(event))
      return state != .rejected && state != .superseded
    }
  }

  func approveListeningCopy(_ row: DeskItem, key: String) throws {
    guard mayDeliver(row), doc?.requests[row.id]?.state == .waiting,
      let step = doc?.steps?[row.id], step.kind == .listen, let job = step.assignment,
      job.valid(for: .listen), job.deliveryKey == key, deliveryEvent(row, key: key) == nil
    else { throw ReviewError("Sync for the current listening assignment and owner access.") }
    try add(row, action: "note", text: "Approve this first-listen copy for the existing private review library.",
            anchor: ["releaseListenV1": key])
  }

  func remoteRequest(_ row: DeskItem, _ job: DeskAssignment) -> DeskEvent? {
    notes.first { event in
      guard event.library == doc?.id, event.item == row.id, event.revision == row.revision,
        event.author == Self.author, event.action == "note",
        event.anchor == ["remoteReviewV1": job.token] else { return false }
      switch doc?.applications?[event.id]?.state {
      case .rejected, .superseded:
        return confirmedResult(event, delivered: received(event)) == nil
      default: return true
      }
    }
  }

  var canSeeProductionSystem: Bool {
    guard paired, let me = autoLink?.identifier, let panel = doc?.administration,
      panel.admins.contains(me) else { return false }
    let members = panel.members.filter { $0.id == me }
    return members.count == 1 && members[0].owner && members[0].enabled
  }

  var canRecoverProduction: Bool {
    guard paired, let me = autoLink?.identifier, let doc, !doc.items.isEmpty,
      doc.processingDevices?.contains(me) == true, let panel = doc.administration,
      panel.admins.contains(me), panel.members.contains(where: { $0.id == me && $0.owner && $0.enabled })
    else { return false }
    return doc.productionRecovery?.valid == true
  }

  func recoveryPending(_ token: String) -> Bool {
    notes.contains { $0.library == doc?.id && $0.action == "note" && $0.anchor == ["deskRecoveryV1": token] }
  }

  func requestRecovery(_ token: String) throws {
    guard canRecoverProduction, doc?.productionRecovery?.token == token, !recoveryPending(token),
      let row = doc?.items.first else { throw ReviewError("Sync to check owner access and the last request.") }
    try add(row, action: "note", text: "Check production and retry local status once",
            anchor: ["deskRecoveryV1": token])
  }

  func requestRemoteReview(_ row: DeskItem, token: String) throws {
    guard paired, doc?.requests[row.id]?.state == .waiting,
      doc?.activity?[row.id]?.state == .stalled,
      let step = doc?.steps?[row.id], let job = step.assignment, job.token == token,
      job.valid(for: step.kind), job.mobile == nil, job.remoteRequested != true,
      remoteRequest(row, job) == nil
    else { throw ReviewError("Sync to check this remote review request.") }
    try add(row, action: "note", text: step.kind == .listen
      ? "Request remote review for an independent first listen in the app."
      : "Request remote review of the recording candidates in the app.",
      anchor: ["remoteReviewV1": token])
  }

  func requestedAssignment(_ row: DeskItem, _ assignment: DeskAssignment) -> Bool {
    notes.contains { $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision &&
      $0.author == Self.author && $0.action == "note" && $0.anchor == ["assignmentV1": assignment.token] }
  }

  func createAssignment(_ row: DeskItem, token: String) throws {
    guard paired, doc?.requests[row.id]?.state == .waiting,
      doc?.activity?[row.id]?.state == .stalled,
      let step = doc?.steps?[row.id], let job = step.assignment, job.state == .available,
      job.token == token, job.valid(for: step.kind), !requestedAssignment(row, job)
    else { throw ReviewError("Sync to see the current assignment.") }
    try add(row, action: "note", text: step.kind == .listen
      ? "Prepare a private first listen on the Mac" : "Prepare a recording playback list on the Mac",
      anchor: ["assignmentV1": token])
  }

  func requestedCheck(_ row: DeskItem, key: String) -> Bool {
    notes.contains { $0.library == doc?.id && $0.item == row.id && $0.revision == row.revision &&
      $0.author == Self.author && $0.action == "note" && $0.anchor == ["recheckV1": key] }
  }
  func recheck(_ row: DeskItem, key: String) throws {
    guard paired, doc?.requests[row.id]?.state == .waiting,
      doc?.activity?[row.id]?.state == .stalled, let step = doc?.steps?[row.id],
      step.canRequestCheck, step.key == key,
      !requestedCheck(row, key: key) else { throw ReviewError("Sync to check this request.") }
    try add(row, action: "note", text: "Recheck this edition and prepare the next handoff",
      anchor: ["recheckV1": key])
  }
  func productionRequest(_ row: DeskItem, key: String) -> DeskEvent? {
    notes.first { $0.matchesPriority(key, library: doc?.id, row: row, author: Self.author) }
  }
  func hasFollowUp(_ row: DeskItem, key: String) -> Bool {
    productionRequest(row, key: key) != nil
  }
  func prioritize(_ row: DeskItem, key: String) throws {
    guard paired, doc?.requests[row.id]?.state == .waiting, doc?.followUps?[row.id] == key,
      !hasFollowUp(row, key: key) else { throw ReviewError("Sync to check this request.") }
    let job = doc?.steps?[row.id]?.assignment
    let text = job?.remoteRequested == true
      ? "Please prioritize this review request and check what is missing for private playback. No spending or sharing approval."
      : "Please prioritize this production blocker and identify the next action."
    try add(row, action: "note", text: text, anchor: ["priorityV1": key])
  }
  func sendFeedback(to selected: URL? = nil, enrollDrive: Bool = false) async throws {
    guard indexOnly, let d = doc else { return }
    let link = autoLink
    guard selected != nil || link != nil || enrollDrive else { return }
    let transfer = BackgroundTransfer.hold("Return feedback")
    defer { transfer.finish() }
    let generation = sendingGeneration
    let dir = root, author = Self.author
    var saved = try await retryProvider {
      try Task.checkCancellation()
      guard generation == sendingGeneration, doc?.id == d.id, indexOnly else {
        throw CancellationError()
      }
      #if REVIEW_SMOKE && targetEnvironment(simulator)
      if simulateSendInterruptions > 0 {
        simulateSendInterruptions -= 1
        throw NSError(domain: NSCocoaErrorDomain, code: 4099)
      }
      #endif
      if usesDrive && selected == nil {
        let binding = try DriveLibrary.load(d.id)
        if binding.replyID != nil {
          return try await binding.send(d, root: dir, author: author, link: link, selecting: enrollDrive,
                                        remember: { try $0.save(d.id) }) { [weak self] expected in
            let active = try DriveLibrary.load(d.id)
            guard let self, self.sendingGeneration == generation, self.doc?.id == d.id,
              self.usesDrive, !self.deviceDisabled, active.writable, active.replyID == expected.replyID,
              active.replyName == expected.replyName, active.replySlot == expected.replySlot,
              active.drive.folder == binding.drive.folder, active.drive.refresh == binding.drive.refresh
            else { throw CancellationError() }
          }
        }
        if link?.bookmark.isEmpty == true { throw ReviewError("Reconnect your feedback file to resume Auto-Send.") }
      }
      return try await Task.detached {
        try FeedbackLink.send(d, from: dir, author: author, selecting: selected, link: selected == nil ? link : nil)
      }.value
    }
    guard generation == sendingGeneration, doc?.id == d.id, indexOnly else { return }
    let stopped = "stoppedPair." + d.id + "." + saved.identifier
    if selected != nil, let data = UserDefaults.standard.data(forKey: stopped),
      var request = try? JSONDecoder().decode(FeedbackLink.Pairing.self, from: data) {
      // Keep status visible without replaying a stopped authorization.
      request.result = "stopped"
      saved.pairing = request.reconciled(in: d)
    }
    UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: "send." + d.id)
    UserDefaults.standard.removeObject(forKey: stopped)
    sendIssue = nil
    status = "Feedback file checked"
  }
  func connectFeedback(_ url: URL) async {
    if usesDrive, let id = doc?.id, (try? DriveLibrary.load(id).replyID) != nil {
      error = "Reconnect Google Drive to change the return file."
      return
    }
    guard !busy else { return }
    guard !pairingPending else {
      error = "Sync the current pairing request or wait for it to expire before changing files."
      return
    }
    unchangedChecks = 0
    busy = true
    defer { busy = false }
    do { try await sendFeedback(to: url) }
    catch {
      self.error = "Choose your writable device feedback file in the same review folder. Your pending feedback is safe. " + error.localizedDescription
    }
  }
}

// Editorial clips are independent of the completed first listen and any final release.
extension DeskItem {
  var soundNotes: Bool {
    kind == "audio" && blocks.first?.id == "soundNotesV1" && refs.count == 1 &&
      decisionMode == nil && (questions ?? []).isEmpty && (1...12).contains(media.count) &&
      blocks.count == media.count && Set(media.map(\.file)).count == media.count &&
      media.allSatisfy { DeskStore.blob($0.file) && $0.file.hasSuffix(".wav") }
  }
}

extension DeskManifest {
  func soundReview(for parent: DeskItem) -> DeskItem? {
    let states = requests
    guard parent.kind == "direction", items.contains(parent), states[parent.id]?.state == .waiting,
      steps?[parent.id]?.kind == .inspect else { return nil }
    let linked = items.filter {
      $0.soundNotes && $0.refs == [parent.id] && $0.revision == parent.revision &&
        $0.show == parent.show && $0.season == parent.season && $0.episode == parent.episode &&
        states[$0.id]?.state == .action
    }
    return linked.count == 1 ? linked.first : nil
  }
}

struct SoundChoices: Codable, Equatable {
  enum Choice: String, Codable { case keep, change }
  var picks: [String:Choice] = [:]
  var note = ""

  func ready(_ item: DeskItem) -> Bool {
    item.soundNotes && Set(picks.keys) == Set(item.media.map(\.file)) && note.utf8.count <= 8000
  }
  func save(_ url: URL) throws {
    try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtection])
  }
  static func load(_ url: URL) throws -> Self {
    guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
    return try JSONDecoder().decode(Self.self, from: DeskStore.bytes(url))
  }
}

extension ProductionDesk {
  func canReviewSound(_ form: DeskItem) -> Bool {
    guard paired, let parent = doc?.items.first(where: { $0.id == form.refs.first }) else { return false }
    return !restricted(form, "audio") && !restricted(parent, "audio")
  }
  func soundEvent(_ form: DeskItem) -> DeskEvent? {
    guard canReviewSound(form) else { return nil }
    return notes.first { $0.library == doc?.id && $0.item == form.id && $0.revision == form.revision &&
      $0.action == "note" && $0.anchor["soundNotesV1"] == form.id &&
      $0.author == Self.author && $0.anchor["device"] == autoLink?.identifier }
  }
  func soundDraft(_ form: DeskItem) -> URL {
    let scope = [doc?.id ?? "", Self.author, autoLink?.identifier ?? "", form.id, String(form.revision)] +
      form.media.map(\.file)
    return file("sound-" + DeskStore.hash(Data(scope.joined(separator: "/").utf8)) + ".json")
  }
  func currentSoundReview(_ form: DeskItem) -> Bool {
    guard let doc, let parent = doc.items.first(where: { $0.id == form.refs.first }) else { return false }
    return doc.soundReview(for: parent) == form
  }
  func submitSound(_ form: DeskItem, _ draft: SoundChoices) throws {
    guard canReviewSound(form), let device = autoLink?.identifier, currentSoundReview(form), soundEvent(form) == nil,
      draft.ready(form), try SoundChoices.load(soundDraft(form)) == draft
    else { throw ReviewError("Check your answers and sync for the current sound review.") }
    let summary = form.media.map { ($0.label + " · ") + (draft.picks[$0.file] == .keep ? "Keep as is" : "Request changes") }
    let text = (summary + [draft.note]).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    let packet = try JSONEncoder().encode(draft)
    try add(form, action: "note", text: text,
      anchor: ["soundNotesV1": form.id, "device": device, "response": String(decoding: packet, as: UTF8.self)])
    // The immutable event takes precedence over any draft left by an interrupted cleanup.
    try? FileManager.default.removeItem(at: soundDraft(form))
  }
}


extension ProductionWork.Motion {
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: PictureDispatch.Field.self)
    guard Set(fields.allKeys.map(\.stringValue)) == ["shots", "briefs", "references", "prompts", "clips"] else {
      throw ReviewError("Invalid shot preparation fields.")
    }
    let data = try decoder.container(keyedBy: CodingKeys.self)
    self.init(shots: try data.decode(Int.self, forKey: .shots),
              briefs: try data.decode(Int.self, forKey: .briefs),
              references: try data.decode(Int.self, forKey: .references),
              prompts: try data.decode(Int.self, forKey: .prompts),
              clips: try data.decode(Int.self, forKey: .clips))
  }
}
