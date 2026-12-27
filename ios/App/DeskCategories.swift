import SwiftUI

// Keep stable keys separate from changing labels, counts and review rows.
struct DeskCategory: Identifiable {
  enum Rows {
    case due, ideas, permissions, activity, history, productions
    case items([DeskItem]), access([DeskItem]), saved([DeskItem]), events([DeskEvent])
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
