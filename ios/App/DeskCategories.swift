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

struct DeskEpisode: Identifiable {
  let scope: DeskScope
  let current, history: [DeskItem]
  let events: [DeskEvent]
  let productionTitle: String?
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
                excluding: Set<String> = [], submittedSound: (DeskItem) -> Bool) -> Contents {
    var result = Contents()
    let decisions = Set(events.filter { $0.action == "decision" && $0.author == author }.map(\.item))
    for item in current where !excluding.contains(item.id) {
      if requests[item.id]?.state == .waiting {
        result.production.append(item)
      } else if assigned.contains(item.id) {
        result.reviews.append(item)
      } else if requests[item.id]?.state != .library &&
                  (decisions.contains(item.id) || (item.soundNotes && submittedSound(item))) {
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
    return Dictionary(grouping: doc.items, by: DeskScope.init).map { scope, rows in
      let ordered = rows.sorted { a, b in
        a.revision == b.revision ? a.id < b.id : a.revision > b.revision
      }
      func current(_ item: DeskItem) -> Bool {
        guard latest.contains(item.id) else { return false }
        return doc.work == nil || (requests[item.id]?.state ?? .history) != .history
      }
      // Library notes can sort before the waiting direction. Only one
      // current production parent can supply an unambiguous episode title.
      let parents = ordered.filter { row in
        current(row) && requests[row.id]?.state == .waiting && row.kind == "direction"
          && row.decisionMode == nil && !row.isEvidence
          && (doc.inspectionStep(row) != nil ||
              (doc.productionWork?[row.id]?.boardReview != nil && doc.productionStep(row) != nil))
      }
      return DeskEpisode(scope: scope, current: ordered.filter(current),
        history: ordered.filter { !current($0) && ($0.kind != "classification" || latest.contains($0.id)) },
        events: (byScope[scope] ?? []).sorted { $0.created > $1.created },
        productionTitle: parents.count == 1 ? parents.first?.title : nil)
    }.sorted { a,b in
      if a.scope.episode.isEmpty != b.scope.episode.isEmpty { return !a.scope.episode.isEmpty }
      return a.scope.caption.localizedStandardCompare(b.scope.caption) == .orderedAscending
    }
  }
}

struct DeskOverview: Identifiable {
  static func inspectionText(_ step: ExecutionSummary?, lane: DeskActivity.Display?) -> String? {
    switch lane {
    case .production, .queued, .running, .checking, .stale: return step?.next
    default: return nil
    }
  }
  static func waitingLane(_ phases: [DeskActivity.Display]) -> DeskActivity.Display? {
    let priority: [DeskActivity.Display] = [.review,.listener,.research,.stale,.stalled,.access,.sent,
                                           .running,.checking,.queued,.production,.unknown]
    return priority.first { phases.contains($0) }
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
  var id: DeskScope { episode.scope }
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
  let all: () -> [DeskCategory]
  @ViewBuilder let controls: () -> Controls
  @ViewBuilder let row: (DeskCategory) -> Row

  init(library: String, tab: Int, categories: [DeskCategory], arranging: Binding<Bool>,
       all: @escaping () -> [DeskCategory], @ViewBuilder controls: @escaping () -> Controls, @ViewBuilder row: @escaping (DeskCategory) -> Row) {
    _order = AppStorage(wrappedValue: "", DeskOrder.key(library, tab: tab))
    _arranging = arranging
    self.categories = categories
    self.tab = tab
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
