import SwiftUI

// Group by fields, never by a rendered path or a mutable title.
struct DeskScope: Hashable {
  let show, season, episode: String
  init(_ item: DeskItem) {
    show = item.show
    season = item.season
    episode = item.episode
  }
  var series: String { [show, season].filter { !$0.isEmpty }.joined(separator: " · ") }
  var caption: String { [series, episode].filter { !$0.isEmpty }.joined(separator: " · ") }
  var token: String {
    DeskStore.hash(Data([show, season, episode].map { "\($0.utf8.count):\($0)" }.joined().utf8))
  }
}

// Compute filing from the checked manifest. Never edit an item, its ID or its response.
struct DeskAuditionIndex {
  private(set) var current: [String: String] = [:]
  private(set) var earlier = Set<String>()

  // Current item and sample IDs stay authoritative for playback and signed choices.
  private(set) var kept: [String: [String: String]] = [:]

  func playOrder(_ form: DeskCheckpoint, _ role: String) -> [DeskCheckpoint.Voice] {
    let voices = form.voices(role)
    guard let prior = kept[form.item.id] else { return voices }
    return voices.filter { prior[$0.id] != nil } + voices.filter { prior[$0.id] == nil }
  }

  private struct RoundRole: Hashable {
    let role: Role
    let reader: Bool
    let round: Int
  }

  private struct Role: Hashable {
    let scope: DeskScope
    let revision: Int
    let name: String
  }

  init(items: [DeskItem] = [], requests: [String: DeskRequest] = [:]) {
    let packages = items.filter { $0.kind == "casting" }
    let byID = Dictionary(packages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var archived: [RoundRole: [[DeskCheckpoint.Voice]]] = [:]
    var active: [(String, RoundRole, [DeskCheckpoint.Voice])] = []
    var roles = Set<Role>()
    var protected = Set<String>()
    var prior: [(DeskItem, Set<Role>)] = []
    for item in items where item.isCheckpoint {
      guard let form = DeskCheckpoint(item), form.kind == .cast, let work = requests[item.id] else { continue }
      let ids = [item.id] + item.refs
      if work.state == .action || work.state == .waiting { protected.formUnion(ids) }
      if work.state == .history && work.label == "Archived audition round" {
        earlier.formUnion(ids)
      }
      guard form.usesRounds else { continue }
      let scope = DeskScope(item)
      let cast = Set(form.prompts.map { Role(scope: scope, revision: item.revision, name: $0.text) })
      guard cast.count == form.prompts.count, item.refs.isEmpty ||
        (item.refs.count == cast.count && item.refs.allSatisfy({ id in
          guard let pack = byID[id] else { return false }
          return DeskScope(pack) == scope && pack.revision == item.revision
        })) else { continue }
      // The publisher may shuffle blind codes and renumber prompts between rounds.
      // Compare only the same role's exact playable files from the immediately prior round.
      if let n = form.roundNumber, !form.studioReader || item.revision == n {
        for prompt in form.prompts {
          let role = Role(scope: scope, revision: form.studioReader ? 0 : item.revision, name: prompt.text)
          let voices = form.voices(prompt.id)
          if work.state == .history && work.label == "Archived audition round" {
            let key = RoundRole(role: role, reader: form.studioReader, round: n)
            archived[key, default: []].append(voices)
          } else if work.state == .action && n > 1 {
            active.append((item.id, RoundRole(role: role, reader: form.studioReader, round: n - 1), voices))
          }
        }
      }
      if work.state == .action {
        for id in ids { current[id] = form.roundTitle }
      }
      if work.state == .history && work.label == "Prior checkpoint · See current work" {
        prior.append((item, cast))
      } else if work.state == .action || work.state == .history {
        roles.formUnion(cast)
        if work.state == .history && work.label != "Archived audition round" {
          protected.formUnion(item.refs)
        }
      }
    }
    for (id, key, voices) in active {
      guard let sources = archived[key], sources.count == 1, let old = sources.first else { continue }
      let labels = Dictionary(grouping: old, by: { $0.media.file })
      let samples = Dictionary(grouping: voices, by: { $0.media.file })
      for voice in voices {
        guard samples[voice.media.file]?.count == 1, let matches = labels[voice.media.file],
          matches.count == 1, let original = matches.first else { continue }
        kept[id, default: [:]][voice.id] = original.label
      }
    }
    for (item, cast) in prior where cast.isSubset(of: roles) {
      earlier.formUnion([item.id] + item.refs)
    }
    // Pre-ballot A/B guides have no links. Match the legacy publisher's exact
    // media and work labels plus role and edition. Never infer from the item title.
    let suffix = " · Voice audition"
    for pack in packages where requests[pack.id]?.state == .library {
      guard requests[pack.id]?.label == "Compare voices A and B", pack.media.count == 1,
            let media = pack.media.first, media.label.hasSuffix(suffix), media.file.hasSuffix(".zip")
      else { continue }
      let role = String(media.label.dropLast(suffix.count))
      if roles.contains(Role(scope: DeskScope(pack), revision: pack.revision, name: role)) {
        earlier.insert(pack.id)
      }
    }
    earlier.subtract(protected)
    for id in earlier where requests[id]?.state == .action || requests[id]?.state == .waiting {
      earlier.remove(id)
    }
  }
}

struct DeskEpisode: Identifiable {
  let scope: DeskScope
  let current, history: [DeskItem]
  let events: [DeskEvent]
  let productionTitle: String?
  var bases: [String:String] = [:]
  var id: DeskScope { scope }
  var all: [DeskItem] { current + history }
  var title: String {
    if scope.episode.isEmpty { return "Shared assets" }
    if let productionTitle { return productionTitle }
    let rows = current.isEmpty ? history : current
    return (rows.first { $0.kind == "direction" && $0.decisionMode == nil && !$0.isEvidence }
      ?? rows.first { $0.kind == "story" } ?? rows.first)?.title ?? scope.episode
  }
  func route(note: String = "") -> String { "episode:" + scope.token + ":" + note }

