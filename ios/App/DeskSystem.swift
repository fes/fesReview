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

  struct Snapshot: Decodable {
    let checked: Int
    let mode: Mode
    let lanes: [Lane]

    var valid: Bool {
      func label(_ value: String, limit: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
          value.unicodeScalars.count <= limit &&
          value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
      }
      return (1...253402300799).contains(checked) && (mode == .active || lanes.isEmpty) &&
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
        guard !lanes.isEmpty else { return (heading + "No workers reported", "questionmark.circle", nil, .secondary) }
        let counts = totals
        let running = counts[.running] != nil
        let detail: String?
        if counts[.repair] != nil {
          detail = "See the repair steps below."
        } else if counts[.queued] != nil {
          detail = counts[.waiting] == nil ? "Queued work has no confirmed pickup." :
            "Queued work has no confirmed pickup. Waiting work depends on another step."
        } else if counts[.waiting] != nil {
          detail = "Waiting work depends on another step. See the waiting assignments below."
        } else if counts[.review] != nil {
          detail = "See the review assignments below."
        } else {
          detail = nil
        }
        let repair = counts[.repair] != nil
        let title = running ? "Running tasks reported" : "No running tasks reported"
        return (heading + title, repair ? "exclamationmark.triangle" : (running ? "play.circle" : "tray"),
          previous ? nil : detail, previous ? .secondary : (repair ? .orange : (running ? .accent : .secondary)))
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
          Label(issue, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange).listRowBackground(Color.panel)
        }
        if let report = desk.productionSystem, report.library == desk.doc?.id, desk.systemReportScopeIsCurrent {
          let snapshot = report.productionSystemV1
          let warning = snapshot.warning(at: now)
          let previous = warning != nil || desk.systemIssue != nil
          overview(snapshot, warning: warning, previous: previous)
          ForEach(snapshot.lanes, id: \.name) { worker in
            Section {
              if worker.tasks.isEmpty {
                Label(previous ? "Previously idle" : "Idle", systemImage: "pause.circle").foregroundStyle(.secondary)
              }
              ForEach(Array(worker.tasks.enumerated()), id: \.offset) { _, task in
                assignment(task, previous: previous)
              }
            } header: {
              Text(verbatim: worker.name).font(.headline).foregroundStyle(.primary).textCase(nil)
            }.listRowBackground(Color.panel)
          }
        } else if desk.productionSystemRefresh != nil {
          ProgressView("Checking production…").listRowBackground(Color.panel)
        } else {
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
    .navigationTitle("Production status").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          Task { await desk.refreshProductionSystem() }
        } label: {
          if desk.productionSystemRefresh != nil { ProgressView().controlSize(.small) }
          else { Label("Refresh", systemImage: "arrow.clockwise") }
        }
        .accessibilityLabel("Refresh production status")
        .disabled(activeLibrary == nil || desk.productionSystemRefresh != nil)
      }
    }
    // The report is a separate, small read. Never start a review transfer here.
    .task(id: activeLibrary) {
      guard let library = activeLibrary else { return }
      while !Task.isCancelled && library == activeLibrary {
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
        #endif
        await desk.refreshProductionSystem()
        do { try await Task.sleep(for: .seconds(45)) } catch { return }
      }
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
          Text("An episode can have several assignments, including checks on saved responses.")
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
      if !report.lanes.isEmpty {
        let label = previous ? "Previous report · Workers" : "Workers"
        Text("\(label) · \(report.lanes.count)").font(.subheadline.weight(.medium))
      }
    }.listRowBackground(Color.panel)
  }

  private func assignment(_ task: ProductionReport.Group, previous: Bool) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      let status = previous ? "Previous report · " + task.state.label : task.state.label
      Label("\(status) · \(task.count)", systemImage: task.state.icon)
        .font(.subheadline.bold()).foregroundStyle(previous ? Color.secondary : task.state.color)
      Text(verbatim: task.title)
      if !previous {
        Text("Next · \(task.next)").font(.subheadline).foregroundStyle(.secondary)
      }
    }.padding(.vertical, 4).accessibilityElement(children: .combine)
  }
}
