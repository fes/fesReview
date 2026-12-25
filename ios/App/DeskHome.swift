import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct DeskHome: View {
  @ObservedObject var desk: ProductionDesk
  @Environment(\.dismiss) private var dismiss
  @State private var picking = false
  @State private var openingIndex = false
  @State private var choosingFeedback = false
  @State private var explainFeedback = false
  @State private var pickingMedia = false
  @State private var loadingItem: DeskItem?
  @State private var exporting = false
  @State private var show = ""
  @State private var category = "All"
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
  @State private var tab = 0
  @State private var filter = ""
  @State private var drive = false
  @State private var login = DriveLogin()
  @State private var library = ""
  private var items: [DeskItem] { desk.doc?.items ?? [] }
  private var latest: [DeskItem] { desk.doc?.latest ?? [] }
  private var pending: [DeskItem] {
    desk.doc?.assigned(desk.notes, author: ProductionDesk.author) ?? []
  }
  private var groups: [String: [DeskItem]] {
    let current = Set(latest.map(\.id))
    let active = Set(pending.map(\.id))
    let lookup = requests
    let list = items.filter { item in
      if item.kind == "classification" && !current.contains(item.id) { return false }
      if !show.isEmpty && item.show != show { return false }
      let state = lookup[item.id]?.state ?? .history
      if category == "My work" && !active.contains(item.id) { return false }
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
    if !shows.isEmpty {
      Section("Productions") {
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
                let held = waiting.filter { $0.show == name }.count
                Text("\(programs) · \(assigned) to review" + (held == 0 ? "" : " · \(held) waiting"))
                  .font(.caption).foregroundStyle(.white.opacity(0.72))
              }
              Spacer()
              Image(systemName: "chevron.right")
            }.padding(.vertical, 5)
          }
        }
      }.listRowBackground(Color.panel)
    }
  }
  @ViewBuilder private var catalog: some View {
    let sections = groups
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
          ForEach(["All", "My work", "Current", "Waiting", "History"], id: \.self) { name in
            Button(name) { category = name }
          }
        } label: {
          Label(category, systemImage: "line.3.horizontal.decrease.circle")
        }
      }
    }.buttonStyle(.borderless).listRowBackground(Color.panel)
    TextField("Find a title, episode or format", text: $filter).listRowBackground(Color.panel)
    if sections.isEmpty { Text("No matching items").foregroundStyle(.secondary) }
    ForEach(sections.keys.sorted(), id: \.self) { name in
      Section(name) { ForEach(sections[name] ?? []) { row($0) } }.listRowBackground(Color.panel)
    }
  }
  var body: some View {
    NavigationStack(path: $desk.path) {
      VStack(spacing: 6) {
        if let doc = desk.doc {
          HStack {
            Text(desk.pending > 0 ? "\(desk.pending) awaiting receipt" : desk.status)
              .font(.caption).foregroundStyle(desk.pending > 0 ? Color.orange : .secondary)
            Spacer()
            if desk.busy {
              ProgressView()
            } else {
              Button("Sync", systemImage: "arrow.triangle.2.circlepath") {
                Task { await desk.sync() }
              }.font(.subheadline.bold())
            }
          }.padding(.horizontal)
          if desk.indexOnly {
            HStack {
              if let link = desk.autoLink {
                VStack(alignment: .leading) {
                  Text(desk.sendIssue ?? "Auto-Send on · Files").font(.caption.bold())
                  if doc.processingDevices?.contains(link.identifier) == true {
                    Text("Paired for workflows").font(.caption)
                  } else {
                    Text("Pair workflows · " + link.code).font(.caption.monospaced()).textSelection(.enabled)
                  }
                }
              } else {
                VStack(alignment: .leading, spacing: 4) {
                  Text("Manual export · Sync only reads").font(.caption.bold()).foregroundStyle(.orange)
                  Button("Enable Auto-Send") { explainFeedback = true }.disabled(desk.busy)
                }
              }
              Spacer()
              if desk.pending > 0 {
                Button("Export feedback") { exporting = true }.disabled(desk.busy)
              }
            }.padding(.horizontal)
          }
          Picker("Section", selection: $tab) {
            Text("My Work").tag(0)
            Text("Library").tag(1)
            Text("Notes").tag(2)
          }.pickerStyle(.segmented).padding(.horizontal)
          List {
            if tab == 0 {
              seriesRows
              if let id = UserDefaults.standard.string(forKey: "last." + doc.id),
                let item = doc.resumable(id),
                item.decisionMode == nil || desk.decisionStatus(item) == nil
              {
                Section("Continue reviewing") { row(item) }.listRowBackground(Color.panel)
              }
              Section("Needs your review · \(pending.count)") {
                ForEach(pending) { row($0) }
                if pending.isEmpty { Text("No new requests").foregroundStyle(.secondary) }
                if latest.contains(where: { $0.kind == "classification" }) {
                  Button("Browse AI review permissions") { tab = 1 }
                }
              }.listRowBackground(Color.panel)
              let follow = desk.notes.filter { event in
                event.action == "ready"
                  && !desk.notes.contains(where: { reply in
                    reply.parent == event.id && reply.action == "verified"
                  })
              }
              if !follow.isEmpty {
                Section("Ready to verify") { ForEach(follow) { entry($0) } }.listRowBackground(
                  Color.panel)
              }
              if !waiting.isEmpty {
                Section("Waiting on production · \(waiting.count)") {
                  ForEach(waiting) { row($0) }
                }.listRowBackground(Color.panel)
              }
              if indexed {
                Button("Previous reviews", systemImage: "clock.arrow.circlepath") {
                  browse("", "History")
                }
                .listRowBackground(Color.panel)
              }
            } else if tab == 1 {
              catalog
            } else {
              TextField("Search feedback", text: $filter).listRowBackground(Color.panel)
              ForEach(
                desk.notes.filter {
                  filter.isEmpty || $0.text.localizedCaseInsensitiveContains(filter)
                }
              ) { entry($0) }
              .listRowBackground(Color.panel)
              if desk.notes.isEmpty { Text("No feedback yet.").listRowBackground(Color.panel) }
            }
          }.scrollContentBackground(.hidden)
        } else {
          Spacer()
          Image(systemName: "rectangle.stack").font(.system(size: 54)).foregroundStyle(Color.accent)
          Text("Your production library").font(.title2.bold()).padding(.top)
          Text(
            "Connect a private review folder containing production.json. Opened items stay available offline."
          )
          .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 320)
          .padding()
          Button("Connect folder", systemImage: "folder") { picking = true }.buttonStyle(
            .borderedProminent
          ).foregroundStyle(Color.ink)
          Button("Open production.json", systemImage: "doc") { openingIndex = true }
          Text(
            "If your provider only allows files, open the index to read scripts and see assignments. Export feedback to the same folder."
          ).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(
            .horizontal)
          if desk.busy { ProgressView() }
          Spacer()
        }
      }.frame(maxWidth: .infinity).background(Color.ink)
        .navigationTitle(desk.doc?.title ?? "Productions").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Files") { dismiss() } }
          ToolbarItem(placement: .primaryAction) {
            Menu {
              ForEach(desk.libraries, id: \.id) { d in
                Button(d.title) {
                  desk.select(d.id)
                  Task { await desk.sync(quiet: true) }
                }
              }
              if (Bundle.main.object(forInfoDictionaryKey: "ReviewDriveClient") as? String)?.isEmpty
                == false
              {
                Button("Connect Google Drive", systemImage: "icloud") { drive = true }
              }
              if desk.indexOnly {
                Button(desk.autoLink == nil ? "Enable Auto-Send" : "Reconnect Auto-Send") {
                  explainFeedback = true
                }
                if desk.autoLink != nil { Button("Stop Auto-Send") { desk.stopSending() } }
              }
              Button("Connect folder", systemImage: "folder.badge.plus") { picking = true }
              Button("Open production.json", systemImage: "doc") { openingIndex = true }
              if desk.pending > 0 {
                Button("Export feedback", systemImage: "square.and.arrow.up") { exporting = true }
              }
              if desk.doc != nil {
                Button("Disconnect", systemImage: "link.badge.minus") { disconnect = true }
              }
            } label: {
              Image(systemName: "ellipsis.circle")
            }.disabled(desk.busy)
          }
        }
        .navigationDestination(for: String.self) { id in
          if let item = items.first(where: { $0.id == id }) {
            DeskReview(desk: desk, item: item).id(item.id)
          }
        }
    }
    .onChange(of: desk.doc?.id) { _, _ in
      show = ""
      category = "All"
      tab = 0
      filter = ""
    }
    .alert("Enable Auto-Send?", isPresented: $explainFeedback) {
      Button("Choose feedback file") { choosingFeedback = true }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Choose this device’s -feedback.json file beside production.json. This sends your pending and future feedback, including attachments, while the app is open. Use a different file on each device. Confirm the pairing ID with the operator to enable automatic processing.")
    }
    .fileImporter(isPresented: $choosingFeedback, allowedContentTypes: [.json]) { result in
      if case .success(let url) = result { Task { await desk.connectFeedback(url) } }
      else if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
        desk.error = error.localizedDescription
      }
    }
    .fileImporter(isPresented: $openingIndex, allowedContentTypes: [.json]) { result in
      if case .success(let url) = result {
        Task { await desk.sync(index: url) }
      } else if case .failure(let error) = result {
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
          "Choose these files in the review folder. Each will be verified before opening.\n" + names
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
    .confirmationDialog(
      "Disconnect this production?", isPresented: $disconnect, titleVisibility: .visible
    ) {
      Button("Disconnect", role: .destructive) { desk.disconnect() }
    } message: {
      Text(
        "Local reviews and pending notes stay on this device. Reconnect only to the intended destination."
      )
    }
    .alert("Google Drive", isPresented: $drive) {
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
          if item.decisionMode != nil, let status = desk.decisionStatus(item),
            desk.doc?.requests[item.id]?.state == .action
          {
            Label(status, systemImage: "checkmark.circle").font(.caption.bold())
              .foregroundStyle(.secondary)
          } else if let work = desk.doc?.work?.first(where: { $0.item == item.id }) {
            Text(work.label).font(.caption.bold()).foregroundStyle(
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
            if desk.indexOnly {
              desk.missing = item
            } else {
              Task { await desk.sync(request: item.id) }
            }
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