  var verifications: [DeskEvent] {
    let verified = Set(events.filter { $0.action == "verified" }.compactMap(\.parent))
    return events.filter { $0.action == "ready" && !verified.contains($0.id) }
  }

  struct Contents {
    var reviews = [DeskItem]()
    var production = [DeskItem]()
    var submissions = [DeskItem]()
    var assets = [DeskItem]()
  }

  func contents(requests: [String: DeskRequest], assigned: Set<String>, author: String,
                excluding: Set<String> = [], submitted: (DeskItem) -> Bool) -> Contents {
    var result = Contents()
    let decisions = Set(events.filter { $0.action == "decision" && $0.author == author }.map(\.item))
    for item in current where !excluding.contains(item.id) {
      if requests[item.id]?.state == .waiting {
        result.production.append(item)
      } else if assigned.contains(item.id) {
        result.reviews.append(item)
      } else if requests[item.id]?.state != .library &&
                  (decisions.contains(item.id) || submitted(item)) {
        result.submissions.append(item)
      } else {
        result.assets.append(item)
      }
    }
    return result
  }

  func selectedNote(_ route: String) -> DeskEvent? {
    events.first { self.route(note: $0.id) == route }
  }
  func promoted(_ selected: Set<String>) -> Set<String> {
    let matches = selected.intersection(all.map(\.id))
    return matches.count == all.count ? [] : matches
  }

