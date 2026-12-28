import AVFoundation
import Foundation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import ZIPFoundation

struct IdeaInbox: View {
  @ObservedObject var store: IdeaStore
  let shows: [String]
  let review: (URL) -> Void
  @Environment(\.scenePhase) private var phase
  @State var section = 0
  @State private var recordingRequest: UUID?
  @State private var retryVoice = false
  @State private var draft: StoryIdea?
  @State private var note = ""
  @State private var search = ""
  @State private var importing = false
  @State private var reply = false
  @State private var busy = false
  @State private var preview: URL?
  @State private var recorder: AVAudioRecorder?
  @State private var remove: Capture?

  var body: some View {
    List {
      Picker("View", selection: $section) {
        Text("Inbox (\(store.inbox.count))").tag(0)
        Text("References").tag(1)
        Text("Ideas").tag(2)
      }.pickerStyle(.segmented).disabled(recorder != nil || recordingRequest != nil)
      if retryVoice {
        Button("Retry saving voice memo") { store.attempt { try store.recoverVoice(); retryVoice = false } }
          .disabled(recorder != nil || recordingRequest != nil)
      }
      if section == 0 {
        Section("Capture on this device") {
          TextField("A thought or link", text: $note, axis: .vertical)
          HStack {
            Button("Save", systemImage: "tray.and.arrow.down") {
              store.attempt { try store.capture(note); note = "" }
            }.disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Spacer()
            Button("Files", systemImage: "folder") { importing = true }.disabled(recorder != nil || recordingRequest != nil)
            Spacer()
            Button(recorder == nil ? "Voice" : "Stop", systemImage: recorder == nil ? "mic" : "stop.fill") {
              if recorder != nil { finishRecording() }
              else if recordingRequest == nil {
                let request = UUID()
                recordingRequest = request
                Task { await record(request) }
              }
            }
          }.buttonStyle(.borderless).disabled(busy)
          if busy { ProgressView("Saving to this device…") }
        }
      }
      if section == 2 {
        Section {
          Button("New idea", systemImage: "lightbulb") { draft = StoryIdea() }
          Button("Import reply", systemImage: "arrow.down.doc") { reply = true }
        }
        ForEach(store.data.ideas.filter { matches($0.title + " " + $0.show + " " + $0.premise) }) { idea in
          NavigationLink {
            IdeaDetail(store: store, id: idea.id, shows: shows)
          } label: {
            VStack(alignment: .leading) {
              Text(idea.title).font(.headline)
              Text([idea.scope.rawValue,idea.show,idea.phase.rawValue].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
              if idea.needsReply { Label("Needs your reply", systemImage: "bubble.left").font(.caption) }
            }
          }
        }
      } else {
        let rows = (section == 0 ? store.inbox : store.data.assets).filter { matches($0.name + " " + $0.note) }
        if rows.isEmpty {
          Text(search.isEmpty ? "Share from Photos, Safari or Files to fesReview, or add a note." : "No matches")
            .foregroundStyle(.secondary)
        }
        ForEach(rows) { item in captureRow(item).disabled(recorder != nil || recordingRequest != nil) }
      }
    }
    .navigationTitle("Ideas").navigationBarTitleDisplayMode(.inline)
    .searchable(text: $search, prompt: "Search ideas and references")
    .toolbar { Button("New idea", systemImage: "plus") { draft = StoryIdea() }.disabled(recorder != nil || recordingRequest != nil) }
    .quickLookPreview($preview)
    .sheet(item: $draft) { idea in
      IdeaEditor(store: store, idea: idea, shows: shows) { section = 2; search = "" }
    }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
      store.attempt {
        let urls = try result.get()
        let queue = store.queue
        busy = true
        Task {
          defer { busy = false }
          do {
            try await BackgroundTransfer.run("Import idea attachments") {
              let batch = try CaptureBatch(queue, origin: "Files")
              for url in urls { try coordinatedRead(url) { try batch.add($0, name: url.lastPathComponent) } }
              try batch.commit()
            }
            try store.receive(queue)
          } catch { store.problem = error.localizedDescription }
        }
      }
    }
    .background {
      Color.clear.fileImporter(isPresented: $reply, allowedContentTypes: [.json]) { result in
        store.attempt {
          let url = try result.get()
          Task {
            do {
              let bytes = try await BackgroundTransfer.run("Import idea reply") {
                try coordinatedRead(url) { try DeskStore.bytes($0) }
              }
              try store.reply(bytes)
            } catch { store.problem = error.localizedDescription }
          }
        }
      }
    }
    .alert("Ideas", isPresented: .constant(store.problem != nil)) {
      Button("OK") { store.problem = nil }
    } message: { Text(store.problem ?? "") }
    .confirmationDialog("Delete this local capture?", isPresented: Binding(
      get: { remove != nil }, set: { if !$0 { remove = nil } }), presenting: remove) { item in
      Button("Delete from device", role: .destructive) { store.attempt { try store.remove(item) }; remove = nil }
      Button("Cancel", role: .cancel) { remove = nil }
    }
    .safeAreaInset(edge: .bottom) {
      if recorder != nil {
        Button("Stop recording and save", systemImage: "stop.circle.fill") { finishRecording() }
          .buttonStyle(.borderedProminent).tint(.red).padding(8)
      }
    }
    .onAppear {
      store.refresh()
      if recorder == nil && recordingRequest == nil {
        retryVoice = true
        store.attempt { try store.recoverVoice(); retryVoice = false }
      }
    }
    .onDisappear { finishRecording() }
    .onChange(of: phase) { _, next in
      if next == .active { store.refresh() } else if next == .background || recorder != nil { finishRecording() }
    }
  }
  private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedCaseInsensitiveContains(search) }
  private func captureRow(_ item: Capture) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(item.name).font(.headline).textSelection(.enabled)
      if !item.note.isEmpty && item.name != item.note { Text(item.note).textSelection(.enabled) }
      Text(item.origin + " · " + item.created.formatted()).font(.caption).foregroundStyle(.secondary)
      let links = store.data.ideas.filter { $0.refs.contains(item.id) }
      ForEach(links) { idea in
        NavigationLink(idea.title) { IdeaDetail(store: store, id: idea.id, shows: shows) }
      }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 18) { actions(item, linked: !links.isEmpty) }
        VStack(alignment: .leading, spacing: 10) { actions(item, linked: !links.isEmpty) }
      }.buttonStyle(.borderless)
    }.padding(.vertical, 4)
  }
  @ViewBuilder private func actions(_ item: Capture, linked: Bool) -> some View {
    if let url = item.url(in: store.files) {
      if item.canReview {
        if url.pathExtension == "otio" {
          Button("Locate project folder") { review(url) }
        } else { Button("Review") { review(url) } }
      }
      Button("Preview") { preview = url }
    }
    Button("New idea") { draft = StoryIdea(refs: [item.id]) }
    Menu("More", systemImage: "ellipsis.circle") {
      let filed = store.data.filed.contains(item.id)
      Button(filed ? "Return to Inbox" : "File in References") {
        store.attempt { try store.file(item, filed: !filed) }
      }
      if !linked { Button("Delete", role: .destructive) { remove = item } }
    }
  }
  private func record(_ request: UUID) async {
    let allowed = await AVAudioApplication.requestRecordPermission()
    guard recordingRequest == request else { return }
    recordingRequest = nil
    guard section == 0, recorder == nil, !busy, !importing, draft == nil else { return }
    guard allowed else {
      store.problem = "Allow microphone access in Settings."
      return
    }
    store.attempt {
      let audio = AVAudioSession.sharedInstance()
      try audio.setCategory(.playAndRecord, options: [.defaultToSpeaker])
      try audio.setActive(true)
      let url = try store.voiceDestination()
      let capture = try AVAudioRecorder(url: url, settings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1])
      guard capture.record() else { throw ReviewError("Unable to record.") }
      recorder = capture
    }
  }
  private func finishRecording() {
    recordingRequest = nil
    guard let recorder else { return }
    recorder.stop()
    self.recorder = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    retryVoice = true
    store.attempt {
      try store.recoverVoice()
      retryVoice = false
    }
  }
}

