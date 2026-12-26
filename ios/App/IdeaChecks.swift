#if REVIEW_SMOKE && targetEnvironment(simulator)
import Foundation
import UniformTypeIdentifiers

@MainActor enum IdeaChecks {
  static func run(_ step: String) async {
    let docs = URL.documentsDirectory
    let result = docs.appendingPathComponent(step + ".txt")
    let store = IdeaStore()
    var stage = "text"
    do {
      if step == "create" {
        let incoming = CaptureBatch.incoming ?? store.queue
        let batch = try CaptureBatch(incoming, origin: "iOS Share")
        try await CaptureBatch.copy(NSItemProvider(object: "A cloud with a secret" as NSString),
                                    into: batch, note: "A question")
        stage = "file"
        let link = URL(string: "https://developer.apple.com/")!
        try await CaptureBatch.copy(NSItemProvider(object: link as NSURL), into: batch, note: "Research")
        let file = docs.appendingPathComponent("sky.png")
        try Data([137,80,78,71,13,10,26,10]).write(to: file)
        let provider = NSItemProvider()
        provider.suggestedName = "sky.png"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) { callback in
          callback(file, false, nil)
          return nil
        }
        try await CaptureBatch.copy(provider, into: batch, note: "Palette")
        stage = "batch"
        try store.receive(incoming)
        guard store.inbox.isEmpty else { throw IdeaFailure.invalid }
        try batch.commit()
        try store.receive(incoming)
        try store.receive(incoming)
        guard store.inbox.count == 3, store.inbox[0].note.contains("A question"),
              store.inbox[1].note.hasPrefix(link.absoluteString),
              let ref = store.inbox.last, let url = ref.url(in: store.files),
              try Data(contentsOf: url) == Data(contentsOf: file)
        else { throw IdeaFailure.missing }
        stage = "idea"
        let idea = StoryIdea(title: "The last cloud", premise: "Can weather keep a secret?",
                             scope: .episode, show: "Sky", season: "One", refs: [ref.id])
        try store.put(idea)
        try store.put(StoryIdea(title: "A second use", refs: [ref.id]))
        guard store.inbox.count == 2 else { throw IdeaFailure.invalid }
        do { try store.remove(ref); throw IdeaFailure.invalid } catch IdeaFailure.locked {}
        do { try store.move(idea, to: .production); throw IdeaFailure.invalid } catch IdeaFailure.locked {}
        stage = "export"
        var edited = idea
        edited.entries = [.init(kind: "Previous brief", text: "Private history")]
        let privateRequest = try store.exchange(edited, include: [])
        guard privateRequest.discussion.isEmpty else { throw IdeaFailure.invalid }
        let voiceRoot = docs.appendingPathComponent("VoiceRetry")
        let voiceStore = IdeaStore(root: voiceRoot)
        let memo = try voiceStore.voiceDestination()
        try Data("synthetic memo".utf8).write(to: memo)
        let recovered = IdeaStore(root: voiceRoot)
        try recovered.recoverVoice()
        guard recovered.inbox.count == 1, !FileManager.default.fileExists(atPath: memo.path)
        else { throw IdeaFailure.invalid }
        guard privateRequest.references.isEmpty else { throw IdeaFailure.invalid }
        let packet = try store.exchange(idea, include: [ref.id])
        try await export(packet, store, idea, "Discuss.zip")
      } else if step == "reply" {
        let bytes = try Data(contentsOf: docs.appendingPathComponent("Reply.json"))
        let wrong = try JSONDecoder().decode(IdeaReply.self, from: bytes)
        let stale = IdeaReply(format: wrong.format, request: UUID(), idea: wrong.idea,
                              revision: wrong.revision, text: "Changed")
        do { try store.reply(JSONEncoder().encode(stale)); throw IdeaFailure.invalid } catch IdeaFailure.stale {}
        let pending = store.requestURL(wrong.request)
        guard FileManager.default.fileExists(atPath: pending.path) else { throw IdeaFailure.missing }
        try store.reply(bytes)
        guard !FileManager.default.fileExists(atPath: pending.path) else { throw IdeaFailure.invalid }
        do { try store.reply(bytes); throw IdeaFailure.invalid } catch IdeaFailure.stale {}
        guard let idea = store.data.ideas.first(where: { $0.needsReply }), idea.phase == .captured else {
          throw IdeaFailure.invalid
        }
        try store.comment(idea, "Try the first option.")
        for phase in [StoryIdea.Phase.exploring,.proposed,.approved] {
          guard let current = store.data.ideas.first(where: { $0.id == idea.id }) else { throw IdeaFailure.invalid }
          try store.move(current, to: phase)
        }
        guard let revised = store.data.ideas.first(where: { $0.id == idea.id }) else { throw IdeaFailure.invalid }
        try await export(store.exchange(revised, include: [], history: true), store, revised, "Develop.zip")
      } else {
        guard store.data.ideas.count == 2, store.data.assets.count == 3,
          store.data.ideas.last?.phase == .approved, store.data.ideas.last?.entries.count == 5
        else { throw IdeaFailure.invalid }
      }
      try "PASS".write(to: result, atomically: true, encoding: .utf8)
    } catch {
      try? ("FAIL " + stage + " " + String(describing: error)).write(to: result, atomically: true, encoding: .utf8)
    }
  }
  static func export(_ packet: IdeaExchange, _ store: IdeaStore, _ idea: StoryIdea, _ name: String) async throws {
    let files = store.files
    let url = try await Task.detached { try IdeaHandoff.package(packet, files: files) }.value
    try store.prepared(packet, for: idea, zip: url)
    try FileManager.default.copyItem(at: store.requestURL(packet.request), to: URL.documentsDirectory.appendingPathComponent(name))
  }
}
#endif