  static func collect(_ doc: DeskManifest, _ events: [DeskEvent]) -> [DeskEpisode] {
    let requests = doc.requests
    let latest = Set(doc.latest.map(\.id))
    let lookup = Dictionary(uniqueKeysWithValues: doc.items.map { ($0.id, DeskScope($0)) })
    var byScope = [DeskScope: [DeskEvent]]()
    for event in events where event.library == doc.id {
      if let scope = lookup[event.item] { byScope[scope, default: []].append(event) }
    }
    // A script performance is reached from the script. Never hide an assignment.
    let browsable = doc.visibleItems.filter {
      $0.kind != "audio" || $0.blocks.first?.id != "scriptReadV1" ||
        requests[$0.id]?.state == .action || requests[$0.id]?.state == .waiting
    }
    return Dictionary(grouping: browsable, by: DeskScope.init).map { scope, rows in
      let ordered = rows.sorted { a, b in
        a.revision == b.revision ? a.id < b.id : a.revision > b.revision
      }
      func current(_ item: DeskItem) -> Bool {
        guard latest.contains(item.id) else { return false }
        return doc.work == nil || (requests[item.id]?.state ?? .history) != .history
      }
      // Library notes can sort before the waiting direction. Only one
      // current production parent can supply an unambiguous episode title.
      let waiting = ordered.filter { row in
        current(row) && requests[row.id]?.state == .waiting && row.kind == "direction"
          && row.decisionMode == nil && !row.isEvidence
      }
      let parents = waiting.count == 1 ? waiting : waiting.filter { row in
        doc.inspectionStep(row) != nil ||
          (doc.productionWork?[row.id]?.boardReview != nil && doc.productionStep(row) != nil)
      }
      return DeskEpisode(scope: scope, current: ordered.filter(current),
        history: ordered.filter { !current($0) && ($0.kind != "classification" || latest.contains($0.id)) },
        events: (byScope[scope] ?? []).sorted { $0.created > $1.created },
        productionTitle: parents.count == 1 ? parents.first?.title : nil,
        bases: Dictionary(uniqueKeysWithValues: ordered.filter(current).compactMap { item -> (String,String)? in
          guard let basis = doc.episodePhasesV1?.entries[item.id]?["basis"] else { return nil }
          return (item.id, basis)
        }))
    }.sorted { a,b in
      if a.scope.episode.isEmpty != b.scope.episode.isEmpty { return !a.scope.episode.isEmpty }
      return a.scope.caption.localizedStandardCompare(b.scope.caption) == .orderedAscending
    }
  }
}

struct DeskOverview: Identifiable {
  static func inspectionText(_ step: ExecutionSummary?, lane: DeskActivity.Display?) -> String? {
    switch lane {
    case .production, .queued, .running, .checking, .stale, .repair: return step?.productionReport
    default: return nil
    }
  }
  static func waitingLane(_ phases: [DeskActivity.Display]) -> DeskActivity.Display? {
    let priority: [DeskActivity.Display] = [.review,.listener,.research,.repair,.stale,.stalled,.access,.sent,
                                           .running,.checking,.queued,.production,.unknown]
    return priority.first { phases.contains($0) }
  }
  static func badge(board: String?, denied: Bool, lane: DeskActivity.Display,
                    due reportedDue: Int?, at activityTime: Date) -> String? {
    let labels = DeskOverview.labels(board: board, denied: denied, lane: lane)
    return labels.isEmpty ? nil : labels.joined(separator: " · ")
  }
  static func labels(board: String?, denied: Bool, lane: DeskActivity.Display) -> [String] {
    var labels = [board].compactMap { $0 }
    if denied && lane != .access { labels.append("Access needed") }
    return labels
  }

