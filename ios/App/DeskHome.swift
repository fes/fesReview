import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

// Counts and search results change independently of the reviewer's layout.
// Keep imported production and episode names out of preference keys.
struct DeskSection<Content: View>: View {
  @AppStorage var expanded: Bool
  let title: String
  let nested: Bool
  @ViewBuilder let content: () -> Content

  init(_ library: String, _ section: String, _ title: String, nested: Bool = false,
       @ViewBuilder content: @escaping () -> Content) {
    let key = "desk.section." + DeskStore.hash(Data("\(library):\(section)".utf8))
    _expanded = AppStorage(wrappedValue: !nested, key)
    self.title = title
    self.nested = nested
    self.content = content
  }

  var body: some View {
    if nested {
      DisclosureGroup(title, isExpanded: $expanded, content: content)
    } else {
      Section {
        if expanded { content() }
      } header: {
        Button { expanded.toggle() } label: {
          HStack {
            Text(title).multilineTextAlignment(.leading)
            Spacer()
            Image(systemName: expanded ? "chevron.down" : "chevron.forward")
              .foregroundStyle(Color.accent).accessibilityHidden(true)
          }.frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
      }.listRowBackground(Color.panel)
    }
  }
}

struct DeskSyncToolbar: ToolbarContent {
  @ObservedObject var desk: ProductionDesk

  var body: some ToolbarContent {
    ToolbarItem(placement: .topBarTrailing) {
      Button { Task { await desk.sync() } } label: {
        if desk.busy { ProgressView().controlSize(.small) }
        else { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
      }
      .accessibilityLabel("Sync")
      .disabled(desk.busy)
    }
  }
}

struct DeskHome: View {
  @ObservedObject var desk: ProductionDesk
  let openReview: (URL) -> Void
  @StateObject private var ideas = IdeaStore()
  @State private var showingIdeas = false
  @Environment(\.scenePhase) private var appPhase
  private var ideaReplies: Int { ideas.data.ideas.filter(\.needsReply).count }
  @Environment(\.dismiss) private var dismiss
  @State private var picking = false
  @State private var choosingRoot = false
  @State private var connection = false
  @State private var showingSystem = false
  @State private var pairingCode = ""
  @State private var recoveryError: String?
  @State private var showPairingID = false
  @State private var confirmation: String?
  @State private var confirmingLibrary = ""
  @State private var openingIndex = false
  @State private var choosingFeedback = false
  @State private var explainFeedback = false
  @State private var pickingMedia = false
  @State private var loadingItem: DeskItem?
  @State private var exporting = false
  @State private var exportingRemoved = false
  @State private var show = ""
  @State private var category = "All"
  @State private var activityTime = Date()
  private func phase(_ item: DeskItem) -> DeskActivity.Display {
    desk.productionPhase(item, at: activityTime)
  }
  private var phases: [DeskActivity.Display] {
    guard desk.doc?.activity?.isEmpty == false || desk.doc?.productionWork?.isEmpty == false ||
      desk.doc?.executionV1?.isEmpty == false else { return [.unknown] }
    return DeskActivity.Display.allCases.filter { $0 != .stale }
  }
  @ViewBuilder private var productionSummary: some View {
    let counts = Dictionary(grouping: waiting, by: phase)
    Text("Production tasks by status").font(.caption).foregroundStyle(.secondary)
    ForEach(phases, id: \.self) { state in
      if let rows = counts[state] {
        Button { connection = false; browse("", state.rawValue) } label: {
          HStack {
            Label(state.rawValue, systemImage: state.icon)
            Spacer()
            Text(String(rows.count)).monospacedDigit()
            Image(systemName: "chevron.right").font(.caption)
          }
        }.foregroundStyle(state == .stalled || state == .stale || state == .repair ? Color.orange : Color.accent)
          .accessibilityLabel("\(state.rawValue), \(rows.count)")
      }
    }
    if let reported = desk.doc?.reported {
      VStack(alignment: .leading, spacing: 4) {
        Text("Service report · " + Date(timeIntervalSince1970: Double(reported))
          .formatted(date: .abbreviated, time: .shortened))
        if let seen = desk.doc?.workerSeen {
          Text("Last automated job · " + Date(timeIntervalSince1970: Double(seen))
            .formatted(date: .abbreviated, time: .shortened))
        } else {
          Text("No automated job reported")
        }
      }.font(.caption).foregroundStyle(.secondary)
    }
  }
  private var shows: [String] { Set(items.map(\.show).filter { !$0.isEmpty }).sorted() }
  private var requests: [String: DeskRequest] { desk.doc?.requests ?? [:] }
  private var indexed: Bool { desk.doc?.work != nil }
  private var waiting: [DeskItem] {
    let lookup = requests
    return latest.filter { lookup[$0.id]?.state == .waiting }
  }
  private func browse(_ title: String, _ group: String = "All") {
    show = title
    category = group
    filter = ""
    tab = 1
  }
  @State private var disconnect = false
  @State private var confirmStop = false
  @State private var tab = 0
  @AppStorage("desk.personalArchive.v1") private var storedArchive = ""
  @State private var visibleArchives: Set<String> = []
  private var archive: DeskArchive {
    DeskArchive(libraryID, stored: storedArchive, automatic: desk.auditions.earlier)
  }
  @State private var arranging = false
  @State private var filter = ""
  @State private var noteFilter = ""
  @State private var managing = false
  @State private var nativeDrive = false
  @State private var drive = false
  @State private var login = DriveLogin()
  @State private var library = ""
  private var libraryID: String { desk.doc?.id ?? "" }
  private var items: [DeskItem] { desk.doc?.visibleItems ?? [] }
  private var latest: [DeskItem] { desk.doc?.latest ?? [] }
  private func submitted(_ item: DeskItem) -> Bool {
    if item.isCheckpoint { return desk.checkpointEvent(item) != nil }
    return item.soundNotes && desk.soundEvent(item) != nil
  }
  private var due: [DeskItem] {
    (desk.doc?.assigned(desk.notes, author: ProductionDesk.author, rejected: desk.rejectedDecision) ?? []).filter {
      !submitted($0)
    }
  }
  private var pending: [DeskItem] { due.filter { !desk.decisionRestricted($0) } }
  func overviews(_ doc: DeskManifest, workOnly: Bool, filtered: Bool) -> [DeskOverview] {
    let lookup = doc.requests
    let assigned = Set(due.map(\.id))
    let active = Set(pending.map(\.id))
    let last = UserDefaults.standard.string(forKey: "last." + doc.id).flatMap { doc.resumable($0) }
    let phasesByID = Dictionary(uniqueKeysWithValues: waiting.map { ($0.id,phase($0)) })
    return DeskEpisode.collect(doc, desk.notes).compactMap { episode -> DeskOverview? in
      if filtered && !show.isEmpty && episode.scope.show != show { return nil }
      let rows = episode.current
      if episode.all.isEmpty { return nil }
      let applicable = rows.filter { active.contains($0.id) }
      let denied = rows.filter { assigned.contains($0.id) && !active.contains($0.id) }
      let waiting = rows.filter { phasesByID[$0.id] != nil }
      let saved = episode.contents(requests: lookup, assigned: assigned, author: ProductionDesk.author) {
        submitted($0)
      }.submissions
      let follow = !episode.verifications.isEmpty
      let resume = rows.contains { $0.id == last?.id && ($0.decisionMode == nil || desk.decisionStatus($0) == nil) }
      let board = waiting.compactMap { desk.storyboardReview($0)?.title }.first
      var lane: DeskActivity.Display = .unknown
      let status: String
      var focus: DeskNextStep?
      let parent = DeskOverview.waitingLane(waiting.compactMap { phasesByID[$0.id] }).flatMap { state in
        waiting.first { phasesByID[$0.id] == state }
      }
      let next = parent.flatMap { desk.nextStep(for: $0, at: activityTime) }
      var reportedDue: Int?
      if !applicable.isEmpty {
        lane = .review
        if let first = applicable.first, applicable.count == 1 {
          let label = lookup[first.id]?.label
          let task = label == "Review" ? first.title : label ?? first.title
          focus = next?.target?.id == first.id ? next : DeskNextStep(lane: .review,
            status: task, detail: first.title, target: first)
          status = focus?.status ?? first.title
        } else {
          status = "\(applicable.count) reviews due"
          focus = DeskNextStep(lane: lane, status: status, detail: applicable[0].title, target: applicable[0])
        }
      } else if follow {
        lane = .review
        status = "Ready to verify"
      } else if let summary = desk.waitingSummary(doc, waiting, phasesByID) {
        lane = summary.lane
        status = summary.status
        reportedDue = summary.due
        if let parent {
          if workOnly, waiting.count == 1, let card = next?.target ?? doc.reviewTarget(parent), card.isCheckpoint,
            DeskScope(card) != episode.scope, doc.requests[card.id]?.state == .action,
            saved.isEmpty, denied.isEmpty {
            // Show the shared decision once. Browse still links every participating episode.
            return nil
          }
          let detail = summary.lane == .stalled || summary.lane == .unknown
            ? "Open production details to check the issue or send a follow-up."
            : summary.lane == .sent ? "Sync for the latest response." : ""
          focus = next ?? DeskNextStep(lane: lane, status: status, detail: detail, target: parent)
        }
      } else if !denied.isEmpty {
        lane = .access
        status = "Access needed"
        focus = DeskNextStep(lane: lane, status: status, detail: "Check your pairing and reviewer role.", target: nil)
      } else if let item = saved.first {
        lane = .sent
        status = desk.checkpointEvent(item).map { desk.transferStatus($0) } ?? desk.decisionStatus(item) ?? "Saved · Sync for status"
        focus = DeskNextStep(lane: lane, status: status, detail: "Sync for the latest response.", target: item)
      } else if resume {
        lane = .review
        status = "Continue reviewing"
        focus = DeskNextStep(lane: lane, status: status, detail: "", target: last)
      } else {
        if workOnly { return nil }
        status = rows.isEmpty ? "Previous reviews" : "\(rows.count) current " + (rows.count == 1 ? "item" : "items")
      }
      var matches = Set<String>()
      if filtered && (category != "All" || !filter.isEmpty) {
        let history = Set(episode.history.map(\.id))
        for item in episode.all {
          if category == "Assigned to me" && !active.contains(item.id) { continue }
          if let target = DeskActivity.Display(rawValue: category), phasesByID[item.id] != target { continue }
          if category == "Waiting" && phasesByID[item.id] == nil { continue }
          if category == "History" && !history.contains(item.id) { continue }
          if category == "Current" && history.contains(item.id) { continue }
          if filter.isEmpty || [item.path, item.title, item.kind, item.details, item.reviewAccess?.access.label ?? "",
              lookup[item.id]?.label ?? ""].joined(separator: " ").localizedCaseInsensitiveContains(filter)
              || item.blocks.contains(where: { $0.text.localizedCaseInsensitiveContains(filter) }) {
            matches.insert(item.id)
          }
        }
        if matches.isEmpty { return nil }
      }
      let badge = DeskOverview.badge(board: board, denied: !denied.isEmpty, lane: lane,
                                     due: reportedDue, at: activityTime)
      return DeskOverview(episode: episode, lane: lane, status: status, badge: badge, matches: matches, focus: focus)
    }
  }

