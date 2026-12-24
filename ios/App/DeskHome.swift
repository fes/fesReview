import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct DeskHome: View {
  @ObservedObject var desk: ProductionDesk
  @Environment(\.dismiss) private var dismiss
  @State private var picking = false
  @State private var disconnect = false
  @State private var tab = 0
  @State private var filter = ""
  @State private var drive = false
  @State private var login = DriveLogin()
  @State private var library = ""
  private var items: [DeskItem] { desk.doc?.items ?? [] }
  private var latest: [DeskItem] { desk.doc?.latest ?? [] }
  private var pending: [DeskItem] {
    latest.filter { item in
      item.kind != "classification"
        && !desk.notes.contains {
          $0.item == item.id && $0.action == "decision" && $0.author == ProductionDesk.author
        }
    }
  }
  private var groups: [String: [DeskItem]] {
    let current = Set(latest.map(\.id))
    return Dictionary(
      grouping: items.filter { $0.kind != "classification" || current.contains($0.id) }.filter {
        filter.isEmpty
          || [$0.path, $0.title, $0.kind, $0.details, $0.reviewAccess?.access.label ?? ""].joined(
            separator: " "
          )
          .localizedCaseInsensitiveContains(filter)
      }, by: { $0.path.isEmpty ? "Shared assets" : $0.path })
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
          Picker("Section", selection: $tab) {
            Text("Home").tag(0)
            Text("Library").tag(1)
            Text("Notes").tag(2)
          }.pickerStyle(.segmented).padding(.horizontal)
          List {
            if tab == 0 {
              if let id = UserDefaults.standard.string(forKey: "last." + doc.id),
                let item = items.first(where: { $0.id == id })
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
            } else if tab == 1 {
              TextField("Find a title, date or collection", text: $filter).listRowBackground(
                Color.panel)
              ForEach(groups.keys.sorted(), id: \.self) { name in
                Section(name) { ForEach(groups[name] ?? []) { row($0) } }.listRowBackground(
                  Color.panel)
              }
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
          if desk.busy { ProgressView() }
          Spacer()
        }
      }.frame(maxWidth: .infinity).background(Color.ink)
        .navigationTitle(desk.doc?.title ?? "Productions").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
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
              Button("Connect folder", systemImage: "folder.badge.plus") { picking = true }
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
          if let access = item.reviewAccess {
            Label(access.access.label, systemImage: access.fixed ? "lock.fill" : "shield")
              .font(.caption.bold()).foregroundStyle(Color.accent)
          }
          Text(
            [item.path, item.kind.capitalized, "R\(item.revision)"].filter { !$0.isEmpty }.joined(
              separator: " · ")
          )
          .font(.caption).foregroundStyle(.secondary)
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
            Task { await desk.sync(request: item.id) }
          }
        }
      }
  }
}