  let episode: DeskEpisode
  let lane: DeskActivity.Display
  let status: String
  let badge: String?
  let matches: Set<String>
  var focus: DeskNextStep? = nil
  var id: DeskScope { episode.scope }
}

extension ProductionDesk {
  func waitingSummary(_ doc: DeskManifest, _ waiting: [DeskItem], _ phasesByID: [String: DeskActivity.Display])
    -> (lane: DeskActivity.Display, status: String, due: Int?)? {
    guard let state = DeskOverview.waitingLane(waiting.compactMap { phasesByID[$0.id] }),
          let row = waiting.first(where: { phasesByID[$0.id] == state }) else { return nil }
    let status: String
    var reportedDue: Int?
    let task = currentWork(row)
    if let next = nextStep(for: row, at: Date()), state == next.lane {
      return (state, next.status, nil)
    }
    if let step = boardHandoff(row) {
      let event = boardFollowUp(row)
      status = step.reportsWorker ? step.productionReport : event.map { transferStatus($0) } ?? step.productionReport
      if event == nil { reportedDue = step.due }
    } else if let art = doc.artworkReviews?[row.id] {
      if let event = artworkEvent(row, art) { status = transferStatus(event) }
      else { status = state == .access ? "Producer access required" : art.title }
    } else if let task, task.shotStage != nil || task.dispatchStage != nil, state == .production || state == .stale {
      status = task.productionTask
    } else if let step = inspectionStep(row),
              let instruction = DeskOverview.inspectionText(step, lane: state) {
      status = instruction
      reportedDue = step.due
    } else if state == .review, let task, task.reviewerAction {
      status = task.button
    } else if state == .review, let heading = doc.steps?[row.id]?.heading {
      status = heading
    } else {
      if state == .stalled || state == .unknown {
        status = task?.state == .failed ? "Production check stopped" : "Production needs to check this step"
      } else {
        status = state.rawValue
      }
    }
    return (state, status, reportedDue)
  }
}

// Keep stable keys separate from changing labels, counts and review rows.
struct DeskCategory: Identifiable {
  enum Rows {
    case due, ideas, episodes([DeskOverview]), events([DeskEvent])
  }
  let key, title, id: String
  let rows: Rows

  init(_ key: String, _ title: String, _ rows: Rows) {
    self.key = key
    self.title = title
    self.rows = rows
    id = DeskStore.hash(Data(key.utf8))
  }
}

struct DeskOrder {
  static func key(_ library: String, tab: Int) -> String {
    "desk.order." + DeskStore.hash(Data("\(library):\(tab)".utf8))
  }

  // Only hashes go to preferences. Keep slots for filtered or temporarily absent
  // categories, and append newly seen categories in their normal order.
  private let saved: [String]
  init(_ value: String) {
    var seen = Set<String>()
    saved = value.split(separator: " ").map(String.init).filter { seen.insert($0).inserted }
  }
  func sorted(_ categories: [DeskCategory]) -> [DeskCategory] {
    guard !saved.isEmpty else { return categories }
    var remaining = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
    return saved.compactMap { remaining.removeValue(forKey: $0) }
      + categories.filter { remaining[$0.id] != nil }
  }
  func replacingVisible(_ rows: [DeskCategory], in all: [DeskCategory]) -> String {
    let known = Set(saved)
    let slots = saved + all.map(\.id).filter { !known.contains($0) }
    let ids = rows.map(\.id)
    let visible = Set(ids)
    var next = ids.makeIterator()
    let merged = slots.map { visible.contains($0) ? (next.next() ?? $0) : $0 }
    return (merged + Array(next)).joined(separator: " ")
  }
}

struct DeskCategoryList<Controls: View, Row: View>: View {
  @AppStorage private var order: String
  @Binding var arranging: Bool
  let categories: [DeskCategory]
  let tab: Int
  let refresh: @Sendable () async -> Void
  let all: () -> [DeskCategory]
  @ViewBuilder let controls: () -> Controls
  @ViewBuilder let row: (DeskCategory) -> Row

  init(library: String, tab: Int, categories: [DeskCategory], arranging: Binding<Bool>,
       refresh: @escaping @Sendable () async -> Void,
       all: @escaping () -> [DeskCategory], @ViewBuilder controls: @escaping () -> Controls, @ViewBuilder row: @escaping (DeskCategory) -> Row) {
    _order = AppStorage(wrappedValue: "", DeskOrder.key(library, tab: tab))
    _arranging = arranging
    self.categories = categories
    self.tab = tab
    self.refresh = refresh
    self.all = all
    self.controls = controls
    self.row = row
  }