struct IdeaEditor: View {
  @ObservedObject var store: IdeaStore
  @State var idea: StoryIdea
  let shows: [String]
  var done: () -> Void = {}
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      Form {
        Section("Brief") {
          TextField("Title", text: $idea.title)
          Picker("For", selection: $idea.scope) {
            ForEach(StoryIdea.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }
          if idea.scope != .show {
            TextField("Show name", text: $idea.show)
            if !shows.isEmpty {
              Menu("Use existing show") { ForEach(shows, id: \.self) { name in Button(name) { idea.show = name } } }
            }
            TextField("Season (optional)", text: $idea.season)
          }
          TextField("What happens? What should we explore?", text: $idea.premise, axis: .vertical)
            .lineLimit(3...12)
        }
        if !store.data.assets.isEmpty {
          Section("Link references · kept on this device") {
            ForEach(store.data.assets) { item in
              Toggle(item.name, isOn: Binding(get: { idea.refs.contains(item.id) }, set: { add in
                if add { idea.refs.append(item.id) } else { idea.refs.removeAll { $0 == item.id } }
              }))
            }
          }
        }
      }.navigationTitle("Idea brief")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") {
              if idea.scope == .show { idea.show = ""; idea.season = "" }
              store.attempt { try store.put(idea); done(); dismiss() }
            }.disabled(!idea.valid)
          }
        }
        .interactiveDismissDisabled()
        .alert("Couldn’t save", isPresented: .constant(store.problem != nil)) {
          Button("OK") { store.problem = nil }
        } message: { Text(store.problem ?? "") }
    }
  }
}