  private func summary(_ info: DeskOverview) -> some View {
    let episode = info.episode
    let alert = [.stale, .stalled, .repair, .access].contains(info.lane)
    return NavigationLink(value: episode.route()) {
      VStack(alignment: .leading, spacing: 5) {
        if !episode.scope.caption.isEmpty {
          Text(episode.scope.caption).font(.caption).foregroundStyle(.secondary)
        }
        Text(episode.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
        if let next = info.focus {
          let cardTitle = next.target.flatMap { $0.isCheckpoint && $0.title != episode.title ? $0.title : nil }
          DeskStepLabel(lane: next.lane, status: next.status == episode.title ? "" : next.status,
                        detail: cardTitle ?? "", compact: true)
            .foregroundStyle(alert ? Color.orange : Color.accent)
        } else {
          Label(info.status, systemImage: info.lane == .unknown ? "rectangle.stack" : info.lane.icon)
            .font(.subheadline.weight(.medium)).foregroundStyle(Color.accent)
        }
        if let badge = info.badge { Text(badge).font(.caption).foregroundStyle(.secondary) }
      }.padding(.vertical, 4)
    }.accessibilityHint("Open work, assets, notes and history")
  }

  @ViewBuilder private var catalogControls: some View {
    HStack {
      Menu {
        Button("All productions") { show = "" }
        ForEach(shows, id: \.self) { name in Button(name) { show = name } }
      } label: {
        Label(show.isEmpty ? "All productions" : show, systemImage: "rectangle.stack")
      }
      Spacer()
      if indexed {
        Menu {
          ForEach(["All", "Assigned to me", "Current", "Waiting", "History"] + phases.filter { $0 != .unknown }.map(\.rawValue), id: \.self) { name in
            Button(name) { category = name }
          }
        } label: {
          Label(category, systemImage: "line.3.horizontal.decrease.circle")
        }
      }
    }.buttonStyle(.borderless).listRowBackground(Color.panel)
    TextField("Find a title, episode or format", text: $filter).listRowBackground(Color.panel)
  }
  private func browseCategories(filtered: Bool) -> [DeskCategory] {
    guard let doc = desk.doc else { return [] }
    let entries = overviews(doc, workOnly: false, filtered: filtered)
    let sections = Dictionary(grouping: entries, by: { $0.episode.scope.show })
    return sections.keys.sorted().map { name in
      let rows = sections[name] ?? []
      let title = name.isEmpty ? "Shared assets" : name
      return .init("browse.series." + name, "\(title) · \(rows.count)", .episodes(rows))
    }
  }
  private func feedbackCategories(filtered: Bool) -> [DeskCategory] {
    let lookup = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    let matches = desk.notes.filter { event in
      guard let item = lookup[event.item] else { return false }
      return !filtered || noteFilter.isEmpty || [item.path, item.title, event.text].contains {
        $0.localizedCaseInsensitiveContains(noteFilter)
      }
    }
    let sections = Dictionary(grouping: matches) { event in
      let path = lookup[event.item]?.path ?? ""
      return path.isEmpty ? "Shared assets" : path
    }
    // Keep recent feedback first, both between episodes and within each episode.
    let names = sections.keys.sorted {
      let a = sections[$0]?.first?.created ?? 0
      let b = sections[$1]?.first?.created ?? 0
      return a == b ? $0 < $1 : a > b
    }
    return names.map { name in
      let rows = sections[name] ?? []
      return DeskCategory("notes.path." + name, "\(name) · \(rows.count)", .events(rows))
    }
  }
  private func workCategories(_ doc: DeskManifest) -> [DeskCategory] {
    let entries = overviews(doc, workOnly: true, filtered: false)
    var rows = [DeskCategory]()
    func add(_ key: String, _ title: String, _ states: [DeskActivity.Display]) {
      let group = entries.filter { states.contains($0.lane) }
      if !group.isEmpty { rows.append(.init(key, "\(title) · \(group.count)", .episodes(group))) }
    }
    add("work.due","Needs your review",[.review,.listener,.research])
    add("work.attention","Needs follow-up",[.stale,.stalled,.repair])
    add("work.access","Access needed",[.access])
    add("work.saved","Submissions",[.sent])
    add("work.production","With production",[.running,.checking,.queued,.production,.unknown])
    if rows.isEmpty { rows.append(.init("work.due","My Work",.due)) }
    if ideaReplies > 0 || !ideas.inbox.isEmpty { rows.append(.init("work.ideas","Ideas",.ideas)) }
    return rows
  }
  @ViewBuilder private func categoryRows(_ category: DeskCategory) -> some View {
    switch category.rows {
    case .ideas:
      Button { showingIdeas = true } label: {
        Label("Ideas · \(ideas.inbox.count) in Inbox · \(ideaReplies) to answer", systemImage: "lightbulb")
      }.listRowBackground(Color.panel)
    case .due:
      Text("No reviews need your attention.").foregroundStyle(.secondary)
      Button("Browse the library", systemImage: "books.vertical") { browse("") }
    case .events(let rows):
      DeskSection(libraryID, category.key, category.title) {
        ForEach(rows) { entry($0, fromInbox: true) }
      }
    case .episodes(let rows):
      DeskSection(libraryID, category.key, category.title) {
        ForEach(rows) { summary($0) }
      }
    }
  }

  private func productionButton(_ doc: DeskManifest) -> some View {
    let now = Date.now
    let snapshot = desk.systemReportScopeIsCurrent ? desk.productionSystem?.productionSystemV1 : nil
    let changes = snapshot?.warningChanges(after: now) ?? []
    let library = appPhase == .active && !showingSystem && desk.usesDrive ? doc.id : nil
    let repair = doc.executionV1?.values.contains(where: \.needsRepair) == true
    return TimelineView(.explicit([now] + changes)) { time in
      let alert = snapshot?.alert(at: max(time.date, .now))
      let fallback = repair && alert != "Production needs repair" ? "Production needs repair" : nil
      let warnings = [desk.systemIssue?.text, alert, fallback].compactMap { $0 }
      let warning = !warnings.isEmpty
      Button { showingSystem = true } label: {
        Label("Production", systemImage: warning ? "exclamationmark.triangle.fill" : "cpu")
          .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
          .foregroundStyle(warning ? Color.orange : Color.accent)
      }.accessibilityValue(warnings.joined(separator: " · "))
        .accessibilityHint("Show work areas, queues and saved responses")
    }
    .task(id: library == nil ? nil : desk.systemIndexDigest) {
      guard let library else { return }
      await desk.monitorProductionSystem(library: library)
    }
  }

  var body: some View {
    NavigationStack(path: $desk.path) {
      VStack(spacing: 6) {
        if desk.importingAudio {
          ProgressView("Saving review audio…")
        } else if let message = desk.audioImportMessage {
          HStack {
            Text(message).font(.footnote)
            Button("Dismiss") { desk.audioImportMessage = nil }
          }.padding(.horizontal)
        }
        if let doc = desk.doc {
          HStack {
            Button { connection = true } label: {
              Label(desk.syncSummary, systemImage: desk.paired ? "checkmark.shield" : "link")
                .font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(desk.pending > 0 || desk.indexIssue != nil || desk.sendIssue != nil ||
                  (desk.indexOnly && !desk.paired) ? Color.orange : Color.secondary)
            }.accessibilityHint("Show connection and pairing settings")
              .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            if desk.canSeeProductionSystem { productionButton(doc) }
          }.padding(.horizontal)
          Picker("Section", selection: $tab) {
            Text("My Work").tag(0)
            Text("Browse").tag(1)
            Text("Notes").tag(2)
          }.pickerStyle(.segmented).padding(.horizontal)
          let categories = tab == 0 ? workCategories(doc) : tab == 1 ? browseCategories(filtered: true) : feedbackCategories(filtered: true)
          DeskCategoryList(library: doc.id, tab: tab, categories: categories, arranging: $arranging,
            refresh: { [desk] in await desk.sync() }, all: {
            tab == 0 ? categories : tab == 1 ? browseCategories(filtered: false) : feedbackCategories(filtered: false)
          }) {
            if tab == 1 {
              catalogControls
              if categories.isEmpty { Text("No matching items").foregroundStyle(.secondary) }
            } else if tab == 2 {
              TextField("Search feedback, titles or episodes", text: $noteFilter).listRowBackground(Color.panel)
              if categories.isEmpty {
                Text(noteFilter.isEmpty ? "No feedback yet." : "No matching feedback").listRowBackground(Color.panel)
              }
            }
          } row: { categoryRows($0) }
          .id("\(doc.id).\(tab)")
        } else {
          Spacer()
          Image(systemName: "rectangle.stack").font(.system(size: 54)).foregroundStyle(Color.accent)
          Text("Your production library").font(.title2.bold()).padding(.top)
          Button("Connect Google Drive", systemImage: "cloud") { nativeDrive = true }
            .buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
          Button("Go to Files for a video or review package", systemImage: "film") { dismiss() }
            .accessibilityHint("Return to the local library to open a file.")
          Divider().padding(.vertical, 6)
          Text("Using a shared folder? Choose the folder containing production.json, or open that file directly.")
            .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 310).padding()
          Button("Connect review folder", systemImage: "folder") { choosingRoot = true }
          Button("Open production.json", systemImage: "doc") { openingIndex = true }
          Button("Other connections") { connection = true }
          if desk.busy { ProgressView() }
          Spacer()
        }
      }.frame(maxWidth: .infinity).background(Color.ink)
        .navigationTitle(desk.doc?.title ?? "Productions").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Files") { dismiss() } }
          if let doc = desk.doc {
            ToolbarItem(placement: .principal) {
              Text(doc.title).font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityAddTraits(.isHeader)
            }
          }
          ToolbarItem(placement: .topBarTrailing) {
            Button("Ideas", systemImage: "lightbulb") { showingIdeas = true }.labelStyle(.titleAndIcon)
          }
          ToolbarItem(placement: .topBarTrailing) {
            Menu {
              if desk.doc != nil {
                Button("Reorder Categories", systemImage: "arrow.up.arrow.down") { arranging = true }
              }
              Button("Open library", systemImage: "doc") { openingIndex = true }
              Button("Connection", systemImage: "gearshape") { connection = true }
              if let me = desk.autoLink?.identifier, desk.doc?.administration?.admins.contains(me) == true, desk.paired {
                Button("Users & Permissions", systemImage: "person.2") { managing = true }
              }
              if desk.pending > 0 {
                Button("Export feedback", systemImage: "square.and.arrow.up") { exporting = true }
              }
              let others = desk.libraries.filter { $0.id != desk.doc?.id }
              if !others.isEmpty {
                Menu("Switch library") {
                  ForEach(others, id: \.id) { d in
                    Button(d.title) {
                      desk.select(d.id)
                      Task { await desk.sync(quiet: true) }
                    }
                  }
                }
              }
            } label: {
              Image(systemName: "ellipsis.circle")
            }.disabled(desk.busy)
          }
          if desk.doc != nil { DeskSyncToolbar(desk: desk) }
        }
        .onAppear {
          ideas.refresh()
          #if REVIEW_SMOKE && targetEnvironment(simulator)
          if let selected = ProcessInfo.processInfo.environment["REVIEW_DESK_TAB"].flatMap(Int.init) {
            tab = (0...2).contains(selected) ? selected : 0
            connection = ProcessInfo.processInfo.environment["REVIEW_CONNECTION"] != nil
            showingSystem = ProcessInfo.processInfo.environment["REVIEW_SYSTEM"] != nil
            arranging = ProcessInfo.processInfo.environment["REVIEW_REORDER"] != nil
            if let itemID = ProcessInfo.processInfo.environment["REVIEW_EPISODE"],
               let doc = desk.doc, let episode = DeskEpisode.collect(doc, desk.notes).first(where: {
                 $0.all.contains(where: { $0.id == itemID })
               }) {
              desk.path = [episode.route(note: ProcessInfo.processInfo.environment["REVIEW_NOTE"] ?? "")]
            }
          }
          if ProcessInfo.processInfo.environment["REVIEW_IDEAS"] != nil { showingIdeas = true }
          #endif
        }
        .onChange(of: appPhase) { _, value in if value == .active { ideas.refresh() } }
        .navigationDestination(isPresented: $showingIdeas) {
          IdeaInbox(store: ideas, shows: shows, review: openReview, section: ideaReplies > 0 ? 2 : 0)
        }
        .navigationDestination(isPresented: $managing) {
          if let me = desk.autoLink?.identifier { PermissionSettings(desk: desk, me: me) }
        }
        .navigationDestination(isPresented: $showingSystem) { DeskSystem(desk: desk) }
        .navigationDestination(isPresented: $connection) { connectionSettings }
        .navigationDestination(for: String.self) { id in
          if id.hasPrefix("episode:"), let doc = desk.doc {
            episodeView(id, doc)
          } else if let item = items.first(where: { $0.id == id }) {
            if item.isCheckpoint {
              CheckpointReview(desk: desk, item: item)
                .id([libraryID, item.id, String(item.revision), desk.autoLink?.identifier ?? ""])
            } else if item.soundNotes {
              SoundNotesReview(desk: desk, item: item).id(item.id)
            } else {
              DeskReview(desk: desk, item: item, connectionView: { AnyView(connectionSettings) }).id(item.id)
            }
          } else {
            ContentUnavailableView {
              Label("Review removed", systemImage: "tray")
            } description: {
              Text("This copy is no longer in the library. Unsent feedback is kept in Connection.")
            } actions: {
              Button("Back to library") { desk.path = [] }
            }
          }
        }
    }
    .activityClock(desk.doc, time: $activityTime)
    .onChange(of: desk.doc?.id) { _, _ in
      connection = false
      showingSystem = false
      arranging = false
      pairingCode = ""
      show = ""
      category = "All"
      tab = 0
      filter = ""
      noteFilter = ""
    }
    .alert("Enable Auto-Send?", isPresented: $explainFeedback) {
      Button("Choose feedback file") { choosingFeedback = true }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Choose this device’s -feedback.json file beside production.json. This sends your pending and future feedback, including attachments, when you sync. Background Sync can also send them while you’re away. Use a different file on each device. Confirm the pairing ID with the operator to enable automatic processing.")
    }
    .fileImporter(isPresented: $choosingFeedback, allowedContentTypes: [.json]) { result in
      if case .success(let url) = result { Task { await desk.connectFeedback(url) } }
      else if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
        desk.error = error.localizedDescription
      }
    }
    .sheet(isPresented: $choosingRoot) {
      ReviewFilePicker(mode: .folder, library: desk.doc?.id) { url in
        choosingRoot = false
        if let url { Task { await desk.sync(libraryFolder: url) } }
      }
    }
    .fileImporter(isPresented: $openingIndex, allowedContentTypes: [.json]) { result in
      if case .success(let url) = result {
        Task { await desk.sync(index: url) }
      } else if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
        desk.error = error.localizedDescription
      }
    }
    .sheet(isPresented: $exporting) { DeskExport(files: desk.outgoing) }
    .sheet(isPresented: $exportingRemoved) { DeskExport(files: desk.removedFiles) }
    .alert(item: $desk.missing) { item in
      let names = item.media.filter {
        !FileManager.default.fileExists(atPath: desk.file($0.file).path)
      }
      .map { String($0.file.prefix(10)) + "…" + String($0.file.suffix(4)) }.joined(separator: "\n")
      return Alert(
        title: Text("Select review media"),
        message: Text(
          "For automatic access, use Connection → Connect review folder. Or choose the matching files now.\n" + names
        ),
        primaryButton: .default(Text("Choose files")) {
          loadingItem = item
          pickingMedia = true
        }, secondaryButton: .cancel())
    }
    .fileImporter(
      isPresented: $pickingMedia, allowedContentTypes: [.data], allowsMultipleSelection: true
    ) { result in
      if let item = loadingItem, case .success(let urls) = result {
        Task { await desk.attachMedia(urls, to: item) }
      }
    }

