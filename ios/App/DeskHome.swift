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
  @State private var show = ""
  @State private var category = "All"
  @State private var activityTime = Date()
  private func phase(_ item: DeskItem) -> DeskActivity.Display {
    desk.productionPhase(item, at: activityTime)
  }
  private var phases: [DeskActivity.Display] {
    guard desk.doc?.activity?.isEmpty == false || desk.doc?.productionWork?.isEmpty == false else { return [.unknown] }
    return DeskActivity.Display.allCases
  }
  @ViewBuilder private var productionSummary: some View {
    let counts = Dictionary(grouping: waiting, by: phase)
    Text("Production tasks by status").font(.caption).foregroundStyle(.secondary)
    ForEach(phases, id: \.self) { state in
      if let rows = counts[state] {
        Button { browse("", state.rawValue) } label: {
          HStack {
            Label(state.rawValue, systemImage: state.icon)
            Spacer()
            Text(String(rows.count)).monospacedDigit()
            Image(systemName: "chevron.right").font(.caption)
          }
        }.foregroundStyle(state == .stalled || state == .stale ? Color.orange : Color.accent)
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
  private var submitted: [DeskItem] {
    let lookup = requests
    let outstanding = Set(due.map(\.id))
    return latest.filter {
      lookup[$0.id]?.state == .action && $0.decisionMode != nil && !outstanding.contains($0.id)
    }
  }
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
  @State private var arranging = false
  @State private var filter = ""
  @State private var managing = false
  @State private var nativeDrive = false
  @State private var drive = false
  @State private var login = DriveLogin()
  @State private var library = ""
  private var libraryID: String { desk.doc?.id ?? "" }
  private var items: [DeskItem] { desk.doc?.items ?? [] }
  private var latest: [DeskItem] { desk.doc?.latest ?? [] }
  private var due: [DeskItem] {
    (desk.doc?.assigned(desk.notes, author: ProductionDesk.author) ?? []).filter {
      !$0.soundNotes || desk.soundEvent($0) == nil
    }
  }
  private var pending: [DeskItem] { due.filter { !desk.decisionRestricted($0) } }
  private func groups(filtered: Bool) -> [String: [DeskItem]] {
    let current = Set(latest.map(\.id))
    let active = Set(pending.map(\.id))
    let lookup = requests
    let list = items.filter { item in
      if item.kind == "classification" && !current.contains(item.id) { return false }
      if !filtered { return true }
      if !show.isEmpty && item.show != show { return false }
      let state = lookup[item.id]?.state ?? .history
      if category == "Assigned to me" && !active.contains(item.id) { return false }
      if let scope = DeskActivity.Display(rawValue: category),
        state != .waiting || phase(item) != scope { return false }
      if category == "Waiting" && state != .waiting { return false }
      if category == "History" && state != .history { return false }
      if category == "Current" && state == .history { return false }
      return filter.isEmpty
        || [
          item.path, item.title, item.kind, item.details, item.reviewAccess?.access.label ?? "",
          lookup[item.id]?.label ?? "",
        ].joined(separator: " ").localizedCaseInsensitiveContains(filter)
        || item.blocks.contains { $0.text.localizedCaseInsensitiveContains(filter) }
    }.sorted { a, b in
      if active.contains(a.id) != active.contains(b.id) { return active.contains(a.id) }
      if (lookup[a.id]?.state == .history) != (lookup[b.id]?.state == .history) {
        return lookup[b.id]?.state == .history
      }
      return a.revision > b.revision
    }
    return Dictionary(grouping: list, by: { $0.path.isEmpty ? "Shared assets" : $0.path })
  }
  @ViewBuilder private var seriesRows: some View {
    ForEach(shows, id: \.self) { name in
      Button {
        browse(name, indexed ? "Current" : "All")
      } label: {
        HStack {
          Image(systemName: "rectangle.stack.fill")
          VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.headline).foregroundStyle(.white)
            let members = items.filter { $0.show == name }
            let count = Set(members.filter { !$0.episode.isEmpty }.map(\.path)).count
            let programs = count == 1 ? "1 program" : "\(count) programs"
            let assigned = pending.filter { $0.show == name }.count
            let held = waiting.filter { $0.show == name }
            let breakdown = phases.compactMap { state -> String? in
              let n = held.filter { phase($0) == state }.count
              return n == 0 ? nil : " · \(n) " + (state == .unknown ? "waiting" : state.rawValue.lowercased())
            }.joined()
            Text(programs + (assigned > 0 ? " · \(assigned) to review" : "") + breakdown)
              .font(.caption).foregroundStyle(.white.opacity(0.72))
          }
          Spacer()
          Image(systemName: "chevron.right")
        }.padding(.vertical, 5)
      }
    }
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
    var rows = [DeskCategory]()
    if !shows.isEmpty && (!filtered || (show.isEmpty && category == "All" && filter.isEmpty)) {
      rows.append(.init("browse.productions", "Productions · \(shows.count)", .productions))
    }
    let sections = groups(filtered: filtered)
    for name in sections.keys.sorted() {
      let matches = sections[name] ?? []
      rows.append(.init("browse.path." + name, "\(name) · \(matches.count)", .items(matches)))
    }
    return rows
  }
  private func feedbackCategories(filtered: Bool) -> [DeskCategory] {
    let lookup = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    let matches = desk.notes.filter { event in
      guard let item = lookup[event.item] else { return false }
      return !filtered || filter.isEmpty || [item.path, item.title, event.text].contains {
        $0.localizedCaseInsensitiveContains(filter)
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
  @ViewBuilder private var decisionRows: some View {
    ForEach(pending.filter { $0.decisionMode != .stage }) { row($0) }
    let stages = Dictionary(grouping:pending.filter { $0.decisionMode == .stage }, by: \.path)
    ForEach(stages.keys.sorted(), id: \.self) { name in
      if let rows = stages[name] {
        DeskSection(libraryID, "work.stage." + name, "\(name) · \(rows.count) checks", nested: true) {
          ForEach(rows) { row($0) }
        }
      }
    }
    if pending.isEmpty { Text(waiting.isEmpty ? "No new requests" : "No decisions assigned.").foregroundStyle(.secondary) }
  }
  private func workCategories(_ doc: DeskManifest) -> [DeskCategory] {
    var rows = [DeskCategory("work.due", "Needs your review · \(pending.count)", .due)]
    if let id = UserDefaults.standard.string(forKey: "last." + doc.id),
      let item = doc.resumable(id), item.decisionMode == nil || desk.decisionStatus(item) == nil {
      rows.append(.init("work.continue", "Continue reviewing", .items([item])))
    }
    if ideaReplies > 0 || !ideas.inbox.isEmpty {
      rows.append(.init("work.ideas", "Ideas", .ideas))
    }
    let tasks = Dictionary(grouping: waiting, by: phase)
    for state in phases {
      if let matches = tasks[state] {
        rows.append(.init("work.phase." + state.rawValue, "\(state.rawValue) · \(matches.count)", .items(matches)))
      }
    }
    let denied = due.filter { desk.decisionRestricted($0) }
    if !denied.isEmpty {
      rows.append(.init("work.access", "Access needed · Decisions · \(denied.count)", .access(denied)))
    }
    if latest.contains(where: { $0.kind == "classification" }) {
      rows.append(.init("work.permissions", "Browse AI review permissions", .permissions))
    }
    let saved = submitted
    if !saved.isEmpty {
      rows.append(.init("work.saved", "Saved decisions · \(saved.count)", .saved(saved)))
    }
    let verified = Set(desk.notes.filter { $0.action == "verified" }.compactMap(\.parent))
    let follow = desk.notes.filter { $0.action == "ready" && !verified.contains($0.id) }
    if !follow.isEmpty {
      rows.append(.init("work.verify", "Ready to verify · \(follow.count)", .events(follow)))
    }
    if doc.activity?.isEmpty == false {
      rows.append(.init("work.activity", "Production activity", .activity))
    }
    if indexed { rows.append(.init("work.history", "Previous reviews", .history)) }
    return rows
  }

  @ViewBuilder private func categoryRows(_ category: DeskCategory) -> some View {
    switch category.rows {
    case .ideas:
      Button { showingIdeas = true } label: {
        Label("Ideas · \(ideas.inbox.count) in Inbox · \(ideaReplies) to answer", systemImage: "lightbulb")
      }.listRowBackground(Color.panel)
    case .permissions:
      Button("Browse AI review permissions") { browse("") }.listRowBackground(Color.panel)
    case .history:
      Button("Previous reviews", systemImage: "clock.arrow.circlepath") { browse("", "History") }
        .listRowBackground(Color.panel)
    default:
      DeskSection(libraryID, category.key, category.title) {
        switch category.rows {
        case .due: decisionRows
        case .activity: productionSummary
        case .productions: seriesRows
        case .items(let rows): ForEach(rows) { row($0) }
        case .events(let rows): ForEach(rows) { entry($0) }
        case .access(let rows):
          Text("Ask the owner to check your role in Users & Permissions.")
          ForEach(rows) { row($0) }
        case .saved(let rows):
          ForEach(rows) { row($0) }
          if desk.indexOnly && desk.autoLink == nil && desk.pending > 0 {
            Text("Sync only checks for updates. Return the file to production or enable Auto-Send for pending and future feedback.")
              .font(.subheadline)
            Button("Export pending feedback") { exporting = true }
            Button("Set up Auto-Send") { connection = true }
          }
        default: EmptyView()
        }
      }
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
          HStack(spacing: 8) {
            Button { connection = true } label: {
              Label(desk.syncSummary, systemImage: desk.paired ? "checkmark.shield" : "link")
                .font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(desk.pending > 0 || desk.indexIssue != nil || desk.sendIssue != nil ||
                  (desk.indexOnly && !desk.paired) ? Color.orange : Color.secondary)
            }.accessibilityHint("Show connection and pairing settings")
            Spacer(minLength: 0)
            Button { Task { await desk.sync() } } label: {
              if desk.busy { ProgressView().controlSize(.small) }
              else { Label("Sync", systemImage: "arrow.triangle.2.circlepath").fixedSize() }
            }.font(.subheadline.bold()).disabled(desk.busy)
          }.frame(minHeight: 32).padding(.horizontal)
          Picker("Section", selection: $tab) {
            Text("My Work").tag(0)
            Text("Browse").tag(1)
            Text("Notes").tag(2)
          }.pickerStyle(.segmented).padding(.horizontal)
          let categories = tab == 0 ? workCategories(doc) : tab == 1 ? browseCategories(filtered: true) : feedbackCategories(filtered: true)
          DeskCategoryList(library: doc.id, tab: tab, categories: categories, arranging: $arranging, all: {
            tab == 0 ? categories : tab == 1 ? browseCategories(filtered: false) : feedbackCategories(filtered: false)
          }) {
            if tab == 1 {
              catalogControls
              if categories.isEmpty { Text("No matching items").foregroundStyle(.secondary) }
            } else if tab == 2 {
              TextField("Search feedback, titles or episodes", text: $filter).listRowBackground(Color.panel)
              if categories.isEmpty {
                Text(filter.isEmpty ? "No feedback yet." : "No matching feedback").listRowBackground(Color.panel)
              }
            }
          } row: { categoryRows($0) }
          .id("\(doc.id).\(tab)")
        } else {
          Spacer()
          Image(systemName: "rectangle.stack").font(.system(size: 54)).foregroundStyle(Color.accent)
          Text("Your production library").font(.title2.bold()).padding(.top)
          Text("Choose the folder containing production.json. If Files won’t select the folder, open production.json instead.")
            .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 310).padding()
          Button("Connect review folder", systemImage: "folder") { choosingRoot = true }
            .buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
          Button("Connect Google Drive", systemImage: "cloud") { nativeDrive = true }
          Button("Open production.json", systemImage: "doc") { openingIndex = true }
          Button("Other connections") { connection = true }
          Divider().padding(.vertical, 6)
          Button("Open a video or review package", systemImage: "film") { dismiss() }
            .accessibilityHint("Go to the local library to import a video or package.")
          if desk.busy { ProgressView() }
          Spacer()
        }
      }.frame(maxWidth: .infinity).background(Color.ink)
        .navigationTitle(desk.doc?.title ?? "Productions").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Files") { dismiss() } }
          ToolbarItem(placement: .topBarTrailing) {
            Button("Ideas", systemImage: "lightbulb") { showingIdeas = true }.labelStyle(.titleAndIcon)
          }
          ToolbarItem(placement: .primaryAction) {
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
        }
        .onAppear {
          ideas.refresh()
          #if REVIEW_SMOKE && targetEnvironment(simulator)
          if let selected = ProcessInfo.processInfo.environment["REVIEW_DESK_TAB"].flatMap(Int.init) {
            tab = (0...2).contains(selected) ? selected : 0
            connection = ProcessInfo.processInfo.environment["REVIEW_CONNECTION"] != nil
            arranging = ProcessInfo.processInfo.environment["REVIEW_REORDER"] != nil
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
        .navigationDestination(isPresented: $connection) { connectionSettings }
        .navigationDestination(for: String.self) { id in
          if let item = items.first(where: { $0.id == id }) {
            if item.soundNotes {
              SoundNotesReview(desk: desk, item: item).id(item.id)
            } else {
              DeskReview(desk: desk, item: item, connectionView: { AnyView(connectionSettings) }).id(item.id)
            }
          }
        }
    }
    .activityClock(desk.doc, time: $activityTime)
    .onChange(of: desk.doc?.id) { _, _ in
      connection = false
      arranging = false
      pairingCode = ""
      show = ""
      category = "All"
      tab = 0
      filter = ""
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
    .onChange(of: tab) { _, _ in filter = "" }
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
      Button("Disconnect", role: .destructive) { desk.disconnect() }
    } message: {
      Text(
        desk.pairingPending ? pairingWarning : "Local reviews and pending notes stay on this device. Reconnect only to the intended destination."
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
        Button("Sync for result") { Task { await desk.sync() } }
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
    }.disabled(desk.busy).navigationTitle("Connection")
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
  func entry(_ e: DeskEvent) -> some View {
    Group {
      if let item = items.first(where: { $0.id == e.item }) {
        Button {
          Task { await desk.open(item) }
        } label: {
          VStack(alignment: .leading, spacing: 6) {
            Text("\(item.title) · R\(e.revision) · " + e.action.capitalized).font(.caption.bold())
            Text(e.text).foregroundStyle(.white).lineLimit(3)
          }
        }
      }
    }
  }
  func row(_ item: DeskItem) -> some View {
    Button {
      Task { await desk.open(item) }
    } label: {
      HStack(spacing: 14) {
        Image(systemName: item.icon).frame(width: 26)
        VStack(alignment: .leading, spacing: 4) {
          Text(item.title).font(.headline).foregroundStyle(.white)
          if let result = desk.storyboardReview(item) {
            Label(result.title, systemImage: result.icon).font(.caption.bold())
              .foregroundStyle(result.choice == .pass ? Color.accent : Color.orange)
            Text(result.detail).font(.caption)
            if let ticket = desk.currentWork(item) {
              let lane = phase(item)
              let actor = lane == .review ? "Next" : lane == .sent ? "Saved" :
                lane == .access ? "Access needed" : lane == .stale ? "Production overdue" : "With production"
              Text(actor + " · " + (lane == .review && ticket.reviewerAction ? ticket.button : ticket.productionTask))
                .font(.caption.bold()).foregroundStyle(lane == .stale ? Color.orange : Color.primary)
            }
          } else if item.decisionMode != nil, let status = desk.decisionStatus(item),
            desk.doc?.requests[item.id]?.state == .action
          {
            Label(status, systemImage: status == "Decision received" ? "checkmark.circle" : "clock").font(.caption.bold())
              .foregroundStyle(.secondary)
          } else if let work = desk.doc?.work?.first(where: { $0.item == item.id }) {
            let prepared = desk.currentWork(item)?.isArchive != true && !desk.restricted(item, "audio") && desk.takesReady(item)
            if work.state == .waiting, let activity = desk.doc?.activity?[item.id] {
              let state = phase(item)
              let date = Date(timeIntervalSince1970: Double(activity.since))
              let step = desk.doc?.steps?[item.id]
              let work = desk.currentWork(item)
              let task = state == .review && work?.reviewerAction == true ? work?.button : work?.productionTask ?? step?.heading
              let title = desk.pendingAudio(item) != nil ? "Submission saved" : prepared ? "Ready to submit" : task ?? "\(state.rawValue) · \(date.formatted(date: .abbreviated, time: .shortened))"
              let isListen = state == .listener && step?.assignment?.mobile != nil
              let heading = state == .access ? "Access needed" : state == .sent ? "Saved · Sync for status" : title
              Label(state == .stale ? state.rawValue : isListen ? "Episode audio" : heading, systemImage: state.icon)
                .font(.caption.bold())
                .foregroundStyle(state == .stalled || state == .stale ? Color.orange : Color.accent)
            }
            let lane = work.state == .waiting ? phase(item) : nil
            let pendingUpdate = lane == .sent
            let ticket = desk.currentWork(item)
            let description = lane == .access ? "Ask the owner to check this device’s access." :
              ticket?.kind == .inspect ? work.label :
              lane == .stale ? (ticket?.productionTask ?? "Sync to check whether work is still running.") :
              ticket?.isArchive == true ? (ticket?.archiveDetail ?? work.label) :
              desk.doc?.steps?[item.id]?.assignment?.remoteHint ?? work.label
            Text(desk.pendingAudio(item) ?? (pendingUpdate ? "Wait for production before submitting again." :
              prepared && lane == .review ? TakeDraft.nextStep : description)).font(.caption.bold()).foregroundStyle(
              work.state == .action ? Color.accent : Color.white.opacity(0.75))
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
        } else {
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

// Recalculate cached running states at their deadlines, even when sync is offline.
extension View {
  func activityClock(_ doc: DeskManifest?, time: Binding<Date>) -> some View {
    let deadlines = doc?.activityDeadlines ?? []
    return task(id: deadlines) {
      time.wrappedValue = Date()
      for date in deadlines where date > Date() {
        do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)), clock: .continuous) }
        catch { return }
        time.wrappedValue = Date()
      }
    }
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
      Text("Zero pauses new orders. This cap limits existing authority. It never creates a spending allowance.").font(.footnote)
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
          Button("Sync now") { Task { await desk.sync() } }.disabled(desk.busy)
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
        Button("Check for changes") { Task { await desk.sync() } }.disabled(desk.busy)
      }
    }
    .navigationTitle("Users & Permissions").navigationBarTitleDisplayMode(.inline)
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
