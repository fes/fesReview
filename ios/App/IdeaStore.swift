import Foundation
import Combine

struct StoryIdea: Codable, Identifiable, Equatable {
  enum Scope: String, Codable, CaseIterable { case show = "Show", season = "Season", episode = "Episode" }
  enum Phase: String, Codable, CaseIterable {
    case captured = "Captured", exploring = "Exploring", proposed = "Proposed"
    case approved = "Approved for development", development = "In development"
    case production = "In production", parked = "Parked", rejected = "Rejected"
  }
  struct Entry: Codable, Identifiable, Equatable {
    var id = UUID()
    var time = Date()
    let kind: String
    let text: String
  }
  var id = UUID()
  var title = ""
  var premise = ""
  var scope = Scope.show
  var show = ""
  var season = ""
  var refs: [UUID] = []
  var phase = Phase.captured
  var entries: [Entry] = []
  var revision = 1
  var request: UUID?
  var included: [UUID]?
  var sharedHistory: Bool?
  var needsReply = false

  var next: [Phase] {
    switch phase {
    case .captured: return [.exploring,.proposed,.parked,.rejected]
    case .exploring: return [.proposed,.parked,.rejected]
    case .proposed: return [.approved,.exploring,.parked,.rejected]
    case .approved: return [.development,.exploring,.parked]
    case .development: return [.production,.exploring,.parked]
    case .production, .parked, .rejected: return [.exploring]
    }
  }
  var editable: Bool { phase == .captured || phase == .exploring }
  var valid: Bool {
    !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
      (scope == .show || !show.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) &&
      title.utf8.count <= 512 && premise.utf8.count <= 32_768 &&
      show.utf8.count <= 512 && season.utf8.count <= 128
  }
}

struct IdeaExchange: Codable {
  struct Reference: Codable {
    let id: UUID
    let name, note, origin: String
    let created: Date
    let file: String?
  }
  let format: String
  let request: UUID
  let idea: UUID
  let revision: Int
  let purpose, title, premise, scope, show, season: String
  let discussion: [StoryIdea.Entry]
  let references: [Reference]
}

struct IdeaReply: Codable {
  let format: String
  let request, idea: UUID
  let revision: Int
  let text: String
}

@MainActor final class IdeaStore: ObservableObject {
  struct Library: Codable {
    var assets: [Capture] = []
    var ideas: [StoryIdea] = []
    var filed: Set<UUID> = []
  }
  @Published private(set) var data = Library()
  @Published var problem: String?
  private let fm = FileManager.default
  let root: URL
  var queue: URL { root.appendingPathComponent("Pending") }
  var files: URL { root.appendingPathComponent("Files") }
  private var index: URL { root.appendingPathComponent("ideas.json") }
  var inbox: [Capture] { data.assets.filter { !data.filed.contains($0.id) } }
  private var ready = false

  func requestURL(_ request: UUID) -> URL {
    root.appendingPathComponent("Idea-" + request.uuidString + ".zip")
  }