  var body: some View {
    List {
      controls()
      ForEach(DeskOrder(order).sorted(categories)) { category in
        row(category)
      }
    }
    .listSectionSpacing(.compact).scrollContentBackground(.hidden)
    .scrollBounceBehavior(.always, axes: .vertical)
    .refreshable { await refresh() }
    .sheet(isPresented: $arranging) {
      CategoryEditor(tab: tab, categories: categories, all: all(), order: $order)
    }
  }
}

private struct CategoryEditor: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var order: String
  @State private var draft: [DeskCategory]
  @State private var restoring = false
  let tab: Int
  @State private var defaults: [DeskCategory]
  @State private var all: [DeskCategory]

  init(tab: Int, categories: [DeskCategory], all: [DeskCategory], order: Binding<String>) {
    self.tab = tab
    _defaults = State(initialValue: categories)
    _all = State(initialValue: all)
    _order = order
    _draft = State(initialValue: DeskOrder(order.wrappedValue).sorted(categories))
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          ForEach(draft) { category in Text(category.title) }
            .onMove { from, to in
              draft.move(fromOffsets: from, toOffset: to)
              restoring = false
            }
        } header: {
          Text(["My Work", "Browse", "Notes"][tab])
        } footer: {
          Text(draft.count < 2 ? "Show at least two categories to change their order."
               : "Drag to reorder on this device. Hidden categories keep their saved positions.")
        }
        if !order.isEmpty && !restoring {
          Button("Restore Default Order") {
            draft = defaults
            restoring = true
          }
        }
      }
      .environment(\.editMode, .constant(.active))
      .navigationTitle("Reorder Categories")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            if restoring { order = "" }
            else if draft.map(\.id) != DeskOrder(order).sorted(defaults).map(\.id) {
              order = DeskOrder(order).replacingVisible(draft, in: all)
            }
            dismiss()
          }
        }
      }
    }
  }
}

// Keep the icon beside a short status. Reports and instructions start at
// the leading edge below it, including in compact library rows.
struct DeskStepLabel: View {
  let lane: DeskActivity.Display
  let status: String
  var detail = ""
  var compact = false

  var body: some View {
    VStack(alignment: .leading, spacing: compact ? 4 : 8) {
      Label(lane.stepTitle, systemImage: lane.icon)
        .font(compact ? .caption.bold() : .headline)
        .foregroundStyle(lane == .repair ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.foreground))
      if !status.isEmpty && status != lane.stepTitle && (status != lane.rawValue || lane == .sent) {
        Text(verbatim: status).foregroundStyle(.primary)
      }
      if !detail.isEmpty && detail != status && detail != lane.stepTitle {
        Text(verbatim: detail).foregroundStyle(.primary)
      }
    }
    .font(compact ? .caption : .body)
    .multilineTextAlignment(.leading)
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }
}

// A server snapshot is context. It cannot reopen an already submitted review,
// grant access to a ballot, or turn routine production work into an approval.
struct DeskNextStep {
  let lane: DeskActivity.Display
  let status, detail: String
  let target: DeskItem?

  // My Work shows status. The episode and item also show detail. Give all
  // three the current report, which DeskStepLabel renders only once.
  static func progress(_ step: ExecutionSummary, for item: DeskItem, at date: Date) -> Self {
    let report = step.productionReport
    return Self(lane: step.display(at: date), status: report, detail: report, target: item)
  }

  var button: String {
    switch lane {
    case .review:
      if let target, let form = DeskCheckpoint(target) {
        switch form.kind {
        case .mix: return "Listen and review"
        case .cast: return "Open voice ballot"
        case .cuts: return "Compare cuts"
        case .reading, .exception: return "Review brief"
        }
      }
      return "Open review"
    case .sent: return "View submission"
    case .access: return "Check access"
    default: return "Open production details"
    }
  }
}

extension ProductionDesk {
  // The featured action already opens this exact item. Keep independent
  // tasks and explicit search results reachable without duplicating its parent.
  func representedItems(_ group: DeskEpisode, focus: DeskNextStep?, at date: Date) -> Set<String> {
    guard let focus, let target = focus.target else { return [] }
    var ids: Set<String> = [target.id]
    for parent in group.current where parent.kind == "direction" && parent.id != target.id {
      if nextStep(for: parent, at: date)?.target?.id == target.id { ids.insert(parent.id) }
    }
    return ids
  }

