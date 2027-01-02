import SwiftUI

// Optional display data must never invalidate a library or convey authority.
struct EpisodePhaseReport: Codable {
  let entries: [String:[String:String]]
  init(from decoder: Decoder) throws {
    entries = (try? decoder.singleValueContainer().decode([String:[String:String]].self)) ?? [:]
  }
  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(entries)
  }
}

// A snapshot can report several simultaneous assignments. Only report facts for
// current items. The order is a reading guide, never proof that earlier work passed.
enum EpisodePhase: String, CaseIterable {
  case script = "Script"
  case casting = "Casting"
  case audio = "Recording and mix"
  case board = "Storyboard assembly"
  case scenes = "Scenes"
  case review = "Review and private handoff"

  static func phase(_ item: DeskItem, in doc: DeskManifest) -> Self {
    if let form = DeskCheckpoint(item) {
      switch form.kind {
      case .cast: return .casting
      case .mix: return .audio
      case .reading: return .script
      case .cuts: return .scenes
      case .exception: return .review
      }
    }
    if let work = doc.productionWork?[item.id] {
      switch work.kind {
      case .script: return .script
      case .casting: return .casting
      case .archive, .mix: return .audio
      case .preview: return .board
      case .scenes: return .scenes
      case .changes, .conflict, .verification: return .review
      case .inspect:
        if [.editorial, .revision].contains(work.dispatchStage) { return .script }
      }
    }
    switch doc.steps?[item.id]?.kind {
    case .research: return .script
    case .recordings, .listen: return .audio
    default: break
    }
    if item.decisionMode == .stage, item.questions?.map(\.id) == ["editorial"] { return .script }
    if item.soundNotes || item.kind == "audio" { return .audio }
    if item.kind == "casting" { return .casting }
    if item.kind == "story" || item.isEvidence || item.decisionMode == .draft { return .script }
    if item.kind == "direction", item.decisionMode == nil,
       doc.episodePhasesV1?.entries[item.id]?["revision"] == String(item.revision),
       let state = doc.episodePhasesV1?.entries[item.id]?["script"], state != "complete" { return .script }
    if doc.artworkReviews?[item.id] != nil || item.kind == "asset" { return .scenes }
    return .review
  }

  struct Status {
    var lanes = [DeskActivity.Display]()
    var complete = false
    var report: String?
    var verified: Bool { lanes.isEmpty && (complete || report == "complete") }
    var label: String {
      if lanes.isEmpty {
        if verified { return "Complete" }
        switch report {
        case "selected": return "Voices selected"
        case "decision": return "Waiting for human review"
        case "blocked": return "Blocked"
        case "waiting": return "Waiting on prerequisites"
        case "ready": return "Ready for production"
        default: return "Not reported"
        }
      }
      var labels = [String]()
      for lane in lanes {
        let text: String
        switch lane {
        case .review: text = "Waiting for human review"
        case .research, .listener: text = lane.rawValue
        case .running: text = "Working"
        case .production: text = "Waiting on production"
        default: text = lane.rawValue
        }
        if !labels.contains(text) { labels.append(text) }
      }
      return labels.joined(separator: " · ")
    }
    var icon: String {
      switch DeskOverview.waitingLane(lanes) {
      case .review, .research, .listener: "person.crop.circle"
      case .stale, .repair, .stalled, .access: "exclamationmark.triangle"
      case .queued: "clock"
      case .running, .checking: "gearshape.2"
      case nil:
        if verified { "checkmark.circle.fill" }
        else if report == "selected" { "person.2.fill" }
        else if report == "decision" { "person.crop.circle" }
        else if report == "blocked" { "exclamationmark.triangle" }
        else { report == nil ? "circle.dashed" : "hourglass" }
      default: "hourglass"
      }
    }
  }