  init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("Ideas")) {
    self.root = root
    do {
      try fm.createDirectory(at: files, withIntermediateDirectories: true)
      if fm.fileExists(atPath: index.path) {
        data = try JSONDecoder().decode(Library.self, from: Data(contentsOf: index))
      }
      ready = true
      attempt { try recoverVoice() }
    } catch { problem = "Couldn’t read saved ideas. Your library has been preserved." }
  }

  func attempt(_ action: () throws -> Void) {
    do { try action() } catch { problem = error.localizedDescription }
  }

  private func save(_ edit: (inout Library) throws -> Void) throws {
    guard ready else { throw IdeaFailure.storage }
    var copy = data
    try edit(&copy)
    let prior = Set(data.ideas.compactMap(\.request))
    try JSONEncoder().encode(copy).write(to: index, options: .atomic)
    data = copy
    for closed in prior.subtracting(copy.ideas.compactMap(\.request)) {
      try? fm.removeItem(at: requestURL(closed))
    }
  }

  func receive(_ source: URL) throws {
    guard ready, fm.fileExists(atPath: source.path) else { return }
    var failure: Error?
    for batch in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
      where UUID(uuidString: batch.lastPathComponent) != nil {
      do {
        let raw = try Data(contentsOf: batch.appendingPathComponent("capture.json"))
        let items = try JSONDecoder().decode([Capture].self, from: raw)
        guard (1...20).contains(items.count), Set(items.map(\.id)).count == items.count else {
          throw IdeaFailure.invalid
        }
        let fresh = items.filter { !data.assets.contains($0) }
        for item in fresh {
          guard !data.assets.contains(where: { $0.id == item.id }) else { throw IdeaFailure.invalid }
          guard item.file != nil else { continue }
          guard let file = item.url(in: batch), let dest = item.url(in: files) else {
            throw IdeaFailure.missing
          }
          // A failed import may have moved some files before the index commit.
          if !fm.fileExists(atPath: dest.path) {
            guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
            else { throw IdeaFailure.invalid }
            try fm.moveItem(at: file, to: dest)
          }
        }
        if !fresh.isEmpty { try save { $0.assets.insert(contentsOf: fresh, at: 0) } }
        try fm.removeItem(at: batch)
      } catch { failure = error }
    }
    if let failure { throw failure }
  }

  func refresh() {
    attempt { try receive(queue) }
    if let incoming = CaptureBatch.incoming { attempt { try receive(incoming) } }
  }
  var voiceFolder: URL { root.appendingPathComponent("Voice", isDirectory: true) }
  func voiceDestination() throws -> URL {
    try fm.createDirectory(at: voiceFolder, withIntermediateDirectories: true)
    return voiceFolder.appendingPathComponent(UUID().uuidString + ".m4a")
  }

  // A stopped recording stays private and retryable even if the index write fails.
  func recoverVoice() throws {
    guard fm.fileExists(atPath: voiceFolder.path) else { return }
    for url in try fm.contentsOfDirectory(at: voiceFolder, includingPropertiesForKeys: nil)
      where url.pathExtension == "m4a" {
      guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
      let info = try url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .isRegularFileKey])
      guard info.isRegularFile == true, (info.fileSize ?? 0) > 0 else { continue }
      let time = info.creationDate ?? Date()
      let item = Capture(id: id, name: "Voice memo · " + time.formatted(), note: "",
                         origin: "Microphone", created: time, file: url.lastPathComponent)
      let target = files.appendingPathComponent(url.lastPathComponent)
      if !fm.fileExists(atPath: target.path) { try fm.linkItem(at: url, to: target) }
      if !data.assets.contains(where: { $0.id == id }) { try save { $0.assets.insert(item, at: 0) } }
      try fm.removeItem(at: url)
    }
  }

  func capture(_ text: String) throws {
    let batch = try CaptureBatch(queue, origin: "Typed note")
    try batch.add(note: text)
    try batch.commit()
    try receive(queue)
  }
  func file(_ item: Capture, filed: Bool) throws {
    try save { library in
      if filed { library.filed.insert(item.id) } else { library.filed.remove(item.id) }
    }
  }
  func remove(_ item: Capture) throws {
    guard !data.ideas.contains(where: { $0.refs.contains(item.id) }) else { throw IdeaFailure.locked }
    try save { $0.assets.removeAll { $0.id == item.id }; $0.filed.remove(item.id) }
    if let url = item.url(in: files) { try fm.removeItem(at: url) }
  }
  func put(_ idea: StoryIdea) throws {
    guard idea.valid, Set(idea.refs).isSubset(of: Set(data.assets.map(\.id))) else { throw IdeaFailure.invalid }
    try save { library in
      var revised = idea
      if let i = library.ideas.firstIndex(where: { $0.id == idea.id }) {
        let old = library.ideas[i]
        guard old.editable, old.revision == idea.revision else { throw IdeaFailure.locked }
        revised = old
        revised.entries.append(.init(kind: "Previous brief", text: old.title + "\n" + old.premise))
        revised.title = idea.title
        revised.premise = idea.premise
        revised.scope = idea.scope
        revised.show = idea.show
        revised.season = idea.season
        revised.refs = idea.refs
        revised.revision += 1
        revised.request = nil
        library.ideas[i] = revised
      } else {
        guard idea.phase == .captured else { throw IdeaFailure.invalid }
        library.ideas.insert(idea, at: 0)
      }
      library.filed.formUnion(idea.refs)
    }
  }

  private func change(_ idea: StoryIdea, _ body: (inout StoryIdea) throws -> Void) throws {
    try save { library in
      guard let i = library.ideas.firstIndex(of: idea) else { throw IdeaFailure.stale }
      try body(&library.ideas[i])
    }
  }
  func move(_ idea: StoryIdea, to phase: StoryIdea.Phase) throws {
    guard idea.next.contains(phase) else { throw IdeaFailure.locked }
    try change(idea) {
      $0.phase = phase
      $0.entries.append(.init(kind: "Status", text: phase.rawValue))
      $0.revision += 1
      $0.request = nil
      $0.needsReply = false
    }
  }
  func comment(_ idea: StoryIdea, _ text: String) throws {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 32_768
    else { throw IdeaFailure.invalid }
    try change(idea) {
      $0.entries.append(.init(kind: "You", text: text))
      $0.revision += 1
      $0.request = nil
      $0.needsReply = false
    }
  }
  func exchange(_ idea: StoryIdea, include: Set<UUID>, history: Bool = false) throws -> IdeaExchange {
    guard [.captured,.exploring,.proposed,.approved,.development].contains(idea.phase),
      include.isSubset(of: Set(idea.refs)) else { throw IdeaFailure.locked }
    let refs = data.assets.filter { include.contains($0.id) }.map {
      IdeaExchange.Reference(id: $0.id, name: $0.name, note: $0.note, origin: $0.origin,
                             created: $0.created, file: $0.file)
    }
    let develop = idea.phase == .approved || idea.phase == .development
    return IdeaExchange(format: "idea-request-v1", request: UUID(), idea: idea.id,
      revision: idea.revision, purpose: develop ? "develop" : "discuss", title: idea.title,
      premise: idea.premise, scope: idea.scope.rawValue, show: idea.show, season: idea.season,
      discussion: history ? idea.entries : [], references: refs)
  }
  func prepared(_ exchange: IdeaExchange, for idea: StoryIdea, zip: URL) throws {
    guard exchange.idea == idea.id, exchange.revision == idea.revision else { throw IdeaFailure.stale }
    let saved = requestURL(exchange.request)
    try fm.moveItem(at: zip, to: saved)
    do {
      try change(idea) {
        $0.request = exchange.request
        $0.sharedHistory = !exchange.discussion.isEmpty
        $0.included = exchange.references.map(\.id)
      }
    } catch {
      try? fm.removeItem(at: saved)
      throw error
    }
  }

  func closeRequest(_ idea: StoryIdea) throws {
    try change(idea) {
      $0.request = nil
      $0.included = nil
      $0.revision += 1
    }
  }
  func reply(_ bytes: Data) throws {
    guard bytes.count <= 256_000,
      let reply = try? JSONDecoder().decode(IdeaReply.self, from: bytes), reply.format == "idea-reply-v1",
      let idea = data.ideas.first(where: { $0.id == reply.idea }), idea.request == reply.request,
      idea.revision == reply.revision, !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      reply.text.utf8.count <= 32_768 else { throw IdeaFailure.stale }
    try change(idea) {
      $0.entries.append(.init(kind: "Imported reply", text: reply.text))
      $0.needsReply = true
      $0.request = nil
      $0.revision += 1
    }
  }
}
