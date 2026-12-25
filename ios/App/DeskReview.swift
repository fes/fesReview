import AVFoundation
import SceneKit
import SwiftUI

struct DeskReview: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  @State private var activityTime = Date()
  private var activity: DeskActivity? { desk.doc?.activity?[item.id] }
  private var productionPhase: DeskActivity.Display { activity?.display(at: activityTime) ?? .unknown }
  @State private var block = ""
  @State private var jump = 0
  @State private var comment = ""
  @State private var suggestion = ""
  @State private var action = "note"
  @State private var decision = ""
  @State private var reviewed = false
  private var scoped: Bool { action == "decision" && item.decisionMode != nil }
  @State private var decisionSaved = false
  private var trimmed: String { comment.trimmingCharacters(in: .whitespacesAndNewlines) }
  private func decisionTitle(_ choice: String) -> String {
    switch choice {
    case "pass": item.decisionMode?.approval ?? "Pass"
    case "notes": "Approve with notes"
    case "check": "Check in draft"
    case "rework": "Request changes"
    default: "Hold for review"
    }
  }
  private var notePrompt: String {
    switch decision {
    case "pass": "Optional production notes"
    case "check": "What should we check when you see the draft?"
    case "notes": "What should the team keep in mind?"
    case "rework": "What needs to change before work continues?"
    default: "What still needs a decision?"
    }
  }
  private var canSave: Bool {
    if voice != nil { return false }
    if scoped {
      return item.decisionMode?.choice(decision, reviewed: reviewed, note: trimmed) != nil
    }
    return clip != nil || !trimmed.isEmpty
  }
  @State private var answers = [String: String]()
  @State private var setup = ""
  @State private var parent: String?
  @State private var compose = false
  @State private var hidden = false
  @State private var reading = false
  @State private var changes = false
  @State private var selected = 0
  @State private var compare = false
  @State private var overlay = false
  @State private var opacity = 0.5
  @State private var zoom: CGFloat = 1
  @State private var editing: FrameEdit?
  @State private var marks: [Mark] = []
  @State private var attachment: UIImage?
  @State private var player: TimelinePlayer?
  @State private var opening = false
  @State private var draftAnchor: [String: String] = [:]
  @State private var error: String?
  @State private var inspecting: URL?
  @State private var voice: AVAudioRecorder?
  @State private var clip: URL?
  @State private var playback: AVAudioPlayer?
  @StateObject private var stage = DeskStage()
  @StateObject private var model = DeskModel()
  @Environment(\.scenePhase) private var phase

  private var previous: DeskItem? { desk.doc?.previous(item) }
  private var entries: [DeskEvent] {
    let ids = Set(desk.doc?.items.filter { $0.subject == item.subject }.map(\.id) ?? [])
    return desk.notes.filter { ids.contains($0.item) }
  }
  private var media: DeskItem.Media? {
    item.media.indices.contains(selected) ? item.media[selected] : nil
  }
  private var ext: String { media.map { desk.file($0.file).pathExtension } ?? "" }
  private var isModel: Bool { ["glb", "usdz"].contains(ext) }
  private var motion: Bool { ["mov", "mp4", "wav", "m4a"].contains(ext) }
  private var photo: UIImage? {
    guard let media, ["png", "jpg", "jpeg"].contains(ext) else { return nil }
    return UIImage(contentsOfFile: desk.file(media.file).path)
  }

  @ViewBuilder private func assignmentControls(_ job: DeskAssignment, listen: Bool) -> some View {
    if !listen {
      DisclosureGroup("Recording candidates · \(job.cues.count) cues") {
        LazyVStack(alignment: .leading, spacing: 8) {
          ForEach(job.cues.sorted { ($0.state == .fits ? 1 : 0, $0.number) <
            ($1.state == .fits ? 1 : 0, $1.number) }) { cue in
            HStack {
              Text("Cue \(cue.number)").bold()
              Text(cue.label).foregroundStyle(cue.state == .timing ? Color.orange : Color.secondary)
            }.font(.subheadline)
          }
        }.padding(.vertical, 6)
      }
    }
    if let code = job.code {
      let path = "~/Library/Application Support/fesReview/Assignments/\(code)/index.html"
      Text("On the production Mac, use Finder → Go → Go to Folder. Open this file.")
      Text(path).font(.footnote.monospaced()).textSelection(.enabled)
      Button("Copy Mac path", systemImage: "doc.on.doc") {
        UIPasteboard.general.setItems([["public.utf8-plain-text": path]],
          options: [.expirationDate: Date().addingTimeInterval(600)])
      }.buttonStyle(.bordered)
      Text(listen
        ? "Open only the player for a new listener. After full playback they complete the form and download the review for production to import."
        : "Compare takes in the playback list. Production must confirm the selections before the mix can advance.")
        .font(.subheadline)
    } else if desk.requestedAssignment(item, job) {
      Label("Requested · Sync for the Mac’s confirmation", systemImage: "clock")
    } else if desk.paired {
      Button(listen ? "Create listener assignment" : "Prepare playback list",
             systemImage: listen ? "headphones" : "waveform") {
        do { try desk.createAssignment(item, token: job.token) }
        catch { self.error = error.localizedDescription }
      }.buttonStyle(.borderedProminent)
      Text(listen
        ? "Choose someone unfamiliar with the episode. You’ll get a private player on the Mac to hand to them. No invitation is sent."
        : "The Mac checks available takes and lists missing lines. No take is selected and no credits are spent.")
        .font(.caption).foregroundStyle(.secondary)
    } else {
      Text("Pair Auto-Send to create this assignment.").font(.subheadline)
    }
  }

  @ViewBuilder private func nextStep(_ step: DeskStep) -> some View {
    if let job = step.assignment {
      assignmentControls(job, listen: step.kind == .listen)
    }
    if let claims = step.claims, !claims.isEmpty {
      DisclosureGroup("View flagged claims (\(claims.count))") {
        ForEach(claims.keys.sorted(), id: \.self) { name in
          VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.caption.bold()).foregroundStyle(.secondary)
            let ids = claims[name] ?? []
            if ids.isEmpty { Text("Check the original on the production computer.") }
            ForEach(ids, id: \.self) { id in
              if let passage = item.blocks.first(where: { $0.id == id }) {
                Button {
                  block = id
                  jump += 1
                } label: {
                  VStack(alignment: .leading, spacing: 3) {
                    Text(passage.text).font(.subheadline).foregroundStyle(.primary)
                    Label("Go to \(id)", systemImage: "arrow.down").font(.caption.bold())
                  }
                }.buttonStyle(.borderless)
              }
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
        }
      }.padding(.vertical, 6)
    }
    if step.ok == false && step.assignment == nil {
      Text("The Mac couldn’t refresh this revision. Retry the check or contact production.")
        .font(.subheadline)
    }
  }

  @ViewBuilder private func checkControl(_ step: DeskStep) -> some View {
    if step.canRequestCheck, let key = step.key, desk.paired {
      if desk.requestedCheck(item, key: key) {
        Label("Check requested · Sync for the result", systemImage: "clock").font(.subheadline)
      } else {
        Button(step.ok == false ? "Retry Mac check" : step.kind.title, systemImage: "desktopcomputer") {
          do { try desk.recheck(item, key: key) } catch { self.error = error.localizedDescription }
        }.buttonStyle(.bordered)
        Text("Checks status only. It can’t approve this step.").font(.caption).foregroundStyle(.secondary)
      }
    } else if step.canRequestCheck {
      Text("Pair Auto-Send to request a check.").font(.caption)
    } else if step.key == nil && step.ok != true {
      Text("Production must restore processing on the Mac.").font(.caption)
    }
  }

  @ViewBuilder private func productionTools(_ step: DeskStep?) -> some View {
    if let checked = step?.checked ?? activity?.checked {
      let when = Date(timeIntervalSince1970: Double(checked))
      Text("Last check · \(when.formatted(date: .abbreviated, time: .shortened))")
        .font(.caption).foregroundStyle(.secondary)
    }
    if let step, step.ok != false { checkControl(step) }
    if let key = desk.doc?.followUps?[item.id] {
      if desk.hasFollowUp(item, key: key) {
        Label("Priority requested", systemImage: "clock")
      } else if desk.paired {
        Button(productionPhase == .queued ? "Move up queue" : "Flag for production", systemImage: "flag") {
          do { try desk.prioritize(item, key: key) }
          catch { self.error = error.localizedDescription }
        }.buttonStyle(.bordered)
      } else {
        Text("Pair Auto-Send to request priority.").font(.caption)
      }
    }
    handoff
  }

  private var handoff: some View {
    Button("Copy handoff for operator", systemImage: "doc.on.doc") {
      let route = desk.doc?.steps?[item.id]?.kind.handoff ?? "Inspect the assignment, returns and production diagnostics."
      UIPasteboard.general.setItems([["public.utf8-plain-text":
        "\(item.path) · R\(item.revision) · \(route)"]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
      copiedHandoff = true
    }.font(.subheadline).accessibilityHint("Copy an episode reference and next step on this device")
    .alert("Handoff copied", isPresented: $copiedHandoff) {
      Button("OK", role: .cancel) {}
    } message: { Text("Paste the reference into your production session. Nothing was sent automatically.") }
  }

  @State private var copiedHandoff = false
  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          HStack {
            Text(item.kind.uppercased() + "   ·   R\(item.revision)").font(.caption.bold())
              .foregroundStyle(Color.accent)
            Spacer()
            if let previous {
              Button(changes ? "Current" : "Changes") { changes.toggle() }
              Button("R\(previous.revision)") { Task { await desk.open(previous) } }
            }
          }
          Color.clear.frame(height: 1).id("desk-top")
          if let request = desk.doc?.requests[item.id], request.state == .waiting {
            VStack(alignment: .leading, spacing: 6) {
              let step = desk.doc?.steps?[item.id]
              Label(step?.heading ?? productionPhase.rawValue,
                    systemImage: step?.needsHuman == true && step?.ok != false ? "person.badge.clock" : productionPhase.icon)
                .font(.headline)
              Text(request.label).font(.body)
              if let step {
                nextStep(step)
                if step.ok == false && step.assignment == nil { checkControl(step) }
              }
              if productionPhase == .stale {
                Text("Sync to check whether work is still running.").font(.caption)
              } else if productionPhase == .running || productionPhase == .checking {
                Text("Sync for the result.").font(.caption)
              } else if let step, step.needsHuman {
                DisclosureGroup("Production details") {
                  VStack(alignment: .leading, spacing: 8) { productionTools(step) }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                }.font(.subheadline)
              } else {
                productionTools(step)
              }
            }.frame(maxWidth: .infinity, alignment: .leading).padding().background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
          } else if let request = desk.doc?.requests[item.id], request.state == .action,
            desk.decisionStatus(item) != nil {
            Text("Decision saved · Sync to check whether production advanced.").font(.caption)
            handoff
          }
          if item.kind != "story" {
            if activity != nil {
              DisclosureGroup("AI data access") { accessPanel }.font(.subheadline)
            } else { accessPanel }
          }
          if !item.details.isEmpty { Text(item.details).foregroundStyle(.secondary) }
          if !item.blocks.isEmpty { script }
          if let media {
            if ["zip", "fesrev"].contains(ext) {
              Button("Open " + item.kind.capitalized, systemImage: item.icon) { openProject(media) }
                .buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
              Text(
                "Closing the project sends a feedback snapshot through this production’s exchange."
              )
              .font(.footnote).foregroundStyle(.secondary)
            } else if isModel {
              DeskModelView(model: model, url: desk.file(media.file))
            } else if motion {
              DeskStageView(stage: stage, item: item, files: item.media.map { desk.file($0.file) })
              if item.kind == "scene" || item.kind == "cut" {
                Button("Frame review and comparison", systemImage: "film") { openProject(media) }
              }
            } else {
              gallery
            }
          }
          relationships
          if !hidden {
            Divider()
            Text("Feedback · \(entries.count)").font(.headline)
            ForEach(entries) { e in entry(e) }
          }
        }.padding().frame(maxWidth: 900).frame(maxWidth: .infinity)
      }.onChange(of: jump) { _, _ in
        withAnimation { proxy.scrollTo(block.isEmpty ? "desk-top" : block, anchor: .top) }
      }
    }.background(Color.ink)
      .navigationTitle(item.kind == "story" ? "Spoken story" : item.title)
      .navigationBarTitleDisplayMode(.inline)
      .safeAreaInset(edge: .bottom) {
        HStack {
          Button(activity == nil ? "Note" : "Send note to production", systemImage: "square.and.pencil") { start() }
          Spacer()
          if photo != nil || isModel || (motion && item.kind != "audio") {
            Button("Mark up", systemImage: "pencil.tip.crop.circle") { capture() }
            Spacer()
          }
          if let status = desk.decisionStatus(item) {
            if activity == nil {
              Text(status).font(.caption.bold()).foregroundStyle(.secondary)
            }
          } else if item.kind != "classification" {
            Menu {
              if let mode = item.decisionMode {
                Button(decisionTitle("pass")) { start("decision", "pass") }
                Button(decisionTitle("notes")) { start("decision", "notes") }
                if mode == .draft {
                  Button(decisionTitle("check")) { start("decision", "check") }
                }
                Button(decisionTitle("rework")) { start("decision", "rework") }
                Button(decisionTitle("uncertain")) { start("decision", "uncertain") }
              } else {
                Button("Pass") { start("decision", "Pass") }
                Button("Rework") { start("decision", "Rework") }
                Button("Uncertain") { start("decision", "Uncertain") }
              }
            } label: {
              Label("Decide", systemImage: "checkmark.circle")
            }
          }
        }.font(.subheadline.bold()).frame(minHeight: 46).padding(.horizontal).background(
          .regularMaterial)
      }
      .disabled(opening)
      .overlay {
        if opening {
          ProgressView("Preparing…").padding().background(
            .regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
      }
      .sheet(isPresented: $reading) {
        NavigationStack {
          VStack(spacing: 0) {
            Text(
              "Select text and choose Speak if Speak Selection is enabled. Listening does not confirm a personal read-aloud."
            )
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            ReadingCopy(text: item.readingCopy)
          }
          .navigationTitle("Reading copy · R" + String(item.revision))
          .navigationBarTitleDisplayMode(.inline)
          .toolbar { Button("Done") { reading = false } }
        }
      }
      .sheet(isPresented: $compose, onDismiss: {
        cleanVoice()
        if decisionSaved {
          decisionSaved = false
          desk.finishDecision(item)
        }
      }) { composer }
      .fullScreenCover(item: $editing, onDismiss: { if attachment != nil { compose = true } }) {
        frame in
        ImageMarkup(edit: frame) { shapes in
          try Mark.validate(shapes)
          marks = shapes
          attachment = frame.image
        }.interactiveDismissDisabled()
      }
      .fullScreenCover(
        isPresented: Binding(get: { player != nil }, set: { if !$0 { player = nil } })
      ) {
        if let player {
          ProjectView(p: player, opening: $opening) { returnFeedback(player.project) }
            .interactiveDismissDisabled()
        }
      }
      .sheet(isPresented: Binding(get: { inspecting != nil }, set: { if !$0 { inspecting = nil } }))
    {
      if let inspecting { ShareSheet(url: inspecting) { _ in self.inspecting = nil } }
    }
      .alert("Review", isPresented: .constant(error != nil)) {
        Button("OK") { error = nil }
      } message: {
        Text(error ?? "")
      }
      .activityClock(desk.doc, time: $activityTime)
      .onDisappear {
        stage.pause()
        playback?.stop()
      }
      .onChange(of: phase) { _, p in
        if p != .active {
          stage.pause()
          voice?.stop()
          voice = nil
        }
      }
  }

  private var script: some View {
    let canCheck = item.decisionMode == .draft && desk.decisionStatus(item) == nil
    return VStack(alignment: .leading, spacing: 12) {
      if !hidden && (item.kind == "story" || item.kind == "direction") {
        Button("Reading copy", systemImage: "text.book.closed") {
          stage.pause()
          playback?.stop()
          reading = true
        }.font(.subheadline.bold())
      }
      if item.kind == "story" {
        Button(
          hidden ? "Show text" : "Hide for retelling", systemImage: hidden ? "eye" : "eye.slash"
        ) { hidden.toggle() }
        .font(.subheadline)
      }
      if hidden {
        Text("Retell what happened and why. Where did you need a clue?").font(.title3)
      } else {
        ForEach(item.blocks) { b in
          let old = previous?.blocks.first { $0.id == b.id }
          VStack(alignment: .leading, spacing: 5) {
            if changes && old?.text != b.text {
              Text(old?.text ?? "New passage").strikethrough(old != nil).foregroundStyle(.orange)
            }
            Text(b.text).font(.system(.title3, design: .serif)).lineSpacing(6).textSelection(
              .enabled)
            HStack {
              if item.kind != "story" { Text(b.id).foregroundStyle(.secondary) }
              Spacer()
              if canCheck {
                Button("Check in draft") {
                  block = b.id
                  start("decision", "check")
                }
              }
              Button(block == b.id ? "Selected" : "Annotate", systemImage: "text.bubble") {
                block = b.id
                start()
              }
            }.font(.caption)
          }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(
              block == b.id ? Color.accent.opacity(0.14) : Color.panel,
              in: RoundedRectangle(cornerRadius: 12))
        }
        if changes, let previous {
          ForEach(previous.blocks.filter { old in !item.blocks.contains { $0.id == old.id } }) {
            Text("Removed · " + $0.text).strikethrough().foregroundStyle(.orange)
          }
        }
      }
    }
  }

  private var gallery: some View {
    VStack(spacing: 12) {
      if item.media.count > 1 {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack {
            ForEach(item.media.indices, id: \.self) { i in
              Button(item.media[i].label) { selected = i }.buttonStyle(.bordered)
                .tint(i == selected ? Color.accent : .secondary)
            }
          }
        }
        HStack {
          Toggle("Compare", isOn: $compare)
          if compare { Toggle("Overlay", isOn: $overlay) }
        }.font(.subheadline)
        if compare && overlay { Slider(value: $opacity) }
      }
      GeometryReader { g in
        let width = g.size.width * zoom
        let second = (selected + 1) % item.media.count
        ScrollView([.horizontal, .vertical]) {
          if compare && !overlay {
            HStack(spacing: 2) {
              picture(selected)
              picture(second)
            }.frame(width: width, height: g.size.height * zoom)
          } else {
            ZStack {
              picture(selected)
              if compare { picture(second).opacity(opacity) }
            }.frame(width: width, height: g.size.height * zoom)
          }
        }.background(.black).clipShape(RoundedRectangle(cornerRadius: 10))
      }.frame(height: 340)
      HStack {
        Image(systemName: "minus.magnifyingglass")
        Slider(value: $zoom, in: 1...5)
        Image(systemName: "plus.magnifyingglass")
      }
      if compare {
        Text(
          "Compare with " + item.media[(selected + 1) % item.media.count].label
            + " · markup applies to " + item.media[selected].label
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder func picture(_ i: Int) -> some View {
    if let image = UIImage(contentsOfFile: desk.file(item.media[i].file).path) {
      Image(uiImage: image).resizable().scaledToFit()
    } else {
      Text("Image unavailable")
    }
  }

  @ViewBuilder private var relationships: some View {
    let related =
      desk.doc?.items.filter { item.refs.contains($0.id) || $0.refs.contains(item.id) } ?? []
    if !related.isEmpty {
      DisclosureGroup("Related items · \(related.count)") {
        ForEach(related) { other in
          Button(other.title + " · R\(other.revision)") { Task { await desk.open(other) } }.padding(
            6)
        }
      }
    }
  }

  private func entry(_ e: DeskEvent) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        e.action.capitalized + " · R\(e.revision) · "
          + Date(timeIntervalSince1970: e.created).formatted()
      )
      .font(.caption).foregroundStyle(Color.accent)
      if let passage = e.anchor["quote"] {
        Text(passage).italic().foregroundStyle(.secondary)
        if !item.blocks.contains(where: { $0.id == e.anchor["block"] && $0.text == passage }) {
          Text("Passage changed · check again").font(.caption.bold()).foregroundStyle(.orange)
        }
      }
      if let value = e.anchor["proposedAccess"], let level = ReviewAccess.Level(rawValue: value) {
        Text("Proposed AI review · " + level.label).font(.subheadline.bold())
      }
      if item.decisionMode != nil, e.action == "decision", let choice = e.anchor["decision"],
        e.text != decisionTitle(choice)
      { Text(decisionTitle(choice)).font(.headline) }
      Text(e.text).textSelection(.enabled)
      if let suggestion = e.anchor["suggestion"] {
        Text("Suggested · " + suggestion).foregroundStyle(.mint)
      }
      ForEach(e.attachments, id: \.self) { file in
        if file.hasSuffix(".png"), let image = UIImage(contentsOfFile: desk.file(file).path) {
          Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 240)
        } else if file.hasSuffix(".m4a") {
          Button("Play recording", systemImage: "play.fill") {
            do {
              playback = try AVAudioPlayer(contentsOf: desk.file(file))
              playback?.play()
            } catch { self.error = error.localizedDescription }
          }
        } else {
          Button("Share attachment") { inspecting = desk.file(file) }
        }
      }
      HStack {
        Button("Reply") { start("reply", "", e.id) }
        if item.id == e.item {
          Button("Locate") {
            hidden = false
            block = e.anchor["block"] ?? ""
            jump += 1
            if let i = item.media.firstIndex(where: { $0.file == e.anchor["file"] }) {
              selected = i
            }
            if motion { stage.restore(e.anchor) }
            if isModel { model.restore(e.anchor) }
          }
        }
        Spacer()
        Menu("Status") {
          ForEach(
            [
              "acknowledged", "working", "ready", "verified", "retained", "deferred", "reopen",
              "withdrawn",
            ], id: \.self
          ) { state in
            Button(state.capitalized) { start(state, "", e.id) }
          }
        }
      }.font(.subheadline)
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(
      Color.panel, in: RoundedRectangle(cornerRadius: 12))
  }

  @ViewBuilder private var accessPanel: some View {
    VStack(alignment: .leading, spacing: 8) {
      let current = item.reviewAccess
      Label(
        "AI data access · " + (current?.access.label ?? "Unclassified"),
        systemImage: current?.fixed == true ? "lock.fill" : "shield"
      )
      .font(.headline)
      Text("The producer confirms changes to what AI may access.")
        .font(.footnote).foregroundStyle(.secondary)
      if let current, !current.fixed {
        Menu("Propose a change") {
          ForEach(ReviewAccess.Level.allCases, id: \.rawValue) { level in
            if level != current.access {
              Button(level.label) {
                prepare("note", "", nil)
                draftAnchor["proposedAccess"] = level.rawValue
                draftAnchor["accessAsset"] = current.asset
                draftAnchor["accessPrevious"] = current.previous
                compose = true
              }
            }
          }
        }
      }
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
  }

  func prepare(_ kind: String, _ initial: String, _ reply: String?) {
    stage.pause()
    playback?.stop()
    decision = kind == "decision" ? initial.lowercased() : ""
    answers = [:]
    setup = block
    action = kind
    reviewed = false
    comment = scoped || decision == "rework" ? "" : initial
    parent = reply
    suggestion = ""
    draftAnchor = [:]
    marks = []
    attachment = nil
    if !hidden, let line = item.blocks.first(where: { $0.id == block }) {
      draftAnchor["block"] = line.id
      draftAnchor["quote"] = line.text
    }
    if let media { draftAnchor["file"] = media.file }
    if motion { draftAnchor.merge(stage.anchor) { _, new in new } }
    if isModel {
      model.playing = false
      model.view.isPlaying = false
      draftAnchor.merge(model.anchor) { _, new in new }
    }
  }
  func start(_ kind: String = "note", _ initial: String = "", _ reply: String? = nil) {
    prepare(kind, initial, reply)
    compose = true
  }
  func capture() {
    prepare("note", "Marked frame", nil)
    Task {
      do {
        let frame: UIImage
        if let photo {
          frame = photo
        } else if isModel {
          frame = model.view.snapshot()
        } else {
          frame = try await stage.snapshot()
        }
        let t = CMTime(seconds: stage.time, preferredTimescale: 60000)
        editing = FrameEdit(note: Note(Anchor([t], 0)), image: frame)
      } catch { self.error = error.localizedDescription }
    }
  }
  private var scopeExplanation: String {
    switch decision {
    case "check":
      "Proceed to a draft. This creative question stays open until you review the result. Request changes for safety or factual concerns."
    case "rework", "uncertain":
      "Keep this stage on hold until the team addresses your note."
    default:
      item.decisionMode == .draft
        ? "The script and direction are ready for a draft. Spending and release require separate approval."
        : "This decision covers only the current stage and revision."
    }
  }

  var composer: some View {
    NavigationStack {
      Form {
        if action == "note", desk.doc?.steps?[item.id]?.needsHuman == true,
          draftAnchor["proposedAccess"] == nil {
          Text("This note gives production guidance. It can’t sign off or override a review.")
            .font(.subheadline).foregroundStyle(.secondary)
        }
        if let quote = draftAnchor["quote"] {
          Section("Passage") {
            Text(quote)
            if scoped {
              Button("Remove passage") {
                draftAnchor = DeskItem.DecisionMode.removingPassage(draftAnchor)
              }
            }
            if !scoped { TextField("Suggested wording", text: $suggestion, axis: .vertical) }
          }
        }
        if scoped {
          Section(decisionTitle(decision)) {
            Text(scopeExplanation).font(.subheadline)
            ForEach(item.questions ?? []) { question in
              Label(question.text, systemImage: "circle.small.filled").font(.subheadline)
            }
            Toggle("I personally reviewed these points", isOn: $reviewed)
          }
        } else if action == "decision" {
          if decision == "rework" && !item.blocks.isEmpty {
            Section("Correction") {
              Picker("Problem", selection: $block) {
                Text("Choose passage").tag("")
                ForEach(item.blocks) { b in Text(b.id + " · " + b.text.prefix(36)).tag(b.id) }
              }
              Picker("Earliest setup", selection: $setup) {
                Text("Choose passage").tag("")
                ForEach(item.blocks) { b in Text(b.id + " · " + b.text.prefix(36)).tag(b.id) }
              }
              if draftAnchor["quote"] == nil {
                TextField("Suggested correction", text: $suggestion, axis: .vertical)
              }
            }
          }
          ForEach(item.questions ?? []) { q in
            Section {
              Text(q.text)
              TextField(
                "Your answer",
                text: Binding(get: { answers[q.id] ?? "" }, set: { answers[q.id] = $0 }),
                axis: .vertical)
            }
          }
        }
        if let value = draftAnchor["proposedAccess"],
          let level = ReviewAccess.Level(rawValue: value)
        {
          Text("Proposed AI review · " + level.label + ". Enter your reason below.")
        }
        Section(scoped ? "Notes" : (action == "decision" ? decision.capitalized : action.capitalized)) {
          TextField(scoped ? notePrompt : "What should happen here?", text: $comment, axis: .vertical)
            .lineLimit(3...12)
          if scoped && decision != "pass" {
            Text("Type or dictate a short note. Recordings are optional attachments.")
              .font(.footnote).foregroundStyle(.secondary)
          }
          Button(
            voice != nil ? "Stop recording" : (clip == nil ? "Record voice" : "Record again"),
            systemImage: voice == nil ? "mic" : "stop.fill"
          ) { record() }
          if clip != nil, voice == nil { Text("Recording attached").font(.caption) }
          if let attachment {
            Image(uiImage: attachment).resizable().scaledToFit().frame(maxHeight: 150)
          }
        }
      }
      .navigationTitle("Feedback").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { compose = false } }
        ToolbarItem(placement: .confirmationAction) {
          Button(scoped ? "Submit decision" : "Save") { save() }.disabled(!canSave)
        }
      }
      .alert("Feedback", isPresented: .constant(error != nil)) {
        Button("OK") { error = nil }
      } message: {
        Text(error ?? "")
      }
    }.interactiveDismissDisabled()
  }
  func record() {
    if let voice {
      voice.stop()
      self.voice = nil
      return
    }
    Task {
      guard await AVAudioApplication.requestRecordPermission() else {
        error = "Allow microphone access in Settings."
        return
      }
      do {
        cleanVoice()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, options: [.defaultToSpeaker])
        try session.setActive(true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
          UUID().uuidString + ".m4a")
        let rec = try AVAudioRecorder(
          url: url,
          settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
          ])
        guard rec.record() else { throw ReviewError("Unable to record.") }
        voice = rec
        clip = url
      } catch { self.error = error.localizedDescription }
    }
  }
  func cleanVoice() {
    voice?.stop()
    voice = nil
    if let clip { try? FileManager.default.removeItem(at: clip) }
    clip = nil
    try? AVAudioSession.sharedInstance().setCategory(.playback)
  }
  func save() {
    do {
      var submission = draftAnchor
      guard compose, canSave, !decisionSaved else { return }
      var text = comment.isEmpty ? "Voice feedback" : comment
      if scoped, let mode = item.decisionMode {
        (text, submission) = try mode.submission(
          decision, reviewed: reviewed, comment: comment, anchor: draftAnchor)
      } else if action == "decision" {
        submission["decision"] = decision
        for q in item.questions ?? [] {
          guard let answer = answers[q.id],
            !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else { throw ReviewError("Answer each question before submitting.") }
          submission["answer." + q.id] = answer
        }
        if decision == "rework" && !item.blocks.isEmpty {
          guard let a = item.blocks.firstIndex(where: { $0.id == setup }),
            let b = item.blocks.firstIndex(where: { $0.id == block }), a <= b,
            !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else {
            throw ReviewError(
              "Choose the problem and earlier setup. Describe the gap and a correction.")
          }
          submission["setup"] = setup
          submission["block"] = block
          submission["quote"] = item.blocks[b].text
        }
      }
      if submission["proposedAccess"] != nil,
        comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        throw ReviewError("Explain why this classification should change.")
      }
      var files = [String]()
      if let attachment {
        files.append(try desk.save(MarkGeometry.png(attachment, marks: marks), ext: "png"))
        submission["marks"] = String(decoding: try JSONEncoder().encode(marks), as: UTF8.self)
      }
      if let clip { files.append(try desk.save(Data(contentsOf: clip), ext: "m4a")) }
      if !suggestion.isEmpty { submission["suggestion"] = suggestion }
      try desk.add(
        item, action: action, text: text,
        anchor: submission, parent: parent, attachments: files)
      decisionSaved = scoped
      compose = false
    } catch { self.error = error.localizedDescription }
  }
  func openProject(_ media: DeskItem.Media) {
    stage.pause()
    opening = true
    let url = desk.file(media.file)
    let local = desk.root
    let selection = item
    Task {
      do {
        let project = try await Task.detached {
          if ["mov", "mp4"].contains(url.pathExtension) {
            let timeline = "timeline-" + selection.id + ".otio"
            let file = local.appendingPathComponent(timeline)
            if !FileManager.default.fileExists(atPath: file.path) {
              var t = try await EditTimeline.make(
                local, paths: selection.media.map(\.file), compare: selection.media.count > 1)
              t.name = selection.title
              t.shots[0].name = selection.title
              for i in selection.media.indices {
                t.shots[0].takes[i].label = selection.media[i].label
              }
              try DeskStore.immutable(t.data(), file)
            }
            return try await EditTimeline.read(timeline, in: local)
          }
          guard let folder = try ProjectArchive.unpackIfPresent(url),
            let file = try FileManager.default.contentsOfDirectory(atPath: folder.path).first(
              where: { $0.lowercased().hasSuffix(".otio") })
          else { throw ReviewError("This item requires an OTIO project ZIP.") }
          return try await EditTimeline.read(file, in: folder)
        }.value
        player = TimelinePlayer(project)
        opening = false
      } catch {
        self.error = error.localizedDescription
        opening = false
      }
    }
  }
  func returnFeedback(_ project: EditTimeline) {
    player = nil
    opening = true
    Task {
      defer { opening = false }
      do {
        let export = try await Task.detached { try project.exportFeedback() }.value
        defer { try? FileManager.default.removeItem(at: export.url) }
        let name = export.sha256 + ".zip"
        if !FileManager.default.fileExists(atPath: desk.file(name).path) {
          try FileManager.default.copyItem(at: export.url, to: desk.file(name))
        }
        try desk.add(
          item, action: "snapshot", text: "Project feedback", anchor: ["project": project.id],
          attachments: [name])
      } catch { self.error = error.localizedDescription }
    }
  }
}

// Keep editorial controls, earlier revisions and decision forms out of the reading copy.
// Selection and accessibility commands stay entirely under the reader's control.
private struct ReadingCopy: UIViewRepresentable {
  let text: String
  func makeUIView(context: Context) -> UITextView {
    let view = UITextView()
    view.backgroundColor = .clear
    view.textColor = .label
    view.isEditable = false
    view.isSelectable = true
    view.adjustsFontForContentSizeCategory = true
    view.font = .preferredFont(forTextStyle: .title3)
    view.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
    view.text = text
    return view
  }

  func updateUIView(_ view: UITextView, context: Context) {
    if view.text != text { view.text = text }
  }
}