  func nextStep(for item: DeskItem, at date: Date) -> DeskNextStep? {
    guard let doc, item.kind == "direction", item.decisionMode == nil,
      doc.requests[item.id]?.state == .waiting else { return nil }
    let work = currentWork(item)
    let step = doc.executionV1?[item.id]
    let linked = doc.reviewTarget(item)
    var target = linked
    let review = step?.revision == item.revision && step?.phase == .review
    if review && target == nil && doc.reviewTargetsV1?[item.id] == nil && doc.groupedReviewTargetsV1?[item.id] == nil {
      // Compatibility with older snapshots. Never guess across editions or episodes.
      let requests = doc.requests
      let matches = doc.items.filter {
        $0.kind == "direction" && !$0.isEvidence && ($0.decisionMode == .stage || $0.isCheckpoint)
        && $0.revision == item.revision && DeskScope($0) == DeskScope(item) && requests[$0.id]?.state == .action
      }
      if matches.count == 1 { target = matches[0] }
    }
    let live = target.map { doc.requests[$0.id]?.state == .action } ?? false
    if !live, let sound = doc.soundReview(for: item) {
      if let event = soundEvent(sound) {
        return DeskNextStep(lane: .sent, status: transferStatus(event),
          detail: "Your sound choices are saved.", target: sound)
      }
      guard canReviewSound(sound) else {
        return DeskNextStep(lane: .access, status: "Access needed",
          detail: "Check this device’s pairing and reviewer permissions.", target: nil)
      }
      return DeskNextStep(lane: .review, status: sound.title,
        detail: "Listen to the clips and mark which sounds need changes.", target: sound)
    }
    // Stale ticket state must not obscure a stopped worker or suggest that
    // someone should send another request. Preserve actual assignments,
    // scoped specialist controls, saved returns and storyboard playback.
    let assignment = doc.steps?[item.id]?.assignment
    if !live, let step = doc.productionStep(item) {
      // The same rules apply with or without a historical checkpoint link.
      guard work?.reviewCard == nil, work?.shotStage == nil, work?.dispatchStage == nil,
            work?.overrunCue == nil, work?.preview == nil, work?.boardReview == nil,
            work?.reviewerAction != true || work?.isArchive == true,
            assignment?.mobile == nil, assignment?.generation == nil, assignment?.deliveryKey == nil,
            doc.artworkReviews?[item.id] == nil, doc.pictureDispatch?[item.id] == nil
      else { return nil }
      if step.reportsWorker && (assignment == nil || work?.isArchive == true) {
        if let key = work?.key, let event = workEvent(item, key: key) {
          return DeskNextStep(lane: step.display(at: date), status: step.productionReport,
            detail: "Earlier request · " + transferStatus(event), target: item)
        }
        return .progress(step, for: item, at: date)
      }
    }
    if !live, let work, work.isArchive, work.state == .queued, (!review || target != nil), work.reviewCard == nil {
      return DeskNextStep(lane: .queued, status: work.archiveTitle, detail: work.archiveDetail, target: item)
    }
    if let card = target {
      let receipt = card.isCheckpoint ? checkpointEvent(card) : notes.first {
        $0.library == doc.id && $0.item == card.id && $0.revision == card.revision &&
        $0.author == Self.author && $0.action == "decision" && !rejectedDecision($0)
      }
      if let receipt, live || review {
        let status = card.isCheckpoint || !live ? transferStatus(receipt) : decisionStatus(card) ?? transferStatus(receipt)
        return DeskNextStep(lane: .sent, status: status,
          detail: "Your response is saved. Sync for production’s latest update. You don’t need to submit again.", target: card)
      }
      if live {
        if decisionRestricted(card) {
          return DeskNextStep(lane: .access, status: "Access needed",
            detail: "Check this device’s pairing and reviewer permissions.", target: nil)
        }
        let title = DeskCheckpoint(card)?.kind == .cast ? "Choose voices" : card.title
        let detail: String
        switch DeskCheckpoint(card)?.kind {
        case .mix: detail = "Play the full recording, then submit your assessment."
        case .exception: detail = "Choose an outcome and include a note."
        case .cast: detail = auditions.current[card.id] ?? card.title
        case .cuts: detail = "Compare the images and mark each cut before submitting."
        default: detail = "Review the material and submit your decision."
        }
        return DeskNextStep(lane: .review, status: title, detail: detail, target: card)
      }
      if card.isCheckpoint, let step, step.revision == item.revision, step.phase != .review {
        return .progress(step, for: item, at: date)
      }
      if review || work?.isArchive == true {
        return DeskNextStep(lane: .production, status: "Review closed",
          detail: "Production has closed this round. Sync for the next step.", target: item)
      }
    }
    if let work, work.isArchive, let step = doc.productionStep(item), work.found != nil,
       work.state != .failed, work.state != .queued, work.reviewCard == nil,
       doc.steps?[item.id]?.assignment?.mobile == nil, doc.steps?[item.id]?.assignment?.generation == nil {
      return .progress(step, for: item, at: date)
    }
    // An execution report can outlive its ticket. Prefer the current
    // worker state over a previous activity sample on an otherwise bare row.
    if work == nil, doc.steps?[item.id] == nil, doc.artworkReviews?[item.id] == nil,
       doc.pictureDispatch?[item.id] == nil, let step = doc.productionStep(item) {
      return .progress(step, for: item, at: date)
    }
    if let work, work.isArchive, work.requestedAt != nil, work.state != .failed, !review {
      return DeskNextStep(lane: .production, status: "Request received",
        detail: "Production has the request. Sync for the result.", target: item)
    }
    if let work, work.state == .failed, work.overrunCue == nil, !review, work.kind == .mix || work.kind == .inspect {
      return DeskNextStep(lane: .stalled, status: work.kind == .mix ? "Mix stopped" : "Production check stopped",
        detail: "Production must check what stopped this attempt before trying again.", target: item)
    }
    // Never open an unspecified review or send a second request for one.
    if review, doc.steps?[item.id]?.assignment?.mobile == nil, doc.steps?[item.id]?.assignment?.generation == nil, doc.artworkReviews?[item.id] == nil,
       doc.pictureDispatch?[item.id] == nil, work?.reviewCard == nil, doc.soundReview(for: item) == nil,
       work == nil || work?.kind == .inspect || work?.isArchive == true {
      return DeskNextStep(lane: .stalled, status: "Review unavailable",
        detail: "Sync to check for a review. If it’s still missing, ask production to restore it.", target: item)
    }
    return nil
  }
}