struct IdeaDetail: View {
  @ObservedObject var store: IdeaStore
  let id: UUID
  let shows: [String]
  @State private var editing = false
  @State private var message = ""
  @State private var destination: StoryIdea.Phase?
  @State private var preview: URL?
  var body: some View {
    if let idea = store.data.ideas.first(where: { $0.id == id }) {
      List {
        Section(idea.phase.rawValue) {
          Text(idea.title).font(.title2.bold())
          Text([idea.scope.rawValue,idea.show,idea.season].filter { !$0.isEmpty }.joined(separator: " · "))
          if !idea.premise.isEmpty { Text(idea.premise).textSelection(.enabled) }
          if idea.editable { Button("Edit brief and references") { editing = true } }
          Menu("Change status") {
            ForEach(idea.next, id: \.self) { phase in Button(phase.rawValue) { destination = phase } }
          }
        }
        if !idea.refs.isEmpty {
          Section("References") {
            ForEach(store.data.assets.filter { idea.refs.contains($0.id) }) { ref in
              if let url = ref.url(in: store.files) { Button(ref.name) { preview = url } }
              if !ref.note.isEmpty { Text(ref.note).textSelection(.enabled) }
            }
          }
        }
        Section("Discussion") {
          ForEach(idea.entries) { entry in
            VStack(alignment: .leading) {
              Text(entry.kind + " · " + entry.time.formatted()).font(.caption).foregroundStyle(.secondary)
              Text(entry.text).textSelection(.enabled)
            }
          }
          TextField("Your thoughts or questions", text: $message, axis: .vertical)
          Button("Add to discussion") { store.attempt { try store.comment(idea, message); message = "" } }
            .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        if [.captured,.exploring,.proposed,.approved,.development].contains(idea.phase) {
          Section {
            NavigationLink(idea.phase == .approved || idea.phase == .development
              ? "Prepare development brief" : "Prepare for discussion") {
              IdeaHandoff(store: store, initial: idea)
            }
          } footer: { Text("Replies can be imported from Ideas. Editing the brief or discussion closes earlier requests.") }
        }
      }.navigationTitle("Idea").navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($preview)
        .sheet(isPresented: $editing) { IdeaEditor(store: store, idea: idea, shows: shows) }
        .confirmationDialog("Move to \(destination?.rawValue ?? "")?", isPresented: Binding(
          get: { destination != nil }, set: { if !$0 { destination = nil } }), titleVisibility: .visible,
          presenting: destination) { phase in
            Button("Confirm") { store.attempt { try store.move(idea, to: phase) } }
          } message: { _ in Text("Records your choice locally and closes any open request. No production work starts.") }
    }
  }
}

struct IdeaHandoff: View {
  @ObservedObject var store: IdeaStore
  let initial: StoryIdea
  private var idea: StoryIdea { store.data.ideas.first { $0.id == initial.id } ?? initial }
  @State private var selected = Set<UUID>()
  @State private var closing = false
  @State private var history = false
  private var output: URL? { idea.request.map(store.requestURL) }
  @State private var busy = false
  var body: some View {
    Form {
      Section {
        Text(idea.title).font(.headline)
        Text([idea.scope.rawValue, idea.show, idea.season].filter { !$0.isEmpty }.joined(separator: " · "))
        if !idea.premise.isEmpty { Text(idea.premise) }
        Text("This brief is included. Select only material cleared for the recipient.")
        if !idea.entries.isEmpty {
          Toggle("Include discussion and earlier drafts", isOn: Binding(
            get: { output == nil ? history : idea.sharedHistory == true }, set: { history = $0 }
          )).disabled(busy || output != nil)
          if output == nil ? history : idea.sharedHistory == true {
            ForEach(idea.entries) { entry in Text(entry.kind + " · " + entry.text) }
          }
        }
        if idea.request != nil && idea.sharedHistory != nil { Text("This request is saved. You can share the same ZIP again.").foregroundStyle(.secondary) }
      }
      if !idea.refs.isEmpty {
        Section("Include copies and notes") {
          ForEach(store.data.assets.filter { idea.refs.contains($0.id) }) { ref in
            Toggle(isOn: Binding(get: {
              output == nil ? selected.contains(ref.id) : (idea.included ?? []).contains(ref.id)
            }, set: { add in
              if add { selected.insert(ref.id) } else { selected.remove(ref.id) }
            })) {
              VStack(alignment: .leading) {
                Text(ref.name)
                if !ref.note.isEmpty && ref.name != ref.note { Text(ref.note) }
                Text(ref.origin + " · " + ref.created.formatted()).font(.caption)
              }
            }
          }
        }.disabled(busy || output != nil)
      }
      if busy { ProgressView("Preparing…") }
      else if let output {
        if idea.sharedHistory == nil {
          Text("Close this earlier request and prepare it again to confirm what will be shared.")
        } else if FileManager.default.fileExists(atPath: output.path) {
          ShareLink(item: output) { Label("Share request", systemImage: "square.and.arrow.up") }
          Text("Saved on this device. Share the ZIP or save it in the private exchange.")
        } else { Text("Local ZIP missing. Close this request to prepare another.") }
        Button("Close request", role: .destructive) { closing = true }
      } else {
        Button("Prepare ZIP") {
          busy = true
          Task {
            defer { busy = false }
            do {
              let original = idea
              let packet = try store.exchange(original, include: selected, history: history)
              let files = store.files
              let url = try await BackgroundTransfer.run("Prepare idea ZIP") { try Self.package(packet, files: files) }
              defer { try? FileManager.default.removeItem(at: url) }
              try store.prepared(packet, for: original, zip: url)
            } catch { store.problem = error.localizedDescription }
          }
        }
      }
    }.navigationTitle("Handoff")
      .confirmationDialog("Stop accepting replies and remove the local ZIP?", isPresented: $closing, titleVisibility: .visible) {
        Button("Close request", role: .destructive) { store.attempt { try store.closeRequest(idea); selected.removeAll(); history = false } }
      } message: { Text("Your brief and references stay on this device. Shared copies remain with recipients.") }
      .alert("Handoff", isPresented: .constant(store.problem != nil)) {
        Button("OK") { store.problem = nil }
      } message: { Text(store.problem ?? "") }
  }

