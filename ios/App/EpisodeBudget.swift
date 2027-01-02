import SwiftUI

// Optional, read-only ledger projection. Bad or absent data never means zero.
struct EpisodeBudgets: Codable {
  struct Meter: Codable, Equatable {
    let token: String
    let used: Int
    let limit: Int?
    let inherited: Bool
    let retries, uncertain, approved, quote, ledgerLimit: Int?
    let state: String?

    func accepts(_ value: String, category: Category) -> Bool {
      guard (limit ?? 0) >= 0, used >= 0, let amount = Int(value),
        String(amount) == value, amount <= category.maximum else { return false }
      return amount > max(limit ?? 0, used)
    }
  }
  struct Entry: Codable {
    let item: String
    let revision: Int
    let drawingCap, recordingCap: Meter?
    func meter(_ category: Category) -> Meter? {
      category == .drawingCap ? drawingCap : recordingCap
    }
  }
  enum Category: String, CaseIterable {
    case recordingCap, drawingCap
    var title: String { self == .drawingCap ? "Drawing attempts" : "Recording credits" }
    var maximum: Int { self == .drawingCap ? 100_000 : 100_000_000 }
  }
  let entries: [String:Entry]
  init(from decoder: Decoder) throws {
    entries = (try? decoder.singleValueContainer().decode([String:Entry].self)) ?? [:]
  }
  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(entries)
  }
}

struct BudgetOffer: Identifiable {
  let library, admin, device, scope: String
  let item: DeskItem
  let category: EpisodeBudgets.Category
  let meter: EpisodeBudgets.Meter
  var id: String { meter.token }

  func summary(_ total: String) -> String {
    guard meter.accepts(total, category: category), let amount = Int(total) else { return "Check the new total." }
    var result = ["\(DeskScope(item).caption) · R\(item.revision)", "\(meter.used) used or reserved."]
    if let cap = meter.limit {
      result.append("\(meter.inherited ? "Inherited" : "Current") limit \(cap) → \(amount) (+\(amount-cap)). Remaining \(max(0,cap-meter.used)) → \(amount-meter.used).")
    } else { result.append("First episode limit. \(amount-meter.used) remaining.") }
    if let count = meter.uncertain, count > 0 { result.append("\(count) unconfirmed remain reserved.") }
    if let estimate = meter.quote { result.append("Current estimate \(estimate) credits.") }
    else { result.append("Provider cost unknown.") }
    if let approved = meter.approved { result.append("Approved allowance \(approved).") }
    result.append("Eligible work may resume automatically within existing approvals. All other holds stay in place.")
    return result.joined(separator: "\n")
  }
}

extension ProductionDesk {
  func budgetOffer(_ episode: DeskScope, category: EpisodeBudgets.Category) -> BudgetOffer? {
    guard !episode.episode.isEmpty, canSeeProductionSystem, let device = autoLink?.identifier,
          let doc, let panel = doc.administration, let entries = panel.episodeBudgets?.entries else { return nil }
    let series = panel.scopes.filter { !$0.id.contains("/") && $0.title == episode.show }
    guard series.count == 1, let prefix = series.first?.id else { return nil }
    let scope = prefix + "/" + episode.episode
    guard panel.scopes.contains(where: { $0.id == scope }),
          let group = entries[scope], let meter = group.meter(category),
          meter.used >= 0, (meter.limit ?? 0) >= 0, (meter.limit ?? 0) <= category.maximum, meter.token.count == 64, meter.token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          let item = doc.visibleItems.first(where: { $0.id == group.item && $0.revision == group.revision }),
          DeskScope(item) == episode, doc.requests[item.id]?.state != .history else { return nil }
    return BudgetOffer(library: doc.id, admin: panel.token, device: device, scope: scope, item: item,
                       category: category, meter: meter)
  }

  func pendingLimit(_ token: String) -> Bool {
    notes.contains { $0.library == doc?.id && $0.author == Self.author && $0.action == "note" &&
      $0.anchor["adminV1"] == token && !refused($0) }
  }

  func limitRequest(_ draft: BudgetOffer, value: String) throws -> [String:String] {
    guard let live = budgetOffer(DeskScope(draft.item), category: draft.category),
          live.library == draft.library, live.device == draft.device, live.admin == draft.admin,
          live.scope == draft.scope, live.item == draft.item, live.meter == draft.meter,
          live.meter.accepts(value, category: draft.category), !pendingLimit(live.admin)
    else { throw ReviewError("Sync and check the current limit, usage and access before trying again.") }
    return ["adminV1":live.admin, "target":live.device, "scope":live.scope, "role":live.category.rawValue,
            "value":value, "budget":live.meter.token]
  }

  func raiseLimit(_ draft: BudgetOffer, value: String) throws {
    let request = try limitRequest(draft, value: value)
    try add(draft.item, action: "note", text: "Set \(draft.category.title) to \(value) total", anchor: request)
  }
}

struct EpisodeBudget: View {
  @ObservedObject var desk: ProductionDesk
  let episode: DeskScope
  @State private var editing: BudgetOffer?
  @State private var expanded = false