    .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
      do {
        let folder = try result.get()
        Task { await desk.sync(folder: folder) }
      } catch {
        if (error as? CocoaError)?.code != .userCancelled {
          desk.error = error.localizedDescription
        }
      }
    }
    .confirmationDialog("Stop Auto-Send?", isPresented: $confirmStop, titleVisibility: .visible) {
      Button("Stop sending now", role: .destructive) { desk.stopSending() }
    } message: { Text(pairingWarning) }
    .confirmationDialog(
      "Disconnect this production?", isPresented: $disconnect, titleVisibility: .visible
    ) {
      if desk.pending > 0 {
        Button("Export pending feedback") { exporting = true }
      }
      Button("Disconnect", role: .destructive) { desk.disconnect() }.disabled(desk.busy)
    } message: {
      Text(
        (desk.pending > 0 ? "Awaiting receipt · \(desk.pending). " : "")
          + "Local reviews and pending notes stay on this device. "
          + (desk.pairingPending ? pairingWarning : "Reconnect only to the intended destination.")
      )
    }
    .sheet(isPresented: $nativeDrive) { DriveSetup(desk: desk) }
    .alert("App-created Drive exchange", isPresented: $drive) {
      TextField("Authorized review folder ID", text: $library).textInputAutocapitalization(.never)
      Button("Cancel", role: .cancel) {}
      Button("Sign in") {
        Task {
          do {
            let connection = try await login.signIn(library)
            await desk.sync(drive: connection)
          } catch { desk.error = error.localizedDescription }
        }
      }
    } message: {
      Text(
        "Use a folder prepared by your studio’s Drive connection. Only feedback for this production will be sent."
      )
    }
    .alert("Production", isPresented: .constant(desk.error != nil)) {
      Button("OK") { desk.error = nil }
    } message: {
      Text(desk.error ?? "")
    }
  }
  private var pairingWarning: String {
    "Stopping future sends cannot recall a pairing request already uploaded. It can still grant access for up to ten minutes after confirmation. Check the other device or contact the operator."
  }
  private func recoverySection(_ info: DeskRecovery) -> some View {
    let pending = desk.recoveryPending(info.token)
    return Section {
      if info.state != .ready {
        Text("Last attempt · \(Date(timeIntervalSince1970: Double(info.checked)).formatted())")
          .font(.footnote)
        switch info.state {
        case .checked: Text("Status checked for \(info.shows) productions. See My Work for outstanding decisions.")
        case .attention: Text("\(info.failed) of \(info.shows) production checks failed. Ask the operator to inspect the service report.")
        case .interrupted: Text("The check was interrupted. A new request is available.")
        case .expired: Text("The request expired before it ran. You can try again.")
        case .ready: EmptyView()
        }
      }
      if pending {
        Text("Request saved. Sync for the result. If it stays pending, ask the operator to check the receiver and return channel.")
      } else {
        Button("Check and recover production", systemImage: "stethoscope") {
          do { try desk.requestRecovery(info.token); recoveryError = nil }
          catch { recoveryError = error.localizedDescription }
        }
      }
      if let recoveryError { Text(recoveryError).foregroundStyle(.orange) }
    } header: {
      Text("Production recovery")
    } footer: {
      Text("Checks the receiver and refreshes local production status once. Preserves decisions and holds. No new orders, AI calls or approvals.")
    }
  }

  private var connectionSettings: some View {
    Form {
      if let doc = desk.doc {
        if let panel = doc.administration, let me = desk.autoLink?.identifier, panel.admins.contains(me), desk.paired {
          Section {
            NavigationLink("Users & Permissions") {
              PermissionSettings(desk: desk, me: me)
            }
          }
        }
        if desk.canRecoverProduction, let info = doc.productionRecovery {
          recoverySection(info)
        }
        if doc.activity?.isEmpty == false || doc.workerSeen != nil || doc.productionWork?.isEmpty == false {
          Section("Production activity") { productionSummary }
        }
        if desk.damagedFeedbackCount > 0 {
          Section("Feedback needs repair") {
            Text("Couldn’t read \(desk.damagedFeedbackCount) saved feedback files. The originals are on this device. Sync to check for a valid copy or contact production.")
          }
        }
        if !desk.removedFeedback.isEmpty {
          Section("Removed reviews") {
            Text("Feedback without a receipt · \(desk.removedFeedback.count). These reviews or earlier notes are unavailable. Your notes remain on this device and won’t be sent automatically.")
            Button("Export saved feedback for removed reviews") { exportingRemoved = true }
          }
        }
        Section(doc.title) {
          Text(desk.sendIssue ?? desk.indexIssue ?? desk.status)
          if desk.indexIssue != nil && desk.indexOnly && !desk.usesDrive {
            Button("Open library") { openingIndex = true }
          }
          if desk.pending > 0 {
            Text("\(desk.pending) saved on this device without a confirmed receipt. No need to submit again.")
              .foregroundStyle(.orange)
            Button("Export pending feedback") { exporting = true }
          }
          if desk.indexOnly {
            if desk.usesDrive && (try? DriveLibrary.load(doc.id).writable) == true {
              Button("Choose Drive feedback file") { nativeDrive = true }
            } else {
              Button(desk.autoLink == nil ? "Enable Auto-Send" : "Change feedback file") { explainFeedback = true }
            }
            if desk.autoLink != nil {
              Button("Stop Auto-Send", role: .destructive) {
                if desk.pairingPending { confirmStop = true } else { desk.stopSending() }
              }
            }
          }
        }
        if desk.connected {
          Section {
            Toggle("Background Sync", isOn: Binding(
              get: { desk.backgroundEnabled }, set: { desk.setBackground($0) }
            ))
            if let issue = desk.refreshIssue {
              Text(issue).foregroundStyle(.orange)
            } else if desk.backgroundEnabled && UIApplication.shared.backgroundRefreshStatus != .available {
              Text("Allow Background App Refresh in Settings for periodic updates.").foregroundStyle(.orange)
            }
          } footer: {
            Text(desk.indexOnly && desk.autoLink == nil
              ? "On by default. iOS schedules refreshes. Feedback still requires manual export. Transfers you start can continue with this off."
              : "On by default. iOS schedules refreshes and authorized feedback transfers. Transfers you start can continue with this off.")
          }
        }
        if let link = desk.autoLink {
          Section("This device") {
            Text(desk.paired ? "Paired for workflows" : "Awaiting pairing")
            if !desk.paired {
              Text("Copy this ID to a trusted device. Open Connection there to approve it, then sync here. For your first device, give the ID directly to the operator.")
            }
            DisclosureGroup("Pairing ID", isExpanded: $showPairingID) {
              Text(link.code).font(.body.monospaced()).textSelection(.enabled)
              Button("Copy pairing ID") { UIPasteboard.general.setItems(
                [[UTType.plainText.identifier: link.code]], options: [.expirationDate: Date().addingTimeInterval(300)]) }
            }.onAppear { showPairingID = !desk.paired }
          }
          if desk.canPair {
            Section("Pair another device") {
              Text("Set up Auto-Send on your other device with a separate feedback file. Paste its ID directly from that device.")
              TextField("20-character pairing ID", text: $pairingCode)
                .autocorrectionDisabled().textInputAutocapitalization(.characters)
              Button("Review pairing") {
                confirmingLibrary = doc.id
                confirmation = FeedbackLink.Pairing.normalize(pairingCode)
              }.disabled(desk.pairingPending || FeedbackLink.Pairing.normalize(pairingCode) == nil ||
                FeedbackLink.Pairing.normalize(pairingCode) == link.code)
              if let attempt = link.pairing {
                Text(pairingMessage(attempt, doc)).font(.footnote)
              }
            }
          }
        }
        Button("Disconnect library", role: .destructive) { disconnect = true }
      }
      if desk.indexOnly || desk.doc == nil {
        Section("Google Drive") {
          Button(desk.usesDrive ? "Reconnect Google Drive" : "Connect Google Drive", systemImage: "cloud") {
            nativeDrive = true
          }
          if desk.usesDrive {
            Button("Switch back to Files") { desk.useFiles() }
          }
        }
      }
      if !desk.usesDrive && (desk.indexOnly || desk.doc == nil) {
        Section("Library and media") {
          Button("Connect review folder", systemImage: "folder") { choosingRoot = true }
          if let id = desk.doc?.id, ReviewLibraryFolder.saved(id) != nil {
            Label("Review folder saved", systemImage: "checkmark")
          }
          Text("Choose the folder containing production.json to open media directly. Your feedback file and pairing stay connected.").font(.footnote)
        }
      }
      Section("Advanced") {
        if !desk.indexOnly {
          Button("Connect writable folder", systemImage: "folder") { picking = true }
          Text("Use only for libraries that exchange feedback directly in a folder.").font(.footnote)
        }
        if !desk.indexOnly && DriveLogin.configured {
          Button("App-created Drive exchange", systemImage: "icloud") { drive = true }
        }
      }
    }.disabled(desk.busy)
      .safeAreaInset(edge: .top) {
        if desk.busy { ProgressView("Sync in progress. Connection settings will be available when it finishes.").padding() }
      }
      .navigationTitle("Connection")
      .toolbar { if desk.doc != nil { DeskSyncToolbar(desk: desk) } }
      .alert("Trust this device?", isPresented: Binding(get: { confirmation != nil },
        set: { if !$0 { confirmation = nil } }), presenting: confirmation) { code in
        Button("Pair device") {
          pairingCode = ""
          Task { await desk.requestPairing(code, library: confirmingLibrary) }
        }
        Button("Cancel", role: .cancel) {}
      } message: { code in
        Text("Compare \(code) with the ID on your other device. Its signed decisions, including pending ones, will be processed as yours.")
      }
  }
  private func pairingMessage(_ request: FeedbackLink.Pairing, _ doc: DeskManifest) -> String {
    switch request.reconciled(in: doc).result {
    case "stopped": return "Sending stopped. Verify pairing on the other device."
    case "paired": return "Device paired. Sync on the other device."
    case "conflict": return "Conflicting pairing results. Verify both devices with the operator."
    case "declined": return "Pairing declined. Check the ID and feedback file with the operator."
    default: return !request.pending(in: doc)
      ? "Confirmation expired. Check the other device before trying again."
      : "Waiting for the receiver. Sync to check pairing."
    }
  }
  private func episodeStep(_ next: DeskNextStep, _ doc: DeskManifest) -> some View {
    Section("Next step") {
      VStack(alignment: .leading, spacing: 10) {
        DeskStepLabel(lane: next.lane, status: next.status, detail: next.detail)
        if next.lane == .access {
          NavigationLink("Check access") { connectionSettings }
        } else if let target = next.target {
          Button(next.button) { Task { await desk.open(target) } }
            .buttonStyle(.borderedProminent).foregroundStyle(Color.ink).disabled(desk.busy)
        }
        if let reported = doc.reported {
          Text("Production update · " + Date(timeIntervalSince1970: Double(reported)).formatted())
            .font(.caption).foregroundStyle(.secondary)
        }
      }.padding(.vertical, 4)
    }
  }

  @ViewBuilder private func episodeView(_ route: String, _ doc: DeskManifest) -> some View {
    let parts = route.split(separator: ":", omittingEmptySubsequences: false)
    let episodes = DeskEpisode.collect(doc, desk.notes)
    if parts.count == 3, let group = episodes.first(where: { $0.scope.token == parts[1] }) {
      let focus = group.selectedNote(route)
      let overview = overviews(doc, workOnly: false, filtered: false).first { $0.id == group.id }
      let selected = tab == 1 ? overviews(doc, workOnly: false, filtered: true).first { $0.id == group.id }?.matches ?? [] : Set<String>()
      let assigned = Set(due.map(\.id)).union(group.all.filter {
        doc.requests[$0.id]?.state == .action
      }.map(\.id))
      let archived = archive.hidden(group.all, assigned: assigned)
      let hidden = Set(archived.map(\.id))
      let scope = libraryID + ":" + group.scope.token
      let matches = selected == Set(group.all.map(\.id)) ? [] : selected.subtracting(hidden)
      let promoted = group.promoted(matches)
      let history = group.history.filter { !promoted.contains($0.id) && !hidden.contains($0.id) }
      let verify = group.verifications.filter { $0.id != focus?.id }
      let outstanding = Set(verify.map(\.id))
      let notes = group.events.filter { $0.id != focus?.id && !outstanding.contains($0.id) }
      let represented = desk.representedItems(group, focus: overview?.focus, at: activityTime)
      let sections = group.contents(requests: doc.requests, assigned: Set(due.map(\.id)),
                                    author: ProductionDesk.author, excluding: promoted.union(represented).union(hidden)) {
        submitted($0)
      }
      let related = episodes.filter { other in
        !group.scope.episode.isEmpty && other.scope.episode.isEmpty && !other.all.isEmpty &&
          (other.scope.show.isEmpty || other.scope.show == group.scope.show) &&
          (other.scope.season.isEmpty || other.scope.season == group.scope.season)
      }
      List {
        Section {
          VStack(alignment: .leading, spacing: 5) {
            Text(group.scope.caption).font(.caption).foregroundStyle(.secondary)
            Text(group.title).font(.title2.bold())
          }.padding(.vertical, 4)
        }
        if !group.scope.episode.isEmpty {
          EpisodeFlow(desk: desk, episode: group, doc: doc, due: Set(due.map(\.id)), date: activityTime)
            .id(scope)
          EpisodeBudget(desk: desk, episode: group.scope).id("budget." + scope)
        }
        if !archived.isEmpty {
          Section {
            Toggle("Show archived (\(archived.count))", isOn: Binding(
              get: { visibleArchives.contains(scope) },
              set: { show in
                if show { visibleArchives.insert(scope) } else { visibleArchives.remove(scope) }
              }))
          } footer: {
            Text("On this device only. Active requests and notes stay visible.")
          }
          if visibleArchives.contains(scope) {
            Section("Archived") { ForEach(archived) { archiveRow($0) } }
          }
        }
        if let next = overview?.focus {
          // The current task is independent of personal filing preferences.
          episodeStep(next, doc)
          if [.stale, .stalled, .unknown].contains(next.lane),
             desk.canRecoverProduction, let info = doc.productionRecovery {
            recoverySection(info)
          }
        }
        if let focus {
          Section("Selected note") { entry(focus, fromInbox: false) }
        }
        if !promoted.isEmpty {
          DeskSection(libraryID, "matches." + group.scope.token, "Browse results · \(matches.count)") {
            ForEach(group.all.filter { matches.contains($0.id) }) { archiveRow($0) }
          }
        }
        if !verify.isEmpty {
          Section("Ready to verify") {
            ForEach(verify) { entry($0, fromInbox: false) }
          }
        }
        episodeItems("Reviews", sections.reviews, group)
        episodeItems("Production", sections.production, group)
        episodeItems("Submissions", sections.submissions, group)
        if desk.indexOnly && desk.autoLink == nil && desk.hasPending(group.events) {
          Section("Pending feedback") {
            Text("Sync checks for updates. Export pending feedback or set up Auto-Send to return it.")
            Button("Export pending feedback") { exporting = true }
            NavigationLink("Set up Auto-Send") { connectionSettings }
          }
        }
        episodeItems("Assets", sections.assets, group)
        if !notes.isEmpty {
          DeskSection(libraryID, "episode.notes." + group.scope.token, "Notes · \(notes.count)") {
            ForEach(notes) { entry($0, fromInbox: false) }
          }
        }
        if !related.isEmpty {
          Section("Shared assets") {
            ForEach(related) { shared in
              NavigationLink(value: shared.route()) {
                Label(shared.scope.series.isEmpty ? "All productions" : shared.scope.series, systemImage: "rectangle.stack")
              }
            }
          }
        }
        if !history.isEmpty {
          Section {
            DisclosureGroup("Previous reviews · \(history.count)") {
              ForEach(history) { archiveRow($0) }
            }
          }
        }
      }
      .listSectionSpacing(.compact).scrollContentBackground(.hidden).background(Color.ink)
      .navigationTitle(group.scope.episode.isEmpty ? "Shared assets" : "Episode")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { DeskSyncToolbar(desk: desk) }
    } else {
      ContentUnavailableView("No longer in this library", systemImage: "rectangle.stack",
        description: Text("Go back to Browse for the latest review copies."))
    }
  }

  @ViewBuilder private func episodeItems(_ title: String, _ rows: [DeskItem], _ group: DeskEpisode) -> some View {
    if !rows.isEmpty {
      if title == "Reviews" {
        Section("Reviews · \(rows.count)") { ForEach(rows) { archiveRow($0) } }
      } else {
        DeskSection(libraryID, "episode." + title + group.scope.token, "\(title) · \(rows.count)") {
          ForEach(rows) { archiveRow($0) }
        }
      }
    }
  }

  @ViewBuilder private func entry(_ e: DeskEvent, fromInbox: Bool) -> some View {
    if let item = items.first(where: { $0.id == e.item && $0.revision == e.revision }) {
      Button {
        if fromInbox {
          desk.path.append("episode:" + DeskScope(item).token + ":" + e.id)
        } else {
          Task { await desk.open(item) }
        }
      } label: {
        VStack(alignment: .leading, spacing: 5) {
          Text("\(item.title) · R\(e.revision) · " + e.action.capitalized).font(.caption.bold())
          Text(e.text).foregroundStyle(.primary).lineLimit(fromInbox ? 3 : nil)
          if e.author == ProductionDesk.author {
            Text(desk.transferStatus(e)).font(.caption).foregroundStyle(.secondary)
          }
          if !fromInbox { Label("Open original item", systemImage: "arrow.up.right").font(.caption.bold()) }
        }
      }
    }
  }
  private func waitingDetail(_ item: DeskItem, lane: DeskActivity.Display?,
                             ticket: ProductionWork?, fallback: String) -> String {
    if lane == .access { return "Ask the owner to check this device’s access." }
    if let text = DeskOverview.inspectionText(desk.inspectionStep(item), lane: lane) { return text }
    if ticket?.kind == .inspect { return fallback }
    if lane == .stale { return ticket?.productionTask ?? "Sync to check whether work is still running." }
    if let ticket, ticket.isArchive { return ticket.archiveDetail }
    return desk.doc?.steps?[item.id]?.assignment?.remoteHint ?? fallback
  }
  private func archiveRow(_ item: DeskItem) -> some View {
    let saved = archive.contains(item)
    let title = saved ? "Unarchive" : "Archive"
    let icon = saved ? "tray.and.arrow.up" : "archivebox"
    let change = { storedArchive = archive.toggling(item) }
    let active = desk.doc?.requests[item.id]?.state == .action
    return HStack {
      row(item).buttonStyle(.plain)
      if saved || !active {
        Button(action: change) {
          Label(title, systemImage: icon).labelStyle(.iconOnly).frame(width: 44, height: 44)
        }.buttonStyle(.borderless)
          .accessibilityLabel("\(title) \(item.title)")
      }
    }
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        if saved || !active { Button(action: change) { Label(title, systemImage: icon) }.tint(.indigo) }
      }
      .contextMenu {
        if saved || !active { Button(action: change) { Label(title, systemImage: icon) } }
      }
  }

  func row(_ item: DeskItem) -> some View {
    Button {
      Task { await desk.open(item) }
    } label: {
      HStack(spacing: 14) {
        Image(systemName: item.icon).frame(width: 26)
        VStack(alignment: .leading, spacing: 4) {
          if let title = desk.auditions.current[item.id] {
            Label(title, systemImage: "waveform").font(.subheadline.bold()).foregroundStyle(Color.accent)
          } else if desk.auditions.earlier.contains(item.id) {
            Label("Earlier audition", systemImage: "clock.arrow.circlepath").font(.subheadline.bold())
          }
          if desk.auditions.current[item.id] == nil || item.kind == "casting" {
            Text(item.title).font(.headline).foregroundStyle(.white)
          }
          if let next = desk.nextStep(for: item, at: activityTime) {
            DeskStepLabel(lane: next.lane, status: next.status, detail: next.detail, compact: true)
          } else if item.isCheckpoint, let saved = desk.checkpointEvent(item) {
            Label(desk.transferStatus(saved), systemImage: "tray").font(.caption.bold())
          } else if let result = desk.storyboardReview(item) {
            Label(result.title, systemImage: result.icon).font(.caption.bold())
              .foregroundStyle(result.choice == .pass ? Color.accent : Color.orange)
            Text(result.detail).font(.caption)
            if let step = desk.boardHandoff(item) {
              DeskStepLabel(lane: step.display(at: activityTime), status: step.productionReport, compact: true)
              if let event = desk.boardFollowUp(item) {
                Text("Follow-up · " + desk.transferStatus(event)).font(.caption)
              }
            } else if let ticket = desk.currentWork(item) {
              let lane = phase(item)
              let detail = ticket.reviewCard != nil && lane == .sent ? "Decision saved · Sync for status" :
                desk.doc?.artworkReviews?[item.id]?.title ?? (lane == .review && ticket.reviewerAction ? ticket.button : ticket.productionTask)
              DeskStepLabel(lane: lane, status: detail, compact: true)
                .foregroundStyle(lane == .stale ? Color.orange : Color.primary)
            }
          } else if item.decisionMode != nil, let status = desk.decisionStatus(item),
            desk.doc?.requests[item.id]?.state == .action
          {
            Label(status, systemImage: status == "Decision received" ? "tray" : "clock").font(.caption.bold())
              .foregroundStyle(.secondary)
          } else if let work = desk.doc?.work?.first(where: { $0.item == item.id }) {
            let prepared = desk.currentWork(item)?.isArchive != true && !desk.restricted(item, "audio") && desk.takesReady(item)
            if work.state == .waiting {
              let lane = phase(item)
              let ticket = desk.currentWork(item)
              let step = desk.doc?.steps?[item.id]
              let task = lane == .review && ticket?.reviewerAction == true ? ticket?.button : ticket?.productionTask ?? step?.heading
              let description = waitingDetail(item, lane: lane, ticket: ticket, fallback: work.label)
              let detail = desk.pendingAudio(item) ?? (lane == .sent ? "Wait for production before submitting again." :
                prepared && lane == .review ? TakeDraft.nextStep : description)
              let since = desk.doc?.activity?[item.id].map {
                "Since " + Date(timeIntervalSince1970: Double($0.since)).formatted(date: .abbreviated, time: .shortened)
              }
              let status = lane == .access || lane == .sent || desk.inspectionStep(item) != nil ? "" :
                prepared && lane == .review ? "Ready to submit" : task ?? since ?? ""
              DeskStepLabel(lane: lane, status: status, detail: detail == item.title ? "" : detail, compact: true)
                .foregroundStyle(lane == .stalled || lane == .stale ? Color.orange : Color.accent)
            } else if work.label != item.title {
              Text(work.label).font(.caption).foregroundStyle(work.state == .action ? Color.accent : Color.white.opacity(0.75))
            }
          } else if indexed {
            Text("Previous review").font(.caption).foregroundStyle(.secondary)
          }
          if let access = item.reviewAccess {
            Label(access.access.label, systemImage: access.fixed ? "lock.fill" : "shield")
              .font(.caption.bold()).foregroundStyle(Color.accent)
          }
          Text(
            [item.path, item.kind.capitalized, "R\(item.revision)"].filter { !$0.isEmpty }.joined(
              separator: " · ")
          )
          .font(.caption).foregroundStyle(.white.opacity(0.66))
        }
        Spacer()
        Image(systemName: desk.available(item) ? "chevron.right" : "icloud.and.arrow.down").font(
          .subheadline)
      }.padding(.vertical, 6)
    }.disabled(desk.busy)
      .accessibilityHint(!item.media.isEmpty && !desk.available(item) ? "Double tap to download and open. Swipe for offline options." : "")
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        if !item.media.isEmpty && !desk.available(item) {
          Button("Keep offline", systemImage: "arrow.down.circle") {
            Task { await desk.open(item, navigate: false) }
          }.disabled(desk.busy)
        }
      }
      .contextMenu {
        if desk.available(item) && !item.media.isEmpty {
          Button("Remove downloaded media", systemImage: "trash", role: .destructive) {
            do {
              for m in item.media
              where !items.contains(where: {
                $0.id != item.id && $0.media.map(\.file).contains(m.file)
              }) {
                if !desk.notes.contains(where: { $0.attachments.contains(m.file) }) {
                  try FileManager.default.removeItem(at: desk.file(m.file))
                }
              }
              desk.objectWillChange.send()
            } catch { desk.error = error.localizedDescription }
          }
        } else if !item.media.isEmpty {
          Button("Keep offline", systemImage: "arrow.down.circle") {
            Task { await desk.open(item, navigate: false) }
          }
        }
      }
  }
}