  nonisolated static func package(_ exchange: IdeaExchange, files: URL) throws -> URL {
    let fm = FileManager.default
    let url = fm.temporaryDirectory.appendingPathComponent("Idea-" + exchange.request.uuidString + ".zip")
    let manifest = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: manifest) }
    do {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      let raw = try encoder.encode(exchange)
      guard raw.count <= 4_000_000, exchange.references.count <= 1024 else {
        throw ReviewError("Shorten the discussion or select fewer references.")
      }
      try raw.write(to: manifest, options: .atomic)
      let zip = try Archive(url: url, accessMode: .create)
      try zip.addEntry(with: "idea.json", fileURL: manifest)
      var bytes = raw.count
      for ref in exchange.references {
        guard let file = ref.file else { continue }
        guard file == ref.id.uuidString + "." + (file as NSString).pathExtension,
          Capture.types.contains((file as NSString).pathExtension) else { throw IdeaFailure.invalid }
        let source = try Review.regularFile(files.appendingPathComponent(file))
        bytes += try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes <= 4_000_000_000 else { throw ReviewError("Select less than 4 GB of attachments.") }
        try zip.addEntry(with: "References/" + file, fileURL: source)
      }
      return url
    } catch { try? fm.removeItem(at: url); throw error }
  }
}