  @MainActor static func snapshot(_ episode: DeskEpisode, doc: DeskManifest, desk: ProductionDesk,
                                  due: Set<String>, at date: Date) -> [Self: Status] {
    var result = [Self: Status]()
    let requests = doc.requests
    let reports = episode.current.compactMap { item -> [String:String]? in
      guard item.kind == "direction", !item.isCheckpoint, !item.isEvidence, item.decisionMode == nil,
            let report = doc.episodePhasesV1?.entries[item.id],
            report["revision"] == String(item.revision) else { return nil }
      return report
    }
    if reports.count == 1, let report = reports.first {
      for (phase, key) in [(Self.script, "script"), (.casting, "casting"), (.audio, "audio"),
                           (.scenes, "scenes"), (.review, "review")] {
        let known = phase == .casting ? ["selected", "waiting"] : ["complete", "decision", "blocked", "ready", "waiting"]
        if let state = report[key], known.contains(state) {
          result[phase, default: Status()].report = state
        }
      }
    }
    for item in episode.current {
      if let board = doc.pictureDispatch?[item.id] {
        switch board.state {
        case .complete: result[.board, default: Status()].complete = true
        case .queued: result[.board, default: Status()].lanes.append(.queued)
        case .ready, .failed:
          let lane: DeskActivity.Display
          if desk.pictureEvent(item, key: board.key) != nil { lane = .sent }
          else if desk.scriptHeld(item) { lane = .stalled }
          else if !desk.mayDeliver(item) { lane = .access }
          else { lane = board.state == .failed ? .stalled : .review }
          result[.board, default: Status()].lanes.append(lane)
        }
      }
      var target = item
      let lane: DeskActivity.Display
      switch requests[item.id]?.state {
      case .action:
        lane = due.contains(item.id) ? (desk.decisionRestricted(item) ? .access : .review) : .sent
      case .waiting:
        if let next = desk.nextStep(for: item, at: date) {
          lane = next.lane
          target = next.target ?? item
        } else { lane = desk.productionPhase(item, at: date) }
      default: continue
      }
      let phase = phase(target, in: doc)
      if lane == .unknown, doc.productionWork?[item.id] == nil, result[phase]?.report != nil { continue }
      if phase == .board && doc.pictureDispatch?[item.id] != nil { continue }
      result[phase, default: Status()].lanes.append(lane)
    }
    return result
  }
}

// A reopen event is feedback for production, never a ballot, an order or a grant.
enum EpisodeRedo: String, CaseIterable, Identifiable {
  case cast, script, scene
  var id: String { rawValue }
  var label: String {
    switch self {
    case .cast: "Recast characters"
    case .script: "Adjust script"
    case .scene: "Re-render a scene"
    }
  }

  func request(targets: [String], note: String) throws -> (text: String, anchor: [String:String]) {
    let clean = note.trimmingCharacters(in: .whitespacesAndNewlines)
    let names = targets.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.sorted()
    guard Set(names).count == names.count else { throw ReviewError("Remove the repeated character name.") }
    guard clean.utf8.count <= 4000, names.count <= 64,
          names.allSatisfy({ $0.utf8.count <= (self == .script ? 4000 : 200) && $0.rangeOfCharacter(from: .controlCharacters) == nil }),
          (self == .script ? names.count <= 1 && !clean.isEmpty &&
            (names.isEmpty || (names.first != clean && clean.rangeOfCharacter(from: .newlines) == nil)) : self == .scene ? names.count == 1 : !names.isEmpty)
    else { throw ReviewError("Check the requested changes and remove duplicate names.") }
    let summary = ([label] + names + [clean]).filter { !$0.isEmpty }.joined(separator: "\n")
    return (summary, ["episodeRedo": rawValue, "targets": String(decoding: try JSONEncoder().encode(names), as: UTF8.self),
                      "direction": clean])
  }
}

extension DeskEpisode {
  var redoSource: DeskItem? {
    guard !scope.episode.isEmpty else { return nil }
    let scripts = current.filter { $0.kind == "direction" && $0.decisionMode == nil && !$0.isCheckpoint && !$0.isEvidence }
    let drafts = current.filter { $0.kind == "story" || $0.decisionMode == .draft }
    return current.first(where: { bases[$0.id] != nil }) ?? scripts.first ?? drafts.first ?? current.first
  }
  // Bind all current parts, even when a new script keeps the same casting card.
  var edition: String {
    let ids = current.map { "\($0.id):\($0.revision)" }.sorted().joined(separator: "|")
    return DeskStore.hash(Data(([ids] + bases.values.sorted()).joined(separator: "|").utf8))
  }
  var characterNames: [String] {
    let names = current.flatMap { item -> [String] in
      guard let form = DeskCheckpoint(item), form.kind == .cast, !form.studioReader else { return [] }
      return form.prompts.map(\.text)
    }
    return Set(names).sorted()
  }
}

