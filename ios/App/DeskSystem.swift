import SwiftUI

// This report describes the whole system. A bad optional report must not
// invalidate the library, interrupt feedback, or look like an empty queue.
struct ProductionReport: Decodable {
  enum Mode: String, Decodable { case active, paused, degraded }
  enum Status: String, Decodable, CaseIterable {
    case running, queued, waiting, repair, review, complete

    var label: String {
      switch self {
      case .repair: "Needs repair"
      case .review: "For review"
      default: rawValue.capitalized
      }
    }

    var icon: String {
      switch self {
      case .running: "play.circle"
      case .queued: "tray.full"
      case .waiting: "hourglass"
      case .repair: "exclamationmark.triangle"
      case .review: "person.crop.circle"
      case .complete: "checkmark.circle"
      }
    }

    var color: Color {
      switch self {
      case .repair: .orange
      case .review, .running: .accent
      default: .primary
      }
    }
  }

  struct Group: Decodable {
    let state: Status
    let count: Int
    let title, next: String
  }

  struct Lane: Decodable {
    let name: String
    let tasks: [Group]
  }

  // Receiver bookkeeping is separate from episode assignments. Only the
  // publisher can make this distinction, never infer it from a lane name.
  struct Returns: Decodable {
    let prior, unverified, held: Int
    var valid: Bool { [prior, unverified, held].allSatisfy { (0...1_000_000).contains($0) } }
    var count: Int { prior + unverified + held }
  }

  struct Snapshot: Decodable {
    let checked: Int
    let mode: Mode
    let lanes: [Lane]
    var returns: Returns?

    func areas(completed: Bool) -> [Lane] {
      lanes.compactMap { lane in
        let tasks = lane.tasks.filter { ($0.state == .complete) == completed }
        return tasks.isEmpty ? nil : Lane(name: lane.name, tasks: tasks)
      }
    }

    var valid: Bool {
      func label(_ value: String, limit: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
          value.unicodeScalars.count <= limit &&
          value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
      }
      return (1...253402300799).contains(checked) && (mode == .active || (lanes.isEmpty && returns == nil)) &&
        returns?.valid != false &&
        lanes.count <= 64 &&
        Set(lanes.map(\.name)).count == lanes.count && lanes.allSatisfy { lane in
          label(lane.name, limit: 80) && lane.tasks.count <= 256 && lane.tasks.allSatisfy {
            (1...1_000_000).contains($0.count) && label($0.title, limit: 160) && label($0.next, limit: 360)
          }
        }
    }

    var totals: [Status: Int] {
      lanes.reduce(into: [:]) { result, lane in
        for group in lane.tasks { result[group.state, default: 0] += group.count }
      }
    }

    // Active describes the reporting service. Only a running assignment proves pickup.
    func summary(previous: Bool) -> (heading: String, icon: String, detail: String?, color: Color) {
      let heading = previous ? "Previous report · " : ""
      switch mode {
      case .paused:
        return (heading + "System paused", "pause.circle", previous ? nil : "Ask production when work can resume.", .orange)
      case .degraded:
        return (heading + "System degraded", "exclamationmark.triangle", previous ? nil : "Ask production to check the receiver.", .orange)
      case .active:
        let counts = totals
        let title: String
        let detail: String?
        let order: [Status] = [.repair, .review, .running, .queued, .waiting, .complete]
        let state = order.first { counts[$0] != nil }
        switch state {
        case .repair: title = "Production needs repair"
        case .review: title = "Review requested"
        case .running: title = "Work in progress"
        case .queued: title = "Waiting for pickup"
        case .waiting: title = "Waiting on prerequisites"
        case .complete: title = "No active assignments reported"
        case nil: title = lanes.isEmpty ? "No work areas reported" : "No assignments reported"
        }
        if counts[.review] != nil {
          detail = "Check My Work for assigned reviews."
        } else if counts[.queued] != nil {
          detail = "Queued assignments have no confirmed pickup."
        } else if counts[.waiting] != nil && counts[.running] == nil && counts[.repair] == nil {
          detail = "No tasks running or queued."
        } else if state == .complete {
          detail = "Completed assignments are individual steps. Open Browse for episode status."
        } else {
          detail = nil
        }
        return (heading + title, state?.icon ?? "tray", previous ? nil : detail,
                previous ? .secondary : state?.color ?? .secondary)
      }
    }

    var timestamp: Date { Date(timeIntervalSince1970: Double(checked)) }
    private var earliest: Date { timestamp.addingTimeInterval(-60) }
    private var expiry: Date { timestamp.addingTimeInterval(300) }

