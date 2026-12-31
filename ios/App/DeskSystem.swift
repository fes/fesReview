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

    var timestamp: Date { Date(timeIntervalSince1970: Double(checked)) }
    func warning(at now: Date) -> String? {
      let age = now.timeIntervalSince(timestamp)
      if age < -60 { return "Report time is ahead. Check the device clock." }
      if age >= 300 { return "Report out of date. Refresh or check the receiver." }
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
    List {
      if desk.canSeeProductionSystem {
        if let issue = desk.systemIssue {
          Label(issue, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange).listRowBackground(Color.panel)
        }
        if let report = desk.productionSystem, report.library == desk.doc?.id, desk.systemReportScopeIsCurrent {
          let snapshot = report.productionSystemV1
          overview(snapshot)
          ForEach(snapshot.lanes, id: \.name) { worker in
            Section {
              if worker.tasks.isEmpty {
                Label("Idle", systemImage: "pause.circle").foregroundStyle(.secondary)
              }
              ForEach(Array(worker.tasks.enumerated()), id: \.offset) { _, task in
                assignment(task)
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

  private func overview(_ report: ProductionReport.Snapshot) -> some View {
    let totals = report.totals
    return Section {
      VStack(alignment: .leading, spacing: 6) {
        TimelineView(.periodic(from: .now, by: 15)) { time in
          let warning = report.warning(at: time.date)
          VStack(alignment: .leading, spacing: 6) {
            if let warning {
              Label(warning, systemImage: "clock.badge.exclamationmark").foregroundStyle(.orange)
            }
            let previous = warning != nil || desk.systemIssue != nil || desk.productionSystemRefresh != nil
            Group {
              switch report.mode {
              case .active: Label(previous ? "Last reported active" : "System active", systemImage: "waveform.path.ecg")
                .foregroundStyle(previous ? Color.secondary : Color.accent)
              case .paused: Label(previous ? "Last reported paused" : "System paused", systemImage: "pause.circle").foregroundStyle(.orange)
              case .degraded: Label(previous ? "Last reported degraded" : "System degraded", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
              }
            }.font(.headline)
            Text("Last report · \(report.timestamp.formatted(date: .abbreviated, time: .standard))")
              .font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
      if report.lanes.isEmpty {
        Group {
          switch report.mode {
          case .active: Text("No workers reported")
          case .paused: Text("Ask production when work can resume.")
          case .degraded: Text("Ask production to check the receiver.")
          }
        }.foregroundStyle(.secondary)
      } else {
        VStack(alignment: .leading, spacing: 10) {
          Text("Assignments by status").font(.subheadline.weight(.medium))
          LazyVGrid(columns: [GridItem(.adaptive(minimum: columnWidth))], spacing: 12) {
            ForEach(ProductionReport.Status.allCases, id: \.self) { state in
              let count = totals[state, default: 0]
              VStack(spacing: 2) {
                Text(count, format: .number).font(.title3.bold().monospacedDigit())
                  .foregroundStyle(count > 0 ? state.color : .secondary)
                Text(state.label).font(.caption)
              }.accessibilityElement(children: .combine)
            }
          }
        }.padding(.vertical, 4)
      }
    } footer: {
      if !report.lanes.isEmpty {
        Text("Workers · \(report.lanes.count)").font(.subheadline.weight(.medium))
      }
    }.listRowBackground(Color.panel)
  }

  private func assignment(_ task: ProductionReport.Group) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Label("\(task.state.label) · \(task.count)", systemImage: task.state.icon)
        .font(.subheadline.bold()).foregroundStyle(task.state.color)
      Text(verbatim: task.title)
      Text("Next · \(task.next)").font(.subheadline).foregroundStyle(.secondary)
    }.padding(.vertical, 4).accessibilityElement(children: .combine)
  }
}