extension ProductionDesk {
  func canRequestChanges(_ item: DeskItem) -> Bool {
    canSeeProductionSystem && mayDeliver(item) && !restricted(item, "creative")
  }

  func redoFeedback(_ draft: EpisodeFlow.RedoDraft, targets: [String], note: String) throws
    -> (text: String, anchor: [String:String]) {
    let source = draft.source
    guard let doc, doc.id == draft.library, canRequestChanges(source), autoLink?.identifier == draft.device,
          let group = DeskEpisode.collect(doc, notes).first(where: { $0.scope == DeskScope(source) }),
          group.redoSource == source, group.edition == draft.edition
    else { throw ReviewError("The episode or your access changed. Reopen the current episode.") }
    var request = try draft.kind.request(targets: targets, note: note)
    request.anchor["edition"] = draft.edition
    guard !hasPending(notes.filter { $0.item == source.id && $0.revision == source.revision &&
      $0.action == "reopen" && $0.anchor == request.anchor })
    else { throw ReviewError("This request is already saved. Check its delivery status in Notes.") }
    return request
  }

  func requestRedo(_ draft: EpisodeFlow.RedoDraft, targets: [String], note: String) throws {
    let request = try redoFeedback(draft, targets: targets, note: note)
    try add(draft.source, action: "reopen", text: request.text, anchor: request.anchor)
  }
}

struct EpisodeFlow: View {
  @ObservedObject var desk: ProductionDesk
  let episode: DeskEpisode
  let doc: DeskManifest
  let due: Set<String>
  let date: Date
  @State private var expanded = false
  @State private var draft: RedoDraft?

  struct RedoDraft: Identifiable {
    let kind: EpisodeRedo
    let library, device, edition: String
    let source: DeskItem
    let names: [String]
    var lines: [String] = []
    struct Line: Identifiable {
      let id: Int
      let label, words: String
    }
    static func dialogue(_ lines: [String]) -> [Line] {
      let parsed: [Line] = lines.enumerated().compactMap { offset, label in
        guard let separator = label.range(of: " · "), separator.lowerBound > label.startIndex else { return nil }
        let words = label[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words.utf8.count <= 4000, words.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }
        return Line(id: offset, label: label, words: words)
      }
      let counts = Dictionary(grouping: parsed, by: \.words)
      return parsed.filter { counts[$0.words]?.count == 1 }
    }
    var id: EpisodeRedo { kind }
  }