    func warningChanges(after now: Date) -> [Date] {
      [earliest, expiry].filter { $0 > now }
    }

    func warning(at now: Date) -> String? {
      if now < earliest { return "Report time is ahead. Check the device clock." }
      if now >= expiry { return "Report out of date. Refresh or check the receiver." }
      return nil
    }

    func alert(at now: Date) -> String? {
      if let warning = warning(at: now) { return warning }
      return mode != .active || totals[.repair] != nil ? summary(previous: false).heading : nil
    }
  }

  let library: String
  let productionSystemV1: Snapshot

  private enum CodingKeys: CodingKey { case library, productionSystemV1 }
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    library = try fields.decode(String.self, forKey: .library)
    productionSystemV1 = try fields.decode(Snapshot.self, forKey: .productionSystemV1)
    guard DeskStore.valid(library), productionSystemV1.valid else {
      throw ReviewError("Invalid production report.")
    }
  }
}

struct DeskSystem: View {
  @ObservedObject var desk: ProductionDesk
  @Environment(\.scenePhase) private var phase
  private var activeLibrary: String? {
    phase == .active && desk.canSeeProductionSystem ? desk.doc?.id : nil
  }
  private var canRefresh: Bool {
    activeLibrary != nil && !desk.busy && desk.productionSystemRefresh == nil
  }
  private func refreshReport() async {
    guard canRefresh else { return }
    await desk.refreshProductionSystem()
  }
  @ScaledMetric(relativeTo: .caption) private var columnWidth: CGFloat = 86

  var body: some View {
    let now = Date.now
    let changes = desk.productionSystem?.productionSystemV1.warningChanges(after: now) ?? []
    TimelineView(.explicit([now] + changes)) { time in
      dashboard(at: max(time.date, .now))
    }
  }