// A personal display preference. Never alter assignments, evidence or the outbox.
struct DeskArchive {
  private var keys: Set<String>
  private let library: String

  private let automatic: Set<String>
  init(_ library: String, stored: String, automatic: Set<String> = []) {
    self.automatic = automatic
    self.library = library
    keys = Set(stored.split(separator: ",").map(String.init))
  }

  private func key(_ id: String, _ revision: Int) -> String {
    let fields = [library, id, String(revision)]
    return DeskStore.hash(Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8))
  }

  func contains(_ id: String, _ revision: Int) -> Bool {
    let token = key(id, revision)
    return keys.contains(token) || (automatic.contains(id) && !keys.contains("+" + token))
  }
  func contains(_ item: DeskItem) -> Bool { contains(item.id, item.revision) }
  func toggling(_ item: DeskItem) -> String {
    let token = key(item.id, item.revision)
    var values = keys.subtracting([token, "+" + token])
    values.insert(contains(item) ? "+" + token : token)
    if !automatic.contains(item.id) && contains(item) { values.remove("+" + token) }
    return values.sorted().joined(separator: ",")
  }

  func hidden(_ items: [DeskItem], assigned: Set<String>) -> [DeskItem] {
    items.filter { contains($0) && !assigned.contains($0.id) }
  }
}