  var body: some View {
    if desk.canSeeProductionSystem {
      Section {
        DisclosureGroup("Spending and limits", isExpanded: $expanded) {
          ForEach(EpisodeBudgets.Category.allCases, id: \.self) { category in
            VStack(alignment: .leading, spacing: 8) {
              Text(category.title).font(.headline)
              if let offer = desk.budgetOffer(episode, category: category) {
                details(offer)
              } else {
                Text("No current account report. Sync to check again.").foregroundStyle(.secondary)
              }
            }.padding(.vertical, 6)
          }
          Text("Shared audition batches and unpriced work have no episode balance. A higher limit grants no new spending permission.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
      .sheet(item: $editing) { LimitEditor(desk: desk, offer: $0) }
    }
  }

  @ViewBuilder private func details(_ offer: BudgetOffer) -> some View {
    let m = offer.meter
    LabeledContent(offer.category == .drawingCap ? "Attempts used or reserved" : "Credits committed", value: m.used.formatted())
    if let limit = m.limit {
      LabeledContent(m.inherited ? "Inherited limit" : "Episode limit", value: limit.formatted())
      LabeledContent("Remaining", value: max(0, limit - m.used).formatted())
    } else { Text("No policy cap set. Separate approval still applies.") }
    if let count = m.retries { LabeledContent("Retries included", value: count.formatted()) }
    if let count = m.uncertain, count > 0 { Text("\(count) unconfirmed. Reserved until checked.").foregroundStyle(.orange) }
    if let approved = m.approved { LabeledContent("Approved allowance", value: approved.formatted()) }
    else if let previous = m.ledgerLimit {
      LabeledContent("Recorded allowance", value: previous.formatted())
      Text("Production rechecks approval against the current cast.").font(.footnote)
    }
    if let quote = m.quote { LabeledContent("Current estimate", value: quote.formatted()) }
    if offer.category == .drawingCap { Text("Provider credit cost unknown.").font(.footnote) }
    if m.state == "cap" { Text("Waiting on the episode limit.").foregroundStyle(.orange) }
    else if m.state == "held" || m.state == "checking" {
      Text("Production must check the hold before continuing.").foregroundStyle(.orange)
    }
    if let event = desk.notes.first(where: { $0.library == offer.library && $0.author == ProductionDesk.author &&
      $0.anchor["scope"] == offer.scope && $0.anchor["role"] == offer.category.rawValue && $0.anchor["budget"] != nil }) {
      if desk.doc?.administration?.history.contains(where: { $0.id == event.id && $0.value == event.anchor["value"] }) == true {
        Text("Limit change applied · \(event.anchor["value"] ?? "") total")
      } else if desk.refused(event) || event.anchor["adminV1"] != offer.admin {
        Text("Limit changed or request expired. Check the current total.")
      } else {
        Text("Pending · \(event.anchor["value"] ?? "") total")
        Text(desk.transferStatus(event)).font(.footnote)
      }
    }
    if max(m.limit ?? 0, m.used) < offer.category.maximum {
      if desk.pendingLimit(offer.admin) {
        Text("Sync to confirm the pending settings change.").font(.footnote)
      } else {
        Button(m.limit == nil ? "Set limit" : "Raise limit") { editing = offer }.buttonStyle(.bordered)
          .accessibilityLabel((m.limit == nil ? "Set limit for " : "Raise limit for ") + offer.category.title)
      }
    }
  }
}

private struct LimitEditor: View {
  @ObservedObject var desk: ProductionDesk
  let offer: BudgetOffer
  @Environment(\.dismiss) private var dismiss
  @State private var total = ""
  @State private var confirm = false
  @State private var problem: String?
  var body: some View {
    NavigationStack {
      Form {
        Section(DeskScope(offer.item).caption) {
          Text(offer.category.title).font(.headline)
          LabeledContent("Current limit", value: offer.meter.limit?.formatted() ?? "None")
          LabeledContent("Used or reserved", value: offer.meter.used.formatted())
          TextField("New total", text: $total).keyboardType(.numberPad)
          Text("Enter a total above \(max(offer.meter.limit ?? 0, offer.meter.used)) and up to \(offer.category.maximum).")
            .font(.footnote)
        }
        Section {
          Button("Review new limit") { confirm = true }.disabled(!offer.meter.accepts(total, category: offer.category))
          if let problem { Text(problem).foregroundStyle(.orange) }
        } footer: {
          Text("After sync, eligible work can resume automatically within existing approvals. Other holds remain in place.")
        }
      }
      .navigationTitle(offer.meter.limit == nil ? "Set limit" : "Raise limit").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
      .alert("Set \(offer.category.title) to \(total) total?", isPresented: $confirm) {
        Button("Cancel", role: .cancel) {}
        Button("Confirm limit") {
          do { try desk.raiseLimit(offer, value: total); dismiss() }
          catch { problem = error.localizedDescription }
        }
      } message: { Text(offer.summary(total)) }
    }
  }
}