  private func dashboard(at now: Date) -> some View {
    List {
      if desk.canSeeProductionSystem {
        if let issue = desk.systemIssue {
          VStack(alignment: .leading, spacing: 10) {
            Label(issue.text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            if issue.needsLibrary {
              Text("This checks the library and report without sending feedback.").font(.footnote)
              Button("Sync library and refresh", systemImage: "arrow.triangle.2.circlepath") {
                Task { await desk.syncProductionLibrary() }
              }.buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
                .disabled(!canRefresh)
              if desk.busy { ProgressView("Updating library…") }
            }
          }.listRowBackground(Color.panel)
        }
        if let report = desk.productionSystem, report.library == desk.doc?.id, desk.systemReportScopeIsCurrent {
          let snapshot = report.productionSystemV1
          let warning = snapshot.warning(at: now)
          let previous = warning != nil || desk.systemIssue != nil
          overview(snapshot, warning: warning, previous: previous)
          ForEach(snapshot.areas(completed: false), id: \.name) { area in
            Section {
              assignments(area, previous: previous)
            } header: {
              Text(verbatim: area.name).font(.headline).foregroundStyle(.primary).textCase(nil)
            }.listRowBackground(Color.panel)
          }
          if let returns = snapshot.returns, returns.count > 0 {
            Section {
              LabeledContent("Earlier editions", value: returns.prior.formatted())
              LabeledContent("Application unconfirmed", value: returns.unverified.formatted())
              LabeledContent("On hold", value: returns.held.formatted())
            } header: {
              Text(previous ? "Previous report · Saved responses" : "Saved responses")
            } footer: {
              Text("Production checks saved responses separately. No resubmission needed.")
            }.listRowBackground(Color.panel)
          }
          let history = snapshot.areas(completed: true)
          if !history.isEmpty {
            Section {
              DisclosureGroup(previous ? "Previous report · History" : "History") {
                ForEach(history, id: \.name) { area in
                  Text(verbatim: area.name).font(.headline)
                  assignments(area, previous: previous)
                }
              }
            }.listRowBackground(Color.panel)
          }
          let idle = snapshot.lanes.filter { $0.tasks.isEmpty }
          if !idle.isEmpty {
            Section {
              DisclosureGroup(previous ? "Previously idle" : "Idle work areas") {
                ForEach(idle, id: \.name) { area in Text(verbatim: area.name) }
              }
            }.listRowBackground(Color.panel)
          }
        } else if desk.productionSystemRefresh != nil {
          ProgressView("Checking production…").listRowBackground(Color.panel)
        } else if desk.systemIssue == nil {
          ContentUnavailableView("No production report", systemImage: "tray",
            description: Text("Refresh to try again. If the report is still unavailable, ask production to check the receiver."))
            .listRowBackground(Color.clear)
        }
      } else {
        ContentUnavailableView("Owner access required", systemImage: "lock",
          description: Text("Check this device’s pairing and permissions in Connection."))
          .listRowBackground(Color.clear)
      }
    }
    .listSectionSpacing(.compact).scrollContentBackground(.hidden).background(Color.ink)
    .scrollBounceBehavior(.always, axes: .vertical)
    .refreshable { await refreshReport() }
    .navigationTitle("Production status").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          Task { await refreshReport() }
        } label: {
          if desk.productionSystemRefresh != nil { ProgressView().controlSize(.small) }
          else { Label("Refresh", systemImage: "arrow.clockwise") }
        }
        .accessibilityLabel("Refresh production status")
        .disabled(!canRefresh)
      }
    }
    // The report is a separate, small read. Never start a review transfer here.
    .task(id: activeLibrary == nil ? nil : desk.systemIndexDigest) {
      guard let library = activeLibrary else { return }
      #if REVIEW_SMOKE && targetEnvironment(simulator)
      if ProcessInfo.processInfo.environment["REVIEW_SYSTEM"] == "fixture" {
        let source = URL.documentsDirectory.appendingPathComponent("production-system.json")
        if let data = try? DeskStore.bytes(source),
          let report = try? JSONDecoder().decode(ProductionReport.self, from: data),
          report.library == library {
          desk.productionSystem = report
        }
        return
      }
      if ProcessInfo.processInfo.environment["REVIEW_SYSTEM"] == "changed" {
        desk.clearProductionSystem(.libraryChanged)
        return
      }
      #endif
      await desk.monitorProductionSystem(library: library)
    }
  }

  private func overview(_ report: ProductionReport.Snapshot, warning: String?, previous: Bool) -> some View {
    let totals = report.totals
    return Section {
      VStack(alignment: .leading, spacing: 6) {
        if let warning {
          Label(warning, systemImage: "clock.badge.exclamationmark").foregroundStyle(.orange)
        }
        let summary = report.summary(previous: previous)
        Label(summary.heading, systemImage: summary.icon)
          .font(.headline).foregroundStyle(summary.color)
        if let detail = summary.detail {
          Text(detail).font(.subheadline)
        }
        Text("As of \(report.timestamp.formatted(date: .abbreviated, time: .standard))")
          .font(.footnote).foregroundStyle(.secondary)
      }
      if !report.lanes.isEmpty {
        VStack(alignment: .leading, spacing: 10) {
          Text(previous ? "Assignments by status · Previous report" : "Assignments by status")
            .font(.subheadline.weight(.medium))
          Text(report.returns == nil ? "An episode can have several assignments, including checks on saved responses." :
            "An episode can have several assignments. Saved responses are counted separately.")
            .font(.footnote).foregroundStyle(.secondary)
          LazyVGrid(columns: [GridItem(.adaptive(minimum: columnWidth))], spacing: 12) {
            ForEach(ProductionReport.Status.allCases, id: \.self) { state in
              let count = totals[state, default: 0]
              VStack(spacing: 2) {
                Text(count, format: .number).font(.title3.bold().monospacedDigit())
                  .foregroundStyle(count > 0 && !previous ? state.color : .secondary)
                Text(state.label).font(.caption)
              }.accessibilityElement(children: .ignore)
                .accessibilityLabel(previous ? "Previous report · " + state.label : state.label)
                .accessibilityValue(Text(count, format: .number))
            }
          }
        }.padding(.vertical, 4)
      }
    } footer: {
      let count = report.areas(completed: false).count
      if count > 0 {
        let label = previous ? "Previous report · Work areas" : "Work areas"
        Text("\(label) · \(count)").font(.subheadline.weight(.medium))
      }
    }.listRowBackground(Color.panel)
  }

  private func assignments(_ area: ProductionReport.Lane, previous: Bool) -> some View {
    ForEach(Array(area.tasks.enumerated()), id: \.offset) { _, task in
      assignment(task, previous: previous)
    }
  }

  private func assignment(_ task: ProductionReport.Group, previous: Bool) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      let status = previous ? "Previous report · " + task.state.label : task.state.label
      Label("\(status) · \(task.count)", systemImage: task.state.icon)
        .font(.subheadline.bold()).foregroundStyle(previous ? Color.secondary : task.state.color)
      Text(verbatim: task.title)
      if !previous && task.state != .complete {
        Text("Next · \(task.next)").font(.subheadline).foregroundStyle(.secondary)
      }
    }.padding(.vertical, 4).accessibilityElement(children: .combine)
  }
}