  var body: some View {
    Section {
      DisclosureGroup("Episode progress", isExpanded: $expanded) {
        let progress = EpisodePhase.snapshot(episode, doc: doc, desk: desk, due: due, at: date)
        VStack(alignment: .leading, spacing: 4) {
          ForEach(EpisodePhase.allCases, id: \.self) { phase in
            let status = progress[phase] ?? EpisodePhase.Status()
            HStack(alignment: .top, spacing: 12) {
              Image(systemName: status.icon).frame(width: 24).accessibilityHidden(true)
                .foregroundStyle(status.verified ? Color.green : Color.accent)
              VStack(alignment: .leading, spacing: 2) {
                Text(phase.rawValue).font(.headline)
                Text(status.label).font(.subheadline).foregroundStyle(.secondary)
              }
            }.accessibilityElement(children: .combine)
            if phase != .review {
              Image(systemName: "arrow.down").font(.caption).frame(width: 24)
                .foregroundStyle(.secondary).accessibilityHidden(true)
            }
          }
        }.padding(.vertical, 6)
      }
      if let source = episode.redoSource, let device = desk.autoLink?.identifier, desk.canRequestChanges(source) {
        Menu("Request changes", systemImage: "arrow.uturn.backward.circle") {
          ForEach(EpisodeRedo.allCases) { kind in
            Button(kind.label) {
              draft = RedoDraft(kind: kind, library: doc.id, device: device, edition: episode.edition,
                                source: source, names: episode.characterNames,
                                lines: episode.current.first(where: {
                                  $0.id == doc.episodePhasesV1?.entries[source.id]?["reading"] &&
                                    $0.kind == "story" && $0.revision == source.revision
                                })?.blocks.map(\.text) ?? [])
            }
          }
        }
      }
      if let source = episode.redoSource, desk.canRequestChanges(source) {
        ForEach(episode.events.filter {
        $0.item == source.id && $0.revision == source.revision && $0.anchor["edition"] == episode.edition &&
        $0.action == "reopen" && $0.author == ProductionDesk.author && $0.anchor["episodeRedo"] != nil
        }, id: \.id) { last in
          VStack(alignment: .leading, spacing: 4) {
            Text(last.text).lineLimit(3)
            Text(desk.transferStatus(last)).font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
    }.sheet(item: $draft) { change in RedoEditor(desk: desk, draft: change) }
  }
}

private struct RedoEditor: View {
  @ObservedObject var desk: ProductionDesk
  let draft: EpisodeFlow.RedoDraft
  @Environment(\.dismiss) private var dismiss
  @State private var picked = Set<String>()
  @State private var extra = ""
  @State private var replaceLine = false
  @State private var replacement = ""
  @State private var direction = ""
  @State private var issue: String?

  private var targets: [String] {
    if draft.kind == .script { return replaceLine ? [extra] : [] }
    return picked.sorted() + extra.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }
  private var saveLabel: String {
    if draft.kind == .cast {
      return targets.isEmpty ? "Save audition request" : "Save audition request (\(targets.count))"
    }
    return "Save change request"
  }
  private var empty: Bool {
    draft.kind == .script ? (replaceLine ? replacement : direction).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
      (replaceLine && extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) : targets.isEmpty
  }
  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(DeskScope(draft.source).caption)
          Text("\(draft.source.title) · R\(draft.source.revision)").foregroundStyle(.secondary)
        }
        if draft.kind == .cast {
          Section("Characters") {
            ForEach(draft.names, id: \.self) { name in
              Toggle(name, isOn: Binding(get: { picked.contains(name) }, set: { on in
                if on { picked.insert(name) } else { picked.remove(name) }
              }))
            }
            if !draft.names.isEmpty { Text("Other characters (optional)").font(.subheadline) }
            TextField("One name per line", text: $extra, axis: .vertical).lineLimit(2...8)
          }
        } else if draft.kind == .scene {
          Section("Scene") { TextField("Scene number, title or timecode", text: $extra) }
        } else {
          Section {
            let available = EpisodeFlow.RedoDraft.dialogue(draft.lines)
            Toggle("Replace one line of dialogue", isOn: $replaceLine)
              .disabled(available.isEmpty)
              .onChange(of: replaceLine) { _, _ in extra = ""; replacement = "" }
            if available.isEmpty {
              Text("No unique dialogue lines available. Describe the change below.")
            } else if replaceLine {
              if !extra.isEmpty { LabeledContent("Current wording", value: extra) }
              DisclosureGroup("Choose current dialogue") {
                ForEach(available) { line in
                  Button {
                    if extra != line.words { extra = line.words; replacement = "" }
                  } label: {
                    HStack {
                      Text(line.label)
                      if extra == line.words { Image(systemName: "checkmark") }
                    }
                  }.buttonStyle(.borderless)
                    .accessibilityAddTraits(extra == line.words ? .isSelected : [])
                }
              }
            }
          } footer: {
            Text(replaceLine ? "Only one exact match can be changed in the new draft." :
              "Production will attach your direction to a private script draft for editing.")
          }
        }
        Section(replaceLine ? "New dialogue" : draft.kind == .script ? "What should change?" : "Direction (optional)") {
          TextField(replaceLine ? "Replacement wording" : "Describe the change", text: replaceLine ? $replacement : $direction, axis: .vertical).lineLimit(3...10)
        }
        Section {
          Button(saveLabel) {
            do {
              try desk.requestRedo(draft, targets: targets, note: replaceLine ? replacement : direction)
              dismiss()
            } catch { issue = error.localizedDescription }
          }
          .disabled(empty)
          if let issue { Text(issue).foregroundStyle(.orange) }
        } footer: {
          Text("Sync requests a private draft, audition sides or a silent scene preview. Production keeps the current version. No spending or recording is approved.")
        }
      }
      .navigationTitle(draft.kind == .cast ? "Request new auditions" : draft.kind.label)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
  }
}