private struct DeskExport: UIViewControllerRepresentable {
  let files: [URL]
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    UIDocumentPickerViewController(forExporting: files, asCopy: true)
  }
  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

// Update the observed time only when a new snapshot arrives.
extension View {
  func activityClock(_ doc: DeskManifest?, time: Binding<Date>) -> some View {
    onChange(of: doc?.reported, initial: true) { _, _ in time.wrappedValue = Date() }
  }
}


private struct PermissionSettings: View {
  @ObservedObject var desk: ProductionDesk
  let me: String
  @State private var scope = ""
  @State private var device = ""
  @State private var budget = ""
  @State private var draft = [String:String]()
  @State private var summary = ""
  @State private var confirm = false
  @State private var submitted = ""
  private let roles = ["creative":"Creative decisions", "research":"Research sign-off",
                       "audio":"Audio decisions", "generation":"Recording orders", "producer":"Producer sign-off"]
  private func stage(_ view: DeskAdministration, _ target: String, _ role: String, _ value: String, _ label: String) {
    draft = ["adminV1":view.token,"target":target,"role":role,"value":value,"scope":role == "device" ? "" : scope]
    summary = label
    confirm = true
  }
  @ViewBuilder private func controls(_ view: DeskAdministration, _ member: DeskAdministration.Member) -> some View {
    let series = String(scope.split(separator: "/").first ?? "")
    let place = view.scopes.first(where: { $0.id == scope })?.title ?? ""
    let limits = view.limits[scope] ?? view.limits[series]
    Section("Device access") {
      Text(member.owner ? "Owner · Can manage overrides" : "Paired reviewer")
      if member.id != me {
        Button(member.enabled ? "Suspend workflow access" : "Enable workflow access") {
          stage(view, member.id, "device", member.enabled ? "off" : "on", "Change workflow access for \(member.label)?")
        }
      }
      Text("Suspension stops workflow decisions. Manage file access separately in Drive.").font(.footnote)
    }
    Section("Show or episode") {
      Picker("Applies to", selection: $scope) {
        ForEach(view.scopes) { Text($0.title).tag($0.id) }
      }
      Text("Episode settings take precedence. Inherit removes the override here. Existing enrollments and evidence checks still apply.").font(.footnote)
      ForEach(roles.keys.sorted(), id: \.self) { role in
        let label = roles[role] ?? role
        let rule = member.rules[scope]?[role]
        let inherited = member.rules[series]?[role]
        let base = (rule ?? inherited).map { $0 ? "On" : "Off" } ?? "As enrolled"
        if role != "research" || member.research.contains(series) {
          Menu {
            if role != "producer" || member.owner {
              Button("On") { stage(view,member.id,role,"on","Enable \(label) on \(member.label) for \(place)?") }
            }
            Button("Off") { stage(view,member.id,role,"off","Disable \(label) on \(member.label) for \(place)?") }
            Button("Inherit") { stage(view,member.id,role,"inherit","Remove the \(label) override for \(member.label) in \(place)?") }
          } label: {
            HStack { Text(label); Spacer(); Text(rule == nil ? "Inherited · " + base : base) }
          }
        }
      }
    }
    Section("Episode spending cap · all devices") {
      Text(limits.map { "\($0) credits per episode" } ?? "No additional cap")
      Text("Zero pauses new orders. Changing the cap cannot cancel existing orders or authorize spending.").font(.footnote)
      if submitted == view.token { Text("Change queued. Sync to check whether it was applied.").font(.footnote) }
      TextField("Credits per episode", text: $budget).keyboardType(.numberPad)
      Button("Set cap") {
        if let n = Int(budget) { stage(view,me,"limit",String(n),"Set a \(n) credit cap per episode for \(place)?") }
      }.disabled(!(0...100_000_000).contains(Int(budget) ?? -1))
      if view.limits[scope] != nil {
        Button("Remove cap here") { stage(view,me,"limit","inherit","Remove the cap here for \(place)? Existing allowances may resume.") }
      }
    }
  }
  var body: some View {
    Form {
      if let panel = desk.doc?.administration, panel.admins.contains(me), desk.paired {
        Section("Users & devices") {
          Picker("Device", selection: $device) {
            ForEach(panel.members) { member in
              Text(member.user + " · " + member.label + (me == member.id ? " · This device" : "")).tag(member.id)
            }
          }
          if desk.expiredAdmin(panel.token) {
            Text("The change expired. Check the current permissions and send a fresh change.")
          } else if submitted == panel.token {
            Text("Change queued. Sync and check the audit history for confirmation.")
          }
        }.onAppear { if device.isEmpty { device = me; scope = panel.scopes.first?.id ?? "" } }
        if let member = panel.members.first(where: { $0.id == device }), panel.scopes.contains(where: { $0.id == scope }) {
          controls(panel, member).disabled(submitted == panel.token && !desk.expiredAdmin(panel.token))
        }
        Section("Recent changes") {
          ForEach(panel.history) { change in
            VStack(alignment: .leading) {
              Text("\(change.by) → \(change.target) · \(roles[change.role] ?? change.role) · \(change.value)")
              Text(panel.scopes.first(where: { $0.id == change.scope })?.title ?? "Device access")
              Text(Date(timeIntervalSince1970: change.at), style: .date).font(.caption)
            }
          }
        }

      } else {
        Text("Ask the owner to update access from an active owner device.")
      }
    }
    .navigationTitle("Users & Permissions").navigationBarTitleDisplayMode(.inline)
    .toolbar { DeskSyncToolbar(desk: desk) }
    .confirmationDialog(summary, isPresented: $confirm, titleVisibility: .visible) {
      Button("Send change") {
        guard let doc = desk.doc, let panel = doc.administration, panel.admins.contains(me),
              panel.token == draft["adminV1"], let item = doc.items.first else {
          desk.error = "Permissions changed. Sync and check again."; return
        }
        do {
          try desk.add(item, action: "note", text: "Update workflow permissions", anchor: draft)
          submitted = panel.token
          budget = ""
        } catch { desk.error = error.localizedDescription }
      }
    }
  }
}
