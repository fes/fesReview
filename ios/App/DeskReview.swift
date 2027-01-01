import AVFoundation
import Combine
import ZIPFoundation
import CryptoKit
import UniformTypeIdentifiers
import SceneKit
import SwiftUI

private final class VoiceCompletion: NSObject, AVAudioRecorderDelegate {
  let complete: @MainActor @Sendable (Bool) -> Void
  init(_ complete: @escaping @MainActor @Sendable (Bool) -> Void) { self.complete = complete }
  func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
    Task { @MainActor [complete] in complete(flag) }
  }
  func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
    Task { @MainActor [complete] in complete(false) }
  }
}

enum VoiceReplacement {
  static func mayStart(_ request: UUID, current: UUID, composing: Bool, phase: ScenePhase) -> Bool {
    request == current && composing && phase == .active
  }
  static func cancel(_ url: URL) { try? FileManager.default.removeItem(at: url) }
  static func finish(_ url: URL, active: Bool, clip: inout URL?) throws {
    let old = clip
    do {
      clip = try commit(url, replacing: old, active: active)
    } catch {
      if old != url { cancel(url) }
      throw error
    }
    if let old { cancel(old) }
  }

  static func commit(_ candidate: URL, replacing original: URL?, active: Bool) throws -> URL {
    guard active, candidate != original, let audio = try? AVAudioPlayer(contentsOf: candidate),
          audio.duration.isFinite, audio.duration > 0, audio.prepareToPlay() else {
      throw ReviewError("Recording interrupted or empty. Your earlier attachment is unchanged.")
    }
    return candidate
  }
}

struct DeskReview: View {
  @ObservedObject var desk: ProductionDesk
  @State private var previewConfirmation: String?
  @State private var artwork: ArtworkReview?
  @StateObject private var boardOpening = EpisodeOpening()
  let item: DeskItem
  let connectionView: () -> AnyView
  private struct Playback: Identifiable {
    let offer: AudioDeskOffer
    var id: String { offer.token }
  }
  @State private var audioRoom: Playback?
  @State private var confirmCopy = false
  @State private var mark: PerformanceMark?
  @State private var change: PerformanceAction?
  @State private var marking = false
  @State private var confirmListener: AudioDeskOffer?
  @State private var activityTime = Date()
  private var castingLinks: [DeskItem] {
    guard item.kind == "casting", let doc = desk.doc else { return [] }
    return doc.items.filter {
      $0.refs.contains(item.id) && $0.show == item.show && $0.season == item.season &&
        ($0.episode != item.episode || $0.revision == item.revision) && DeskCheckpoint($0)?.kind == .cast
    }
  }
  private var castingBallot: DeskItem? {
    let active = castingLinks.filter { desk.doc?.requests[$0.id]?.state == .action }
    if !active.isEmpty { return active.count == 1 ? active.first : nil }
    return castingLinks.last { desk.checkpointEvent($0) != nil }
  }
  private var castingRole: String? {
    guard let ballot = castingBallot, let form = DeskCheckpoint(ballot),
      let i = ballot.refs.firstIndex(of: item.id), form.prompts.count == ballot.refs.count else { return nil }
    return form.prompts[i].text
  }
  private var activity: DeskActivity? { desk.doc?.activity?[item.id] }
  private var productionPhase: DeskActivity.Display { desk.productionPhase(item, at: activityTime) }
  @State private var block = ""
  @State private var jump = 0
  @State private var comment = ""
  @State private var suggestion = ""
  @State private var stageAssignment: [String]?
  @State private var action = "note"
  @State private var decision = ""
  @State private var reviewed = false
  private var scoped: Bool { action == "decision" && item.decisionMode != nil }
  @State private var decisionSaved = false
  private var trimmed: String { comment.trimmingCharacters(in: .whitespacesAndNewlines) }
  private func decisionTitle(_ choice: String) -> String {
    if item.isEvidence {
      if choice == "pass" { return "Sources support the claim" }
      if choice == "rework" { return "Request a correction" }
      if choice == "uncertain" { return "Hold for more evidence" }
    }
    return switch choice {
    case "pass": item.decisionMode?.approval ?? "Pass"
    case "notes": item.decisionMode == .stage ? "Add notes and hold" : "Approve with notes"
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
    if voice != nil || askingMic || stopping { return false }
    if mark != nil { return change != nil && (change == .keep || clip != nil || !trimmed.isEmpty) }
    if scoped {
      if item.isEvidence && decision == "pass" && !trimmed.isEmpty { return false }
      return item.decisionMode?.choice(decision, reviewed: reviewed, note: trimmed) != nil
    }
    return clip != nil || !trimmed.isEmpty
  }
  @State private var answers = [String: String]()
  @State private var setup = ""
  @State private var parent: String?
  @State private var compose = false
  @State private var hidden = false
  @State private var feedbackOpen = false
  @State private var listening: ScriptRead?
  @State private var listeningLine: String?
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
  @State private var projectLibrary: String?
  @State private var queueError: String?
  @State private var opening = false
  @State private var draftAnchor: [String: String] = [:]
  @State private var error: String?
  @State private var inspecting: URL?
  @State private var askingMic = false
  @State private var micRequest = UUID()
  @State private var voice: AVAudioRecorder?
  @State private var completion: VoiceCompletion?
  @State private var stopping = false
  @State private var clip: URL?
  @StateObject private var playback = RecordingPlayback()
  @StateObject private var stage = DeskStage()
  @StateObject private var model = DeskModel()
  @Environment(\.scenePhase) private var phase

  private var previous: DeskItem? { desk.doc?.previous(item) }
  private var entries: [DeskEvent] {
    let ids = Set(desk.doc?.items.filter { $0.subject == item.subject }.map(\.id) ?? [])
    return desk.notes.filter { ids.contains($0.item) }
  }
  private var mediaMarkers: [Double] {
    // Match the visible layer used when creating the time anchor.
    let file = stage.anchor["file"] ?? media?.file
    return entries.compactMap { event in
      guard event.item == item.id, event.revision == item.revision,
        let file, event.anchor["file"] == file,
        !stage.paired || event.anchor["layer"] == String(stage.mode),
        let raw = event.anchor["seconds"],
        let seconds = Double(raw), seconds.isFinite, seconds >= 0 else { return nil }
      return seconds
    }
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

  private var pairingHelp: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(desk.paired ? "Ask the owner to check this episode’s role in Users & Permissions." : desk.deviceDisabled ? "The owner disabled this device. Ask the owner to restore access."
        : desk.autoLink == nil
        ? "Ask production for this device’s feedback file, then pair it."
        : "Production must confirm this device first.")
      NavigationLink("Open connection and pairing") { connectionView() }
        .buttonStyle(.borderedProminent)
      Text("No access? Ask the operator to check your assignment.").font(.footnote)
    }
  }

  @ViewBuilder private func assignmentControls(_ job: DeskAssignment, listen: Bool) -> some View {
    if !listen && job.mobile == nil {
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
    if let offer = job.mobile {
      if let outcome = offer.outcome {
        if outcome == "blocked" { Text("Production must check this return. Don’t resubmit.") }
        else if offer.listen && outcome == "held" {
          if let status = desk.listenStatus(item, offer: offer) {
            Label("Listener confirmation · " + status, systemImage: "clock")
          } else if desk.paired {
            Text("The answers arrived without a listener ID. Only the original independent listener can confirm them on the device they used.")
            if desk.audioEvent(item, token: offer.token) != nil {
              Button("Original listener · Confirm answers") { confirmListener = offer }.buttonStyle(.borderedProminent)
            }
            if !desk.restricted(item, "audio") {
              Button("Listen", systemImage: "headphones") { audioRoom = Playback(offer: offer) }
                .buttonStyle(.borderedProminent)
            }
          } else { pairingHelp }
        } else { Text("Processed by production.") }
      } else if let status = desk.audioStatus(item, token: offer.token) {
        Label(status, systemImage: "clock")
        if desk.indexOnly && desk.autoLink == nil {
          NavigationLink("Set up Auto-Send") { connectionView() }
        } else if let issue = desk.sendIssue ?? desk.indexIssue {
          Text(issue).font(.footnote).foregroundStyle(.orange)
        }
      } else if desk.paired {
        if desk.scriptHeld(item) {
          Label(job.scriptHold == true ? "Production paused new recording orders for this revision." :
            "Script change saved. Sync to confirm the production hold.", systemImage: "pause.circle")
        } else if let plan = job.generation, !desk.restricted(item, "generation") {
          GenerationPanel(desk: desk, item: item, plan: plan, audio: offer)
        }
        if !desk.restricted(item, "audio") && (!offer.required.isEmpty || job.generation == nil) {
          Button(offer.listen ? "Listen" : offer.required.isEmpty ? "Request readings" : desk.takesReady(item) ? "Review saved choices" : "Review takes",
               systemImage: offer.listen ? "headphones" : "waveform") { audioRoom = Playback(offer: offer) }
            .buttonStyle(.borderedProminent)
        }
      } else { pairingHelp }
    } else {
      remoteControls(job, listen: listen)
      DisclosureGroup("Mac options") {
        localControls(job, listen: listen)
      }.font(.subheadline)
    }
  }

  @ViewBuilder private func remoteControls(_ job: DeskAssignment, listen: Bool) -> some View {
    if job.remoteRequested == true {
      if let key = job.deliveryKey, desk.mayDeliver(item) {
        if let event = desk.deliveryEvent(item, key: key) {
          Label("Private copy approval · " + desk.transferStatus(event), systemImage: "clock")
        } else {
          Text("The first listen is ready for your permission.")
          Button("Approve private copy", systemImage: "lock") { confirmCopy = true }
            .buttonStyle(.borderedProminent)
            .confirmationDialog("Send this mix to the private review library?", isPresented: $confirmCopy,
                                titleVisibility: .visible) {
              Button("Approve this mix") {
                do { try desk.approveListeningCopy(item, key: key) }
                catch { self.error = error.localizedDescription }
              }
              Button("Cancel", role: .cancel) {}
            } message: {
              Text("\(item.title) · R\(item.revision). Everyone with access to this private library can hear this copy. This grants no public release or production approval.")
            }
        }
      } else {
        if job.deliveryKey != nil {
          Text("A production owner must approve this private copy. Your request was received.")
          pairingHelp
        } else {
          Text(job.remoteHint ?? "Production received your request.")
        }
      }
    } else if let event = desk.remoteRequest(item, job) {
      Label("Remote review · " + desk.transferStatus(event), systemImage: "clock")
      Text("If the request stays here after delivery, ask production to check remote review support and access.")
        .font(.caption).foregroundStyle(.secondary)
      if !desk.paired { pairingHelp }
    } else if desk.paired && !desk.restricted(item, "audio") {
      Button("Request remote review", systemImage: "paperplane") {
        do { try desk.requestRemoteReview(item, token: job.token) }
        catch { self.error = error.localizedDescription }
      }.buttonStyle(.borderedProminent)
      Text(listen
        ? "Ask production for a private player here. Choose an independent listener who hasn’t heard this mix."
        : "Ask production for a private copy here. This won’t select takes or spend credits.")
        .font(.subheadline)
    } else { pairingHelp }
    if job.remoteRequested == true || desk.remoteRequest(item, job) != nil,
       let issue = desk.sendIssue ?? desk.indexIssue {
      Text(issue).font(.footnote).foregroundStyle(.orange)
    }
  }

  @ViewBuilder private func localControls(_ job: DeskAssignment, listen: Bool) -> some View {
    if let code = job.code {
      let path = "~/Library/Application Support/fesReview/Assignments/\(code)/index.html"
      Text("On the production Mac, use Finder → Go → Go to Folder. Open this file.")
      Text(path).font(.footnote.monospaced()).textSelection(.enabled)
      Button("Copy Mac path", systemImage: "doc.on.doc") {
        UIPasteboard.general.setItems([["public.utf8-plain-text": path]],
          options: [.expirationDate: Date().addingTimeInterval(600)])
      }.buttonStyle(.bordered)
      Text(listen
        ? "Give the player to an independent listener who hasn’t heard this mix. After playback they complete the form and download their review."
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
      pairingHelp
    }
  }

  @ViewBuilder private func nextStep(_ step: DeskStep) -> some View {
    if productionPhase == .access, step.assignment?.deliveryKey != nil, !desk.mayDeliver(item) {
      Text("The owner needs to approve the private listening copy. You don’t need to request it again.")
    } else if productionPhase == .access {
      pairingHelp
      if !desk.paired, !desk.deviceDisabled, !desk.restricted(item, "audio"),
        let job = step.assignment, job.mobile == nil, job.code != nil {
        DisclosureGroup("Mac options") { localControls(job, listen: step.kind == .listen) }
      }
    } else if let job = step.assignment {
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
        Button(step.ok == false ? "Retry Mac check" : step.ok == true ? "Check again" : step.kind.title, systemImage: "desktopcomputer") {
          do { try desk.recheck(item, key: key) } catch { self.error = error.localizedDescription }
        }.buttonStyle(.bordered)
        Text("Checks status only. It can’t approve this step.").font(.caption).foregroundStyle(.secondary)
      }
    } else if step.canRequestCheck {
      pairingHelp
    } else if step.key == nil && step.ok != true {
      Text("Waiting for production to resume processing.").font(.caption)
    }
  }

  @ViewBuilder private func productionTools(_ step: DeskStep?) -> some View {
    if let checked = step?.checked ?? activity?.checked {
      let when = Date(timeIntervalSince1970: Double(checked))
      Text("Last check · \(when.formatted(date: .abbreviated, time: .shortened))")
        .font(.caption).foregroundStyle(.secondary)
    }
    if let step, step.ok != false { checkControl(step) }
    handoff
  }

  private func openBoard(_ cut: DeskItem) {
    let dir = desk.root, library = dir.lastPathComponent, drive = desk.usesDrive
    let active: @MainActor @Sendable () throws -> Void = { [weak desk, item] in
      guard let desk, desk.doc?.id == library, desk.doc?.preview(for: item) == cut,
            !desk.restricted(item, "audio") else { throw ReviewError("Sync to check the current storyboard.") }
    }
    boardOpening.start { report in
      let file = cut.media[0].file
      try await active()
      if try await DeskStore.cachedBoard(file, in: dir, validate: active) { try await active(); return }
      if drive {
        await report(.finding)
        try await DriveLibrary.load(library).media(cut, root: dir, episode: EpisodeDownload(report: report, validate: active))
      } else if let grant = ReviewLibraryFolder.saved(library) {
        await report(.files)
        let (folder, _) = try ReviewLibraryFolder.resolve(grant)
        try VideoFolder.scoped(folder) {
          let files = try ReviewLibraryFolder.children(folder)
          let source = try ReviewLibraryFolder.child(file, in: files)
          try DeskStore.copy(file, from: folder, to: dir, resolved: source)
        }
      } else {
        throw ReviewError("Connect Google Drive or the review folder, then retry.")
      }
      try await active()
    } ready: {
      do {
        try active()
        guard desk.available(cut) else { throw ReviewError("Sync and try again.") }
        desk.path.append(cut.id)
      } catch { self.error = error.localizedDescription }
    }
  }

  private func reviewResult(_ result: StoryboardReview) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Label(result.title, systemImage: result.icon).font(.headline)
        .foregroundStyle(result.choice == .pass ? Color.accent : Color.orange)
      Text(result.detail).font(.footnote).foregroundStyle(.secondary)
    }.accessibilityElement(children: .combine)
  }

  @ViewBuilder private func storyboard(_ cut: DeskItem) -> some View {
    if desk.restricted(item, "audio") {
      pairingHelp
    } else if boardOpening.loading {
      if boardOpening.total > 0 {
        ProgressView(value: Double(boardOpening.received), total: Double(boardOpening.total))
        Text("Downloading storyboard · \(100 * boardOpening.received / boardOpening.total)%").font(.caption)
      } else {
        ProgressView("Opening storyboard…")
      }
      Button("Cancel") { boardOpening.cancel() }
    } else {
      if boardOpening.problem != nil {
        Text("Couldn’t open this storyboard. Check your review connection and retry.").font(.footnote)
      }
      Button(boardOpening.problem != nil ? "Retry storyboard" : desk.storyboardReview(cut) == nil ? "Open storyboard" : "Reopen storyboard", systemImage: "play.fill") {
        openBoard(cut)
      }.buttonStyle(.borderedProminent)
    }
  }

  @ViewBuilder private func workControls(_ work: ProductionWork) -> some View {
    if let step = desk.boardHandoff(item) {
      DeskStepLabel(lane: step.display(at: activityTime), status: step.productionReport)
      Text("Since " + Date(timeIntervalSince1970: Double(step.since)).formatted()).font(.footnote)
      if let event = desk.boardFollowUp(item) {
        Text("Follow-up · " + desk.transferStatus(event)).font(.footnote)
      } else if let key = work.key, step.phase == .operatorWork, !step.needsRepair, desk.mayDeliver(item) {
        Button("Follow up with production", systemImage: "flag") {
          do { try desk.requestWork(item, key: key) } catch { self.error = error.localizedDescription }
        }.buttonStyle(.bordered).disabled(desk.busy)
        Text("Optional. Flags the delay without changing your review or spending credits.").font(.caption)
      }
      if !step.needsRepair { addProductionDetails }
      handoff
    } else if let art = desk.doc?.artworkReviews?[item.id] {
      if art.conflicted {
        Text(art.title).bold()
        Text("Two devices disagree. Production must check the signed choices before using this artwork.")
        addProductionDetails
      } else if let event = desk.artworkEvent(item, art) {
        Text(event.text).bold()
        Text(desk.transferStatus(event))
      } else if art.remaining == 0 {
        Text("Artwork choices received").bold()
        Text(art.title)
      } else if desk.artworkAccess(item, art) {
        Button(art.title, systemImage: "photo.on.rectangle") { artwork = art }.buttonStyle(.borderedProminent)
        Text("Compare each image with the shot direction. Choose individually or use scene suggestions.")
          .font(.footnote)
      } else { Text("A paired producer with artwork access needs to review these panels.") }
    } else { standardWorkControls(work) }
  }

  @ViewBuilder private func standardWorkControls(_ work: ProductionWork) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      if let id = work.reviewCard, let card = desk.doc?.items.first(where: { $0.id == id }) {
        Text(work.dispatchStage == .references ? "Shot instructions passed · Reference plan ready" :
             work.dispatchStage == .editorial ? "Script checks need an edit" : "Shot instructions ready").font(.headline)
        if let status = desk.decisionStatus(card) {
          Text(status)
        } else if desk.decisionRestricted(card) {
          Text("An authorized producer on a paired device needs to review this plan.")
        } else {
          Button(work.productionTask) { Task { await desk.open(card) } }.buttonStyle(.borderedProminent)
        }
      } else if let step = desk.inspectionStep(item) {
        DeskStepLabel(lane: step.display(at: activityTime), status: step.productionReport)
      } else if work.isArchive {
        Text(work.archiveDetail)
      } else {
        Text(work.kind == .inspect && work.dispatchStage == nil ? "Next for production" : work.productionTask)
        if work.kind == .inspect, work.dispatchStage == nil, let reason = desk.doc?.requests[item.id]?.label {
          Text(reason)
        }
      }
      if let count = work.sceneCount {
        Text("Scene plan ready · \(count) scenes").font(.subheadline.bold())
      }
      if let motion = work.motion, let count = work.sceneCount {
        Text("\(motion.clips) of \(motion.shots) animation clips selected")
        DisclosureGroup("Shot readiness") {
          Text("Scene briefs · \(motion.briefs) of \(count)")
          Text("Approved references · \(motion.references) of \(motion.shots)")
          Text("Animation prompts · \(motion.prompts) of \(motion.shots)")
        }
      }
      if let cue = work.overrunCue {
        Text("Dialogue runs past its slot at \(cue).")
        if let count = work.affectedLines { Text("Lines needing timing changes · \(count)") }
        switch work.timingCheck {
        case .picture: Text("Timing plan ready. Production needs to check the affected shot boundaries.")
        case .dialogue: Text("The recording overlaps another line or the end. Production needs to review the edit.")
        case .verify: Text("Timing plan ready for production to verify before rebuilding.")
        case .inspect, nil: Text("Production needs to check the recording and timing before rebuilding.")
        }
      }
      if work.dispatchCard != nil {
        Text("This decision covers private planning only. No production edits, artwork approval or spending.").font(.footnote)
      } else if work.dispatchStage == .access {
        Text("An owner must enable a paired producer in Users & Permissions, then sync.").font(.footnote)
      } else if work.dispatchStage == .verify {
        Text("The production lead must check the original files and signed return before work continues.").font(.footnote)
      } else if work.dispatchStage != nil {
        Text("The editor has the private work packet. No repeat submission is needed.").font(.footnote)
      } else if work.shotStage == .review {
        Text("Reference preparation follows a confirmed pass.").font(.footnote)
      } else if work.raised != nil || (work.isArchive && work.requestedAt != nil && work.acceptedAt == nil) {
        Text("Request received. No operator has accepted it yet.")
        Text("No further submission is needed.").font(.caption)
      } else if work.isArchive {
        if work.state == .claimed || work.acceptedAt != nil { Text("A production operator has accepted this task.") }
      } else if work.state == .queued {
        Text("Request accepted. The Mac is preparing the result.")
      } else if work.state == .failed {
        Text("Preparation stopped. Production must check the last attempt before retrying.")
      } else if work.state == .claimed || work.acceptedAt != nil {
        Text("A production operator has accepted this task.")
      } else if work.shotStage != nil {
        Text("With production. No further submission is needed.")
      } else if work.kind == .scenes {
        if let result = desk.storyboardReview(item), result.choice != .pass {
          Text("Production needs to review the storyboard feedback.")
        } else if let motion = work.motion, let count = work.sceneCount {
          if motion.briefs < count { Text("Production needs to complete the scene briefs.") }
          else if motion.references < motion.shots || motion.prompts < motion.shots {
            Text("Production needs to check references and prepare shot instructions.")
          } else if motion.clips == motion.shots { Text("Production needs to check the scenes in motion.") }
          else { Text("Production needs to price the remaining animation.") }
        } else { Text("Animation and in-motion review are still due.") }
      } else if work.state == .prepared {
        Text("Preparation finished. Production must verify the result.")
      } else {
        if !work.reviewerAction && desk.inspectionStep(item) == nil { Text("Waiting for a production operator to accept this task.") }
      }
      if let opened = work.openedAt, work.reviewCard == nil {
        DisclosureGroup("Production history") {
          Text("Task opened · " + Date(timeIntervalSince1970: Double(opened)).formatted(date: .abbreviated, time: .shortened))
          if let raised = work.requestedAt ?? work.raised {
            Text("Request received · " + Date(timeIntervalSince1970: Double(raised)).formatted(date: .abbreviated, time: .shortened))
          }
          if let raised = work.raised, let first = work.requestedAt, raised > first {
            Text("Follow-up received · " + Date(timeIntervalSince1970: Double(raised)).formatted(date: .abbreviated, time: .shortened))
          }
          if let accepted = work.acceptedAt {
            Text("Operator accepted · " + Date(timeIntervalSince1970: Double(accepted)).formatted(date: .abbreviated, time: .shortened))
          }
        }.font(.subheadline)
      }
      if let step = desk.inspectionStep(item) {
        Text("Since " + Date(timeIntervalSince1970: Double(step.since)).formatted()).font(.footnote)
      }
      if let key = work.key, productionPhase != .repair, !(work.kind == .scenes && work.state == .open), !(work.isArchive && work.requestedAt != nil) {
        if let event = desk.workEvent(item, key: key) {
          Text(desk.transferStatus(event)).font(.footnote)
        } else if desk.mayDeliver(item) {
          if work.kind == .preview && work.state == .open {
            Button(work.button, systemImage: "lock") { previewConfirmation = key }
              .buttonStyle(.bordered).disabled(desk.busy)
              .confirmationDialog("Copy this storyboard and sound to the private review library?",
                isPresented: Binding(get: { previewConfirmation != nil }, set: { if !$0 { previewConfirmation = nil } }),
                presenting: previewConfirmation) { token in
                  Button("Approve this copy") {
                    do { try desk.requestWork(item, key: token, approvingCopy: true) } catch { self.error = error.localizedDescription }
                  }
                  Button("Cancel", role: .cancel) {}
                } message: { _ in
                  Text("Everyone with access to this library can watch this revision. No public release or spending.")
                }
          } else if work.isArchive || work.motion != nil {
            Button(work.button, systemImage: "paperplane") {
              do { try desk.requestWork(item, key: key) } catch { self.error = error.localizedDescription }
            }.buttonStyle(.borderedProminent).disabled(desk.busy)
            Text("No credits spent. Orders and approvals are separate.").font(.caption)
          } else {
            Button(work.button, systemImage: "paperplane") {
              do { try desk.requestWork(item, key: key) } catch { self.error = error.localizedDescription }
            }.buttonStyle(.bordered).disabled(desk.busy)
            Text("Private work only. No spending or approval.").font(.caption)
          }
        } else { pairingHelp }
      }
    }
  }

  @ViewBuilder private func pictureControls(_ job: PictureDispatch) -> some View {
    let event = desk.pictureEvent(item, key: job.key)
    let result = desk.storyboardReview(item)
    if let result {
      reviewResult(result)
    } else {
      Label(job.actionable && event != nil ? "Dispatch saved" : job.heading, systemImage: "film")
        .font(.headline)
    }
    if job.actionable, let event {
      Text(desk.transferStatus(event))
      Text("Sync for the Mac’s response.").font(.footnote)
    } else if job.actionable {
      if desk.scriptHeld(item) {
        Text("Script change pending. Sync to check the hold.")
      } else if !desk.paired {
        pairingHelp
      } else if !desk.mayDeliver(item) {
        Text("Ask the owner to dispatch from a paired device with production and audio access.")
      } else {
        if job.state == .failed { Text("Ask production to check the source files, then retry.") }
        Text("The Mac will combine \(job.shots) storyboard shots with reviewed audio and prepare a shot list.")
        Button(job.state == .failed ? "Retry dispatch" : "Dispatch", systemImage: "paperplane.fill") {
          do { try desk.dispatchPicture(item, key: job.key) }
          catch { self.error = error.localizedDescription }
        }.buttonStyle(.borderedProminent).disabled(desk.busy)
        Text("Private preparation only. No paid animation, sharing or approval.").font(.footnote)
      }
    } else if job.state == .complete {
      if let cut = desk.doc?.preview(for: item) {
        if desk.boardHandoff(item) != nil {
          DisclosureGroup("Review submitted storyboard") { storyboard(cut) }
        } else { storyboard(cut) }
        if result == nil { Text("Check the storyboard timing and sound.").font(.footnote) }
        Divider()
      } else {
        Text("Production needs to clear a private copy for this device.")
      }
    } else {
      Text("The Mac accepted the job. Sync for the result.")
    }
    if let work = desk.doc?.productionWork?[item.id] {
      workControls(work)
    } else {
      addProductionDetails
    }
    if let issue = desk.sendIssue ?? desk.indexIssue { Text(issue).font(.footnote).foregroundStyle(.orange) }
  }

  @ViewBuilder private var productionHelp: some View {
    if let key = desk.doc?.followUps?[item.id] {
      if let event = desk.productionRequest(item, key: key) {
        Label("Help requested · " + desk.transferStatus(event), systemImage: "clock")
          .font(.footnote)
        addProductionDetails
      } else if desk.paired {
        Button(productionPhase == .queued ? "Move up queue" : "Request production help", systemImage: "flag") {
          do { try desk.prioritize(item, key: key) }
          catch { self.error = error.localizedDescription }
        }.buttonStyle(.bordered)
        Text("Flags this step for production. It won’t approve work or spend credits.")
          .font(.caption).foregroundStyle(.secondary)
      } else {
        Text("Pair Auto-Send to request priority.").font(.caption)
        addProductionDetails
      }
    } else {
      addProductionDetails
    }
  }

  private var addProductionDetails: some View {
    Button("Send details to production", systemImage: "square.and.pencil") {
      let step = desk.doc?.steps?[item.id]
      let request = step?.assignment?.remoteRequested == true
        ? "Please check what is missing for private playback of this episode."
        : "Please check this episode and tell me what is needed next."
      start("note", request)
    }.buttonStyle(.bordered)
  }

  private var handoff: some View {
    Button("Copy handoff for operator", systemImage: "doc.on.doc") {
      let route = desk.nextStep(for: item, at: activityTime)?.detail ??
        (desk.boardHandoff(item) ?? desk.inspectionStep(item))?.next ?? (desk.doc?.steps?[item.id]?.kind == .inspect ? desk.doc?.requests[item.id]?.label ?? DeskStep.Kind.inspect.handoff :
        desk.doc?.steps?[item.id]?.kind.handoff ?? "Inspect the assignment, returns and production diagnostics.")
      UIPasteboard.general.setItems([["public.utf8-plain-text":
        "\(item.path) · R\(item.revision) · \(route)"]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
      copiedHandoff = true
    }.font(.subheadline).accessibilityHint("Copy an episode reference and next step on this device")
    .alert("Handoff copied", isPresented: $copiedHandoff) {
      Button("OK", role: .cancel) {}
    } message: { Text("Paste the reference into your production session. Nothing was sent automatically.") }
  }

  @ViewBuilder private func productionDetails(_ step: DeskStep?) -> some View {
    if desk.currentWork(item) != nil {
      DisclosureGroup("Production details") { productionTools(step) }
    } else if productionPhase == .stale {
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
  }

  private var episodeChecks: [DeskItem] {
    guard !item.episode.isEmpty, item.kind == "direction", item.decisionMode == nil,
          let doc = desk.doc, doc.requests[item.id]?.state != .history else { return [] }
    let requests = doc.requests
    return doc.items.filter { row in
      row.decisionMode == .stage && row.show == item.show && row.season == item.season &&
        row.episode == item.episode && row.revision == item.revision &&
        requests[row.id]?.state == .action && desk.decisionStatus(row) == nil
    }.sorted { $0.title < $1.title }
  }
  private func stepPanel(_ next: DeskNextStep) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      DeskStepLabel(lane: next.lane, status: next.status, detail: next.detail)
      if next.lane == .access {
        pairingHelp
      } else if let target = next.target, target.id != item.id {
        Button(next.button) { Task { await desk.open(target) } }
          .buttonStyle(.borderedProminent).disabled(desk.busy)
      } else if next.lane == .stalled, let work = desk.currentWork(item),
        let key = work.key, desk.mayDeliver(item), work.raised == nil, !work.isArchive, !desk.scriptHeld(item),
        desk.doc?.reviewTarget(item) == nil {
        if let event = desk.workEvent(item, key: key) {
          Text(desk.transferStatus(event))
        } else {
          Button("Flag for production", systemImage: "flag") {
            do { try desk.requestWork(item, key: key) } catch { self.error = error.localizedDescription }
          }.buttonStyle(.borderedProminent).disabled(desk.busy)
          Text("Asks production to investigate. No approval or spending.").font(.caption)
        }
      } else if next.lane == .stalled {
        productionHelp
      }
      if let work = desk.currentWork(item) {
        DisclosureGroup("Production details") {
          if work.isArchive, next.target?.id == item.id,
             desk.doc?.productionStep(item)?.reportsWorker != true { Text(work.archiveDetail) }
          if let opened = work.openedAt { Text("Opened · " + Date(timeIntervalSince1970: Double(opened)).formatted()) }
          if let requested = work.requestedAt ?? work.raised { Text("Requested · " + Date(timeIntervalSince1970: Double(requested)).formatted()) }
          if let accepted = work.acceptedAt { Text("Accepted · " + Date(timeIntervalSince1970: Double(accepted)).formatted()) }
          if next.lane != .repair, let step = desk.doc?.steps?[item.id], step.ok == false && step.assignment == nil { checkControl(step) }
          handoff
        }.font(.subheadline)
      }
    }.padding().frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.panel, in: RoundedRectangle(cornerRadius:12))
  }

  @ViewBuilder private var productionStatus: some View {
    if let next = desk.nextStep(for: item, at: activityTime) {
      stepPanel(next)
    } else {
      standardProductionStatus
    }
  }

  @ViewBuilder private var standardProductionStatus: some View {
    if item.kind == "cut", let result = desk.storyboardReview(item) { reviewResult(result) }
    let checks = episodeChecks
    if let first = checks.first {
      VStack(alignment: .leading, spacing: 10) {
        Text(checks.count == 1 ? "One check needs your decision" : "\(checks.count) checks need your decision").font(.headline)
        if let result = desk.storyboardReview(item), let cut = desk.doc?.preview(for: item) {
          reviewResult(result)
          storyboard(cut)
        }
        Text(first.title).font(.subheadline.bold())
        Text("Review the scope and evidence before deciding. If you can’t verify a check, choose hold or request changes.")
        Button("Open next check") { Task { await desk.open(first) } }.buttonStyle(.borderedProminent)
        DisclosureGroup("All outstanding checks") {
          ForEach(checks) { row in
            Button(row.title) { Task { await desk.open(row) } }.padding(.vertical,6)
          }
        }
      }.padding().background(Color.panel, in: RoundedRectangle(cornerRadius:12))
    }
    if let form = desk.doc?.soundReview(for: item) {
      VStack(alignment: .leading, spacing: 10) {
        Label("First listen complete", systemImage: "checkmark.circle").font(.headline)
        if let saved = desk.soundEvent(form) {
          Text(desk.transferStatus(saved))
        } else if !desk.canReviewSound(form) {
          pairingHelp
        } else {
          Text("Review the short clips and choose which sounds to keep or change.")
          Button("Review sound notes", systemImage: "waveform") {
            Task { await desk.open(form) }
          }.buttonStyle(.borderedProminent).disabled(desk.busy)
          if desk.busy { ProgressView("Loading…") }
        }
        DisclosureGroup("Production details") { productionTools(desk.doc?.steps?[item.id]) }
      }.padding().frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
    } else if let job = desk.doc?.pictureDispatch?[item.id], checks.isEmpty {
      VStack(alignment: .leading, spacing: 10) { pictureControls(job) }
        .frame(maxWidth: .infinity, alignment: .leading).padding()
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
    } else if let request = desk.doc?.requests[item.id], request.state == .waiting && checks.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        let step = desk.doc?.steps?[item.id]
        let prepared = !desk.restricted(item, "audio") && desk.takesReady(item)
        let work = desk.currentWork(item)
        let archive = work?.isArchive == true
        let lane = productionPhase
        let hasReport = desk.inspectionStep(item) != nil || desk.boardHandoff(item) != nil
        if !hasReport {
          let status = lane == .access || lane == .stale ? "" : lane == .sent ? "Saved · Sync for status" :
            archive ? (work?.archiveTitle ?? "Recordings") : prepared && lane == .review ? "Ready to submit" : step?.heading ?? ""
          DeskStepLabel(lane: lane, status: status)
        }
        if !hasReport && !archive && work?.kind != .inspect && lane != .stale && lane != .sent && lane != .access && step?.assignment?.generation?.rights?.state != "blocked"
             && step?.assignment?.mobile?.outcome != "held" && step?.assignment?.remoteHint == nil {
          Text(prepared && lane == .review ? TakeDraft.nextStep : request.label).font(.body)
        }
        if let step, !archive {
          nextStep(step)
          if step.ok == false && step.assignment == nil { checkControl(step) }
        }
        if let work {
          workControls(work)
          if archive, let job = step?.assignment, job.remoteRequested != true, !desk.mayDeliver(item),
             desk.paired, !desk.restricted(item, "audio"), desk.remoteRequest(item, job) == nil {
            remoteControls(job, listen: false)
          }
        } else if step?.assignment?.mobile != nil && step?.assignment?.mobile?.outcome == nil &&
          step?.assignment?.generation?.state != "held" && productionPhase != .access {
          DisclosureGroup("Need help?") { productionHelp }
        } else {
          productionHelp
        }
        productionDetails(step)
      }.frame(maxWidth: .infinity, alignment: .leading).padding().background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
    } else if let request = desk.doc?.requests[item.id], request.state == .action,
      desk.decisionStatus(item) != nil {
      Text(desk.decisionRestricted(item) ? "Access needed · Ask the owner to check your role." :
        (desk.decisionStatus(item) ?? "Sync to check the decision.")).font(.caption)
      handoff
    }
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
          productionStatus.onDisappear { boardOpening.cancel() }
          if desk.decisionStatus(item) == nil, let mode = item.decisionMode {
            Text(item.isEvidence
              ? "Compare the claim with original sources. Choose Decide to record a finding or request evidence."
              : mode == .draft
                ? "Is this ready for a draft? Read the script and direction, then choose Decide. Approval covers this draft only."
                : "Choose Decide after review. Notes leave the decision open.")
              .font(.subheadline)
          }
          if item.isEvidence { evidence }
          if item.kind != "story" {
            if activity != nil || item.isEvidence || item.decisionMode != nil {
              DisclosureGroup("AI data access") { accessPanel }.font(.subheadline)
            } else { accessPanel }
          }
          if let title = desk.auditions.current[item.id] {
            Label(title, systemImage: "waveform").font(.headline).foregroundStyle(Color.accent)
          } else if desk.auditions.earlier.contains(item.id) {
            Label("Earlier audition · For reference only", systemImage: "clock.arrow.circlepath").font(.headline)
          } else if !item.isEvidence && !item.details.isEmpty { Text(item.details).foregroundStyle(.secondary) }
          if !item.isEvidence && !item.blocks.isEmpty { script }
          if let media {
            if ["zip", "fesrev"].contains(ext) {
              if item.kind == "casting" {
                if desk.auditions.earlier.contains(item.id) {
                  Button("Listen to earlier audition", systemImage: item.icon) { openProject(media) }
                  Text("Use the current round in My Work to choose voices.").font(.subheadline)
                } else if let ballot = castingBallot {
                  Button(desk.checkpointEvent(ballot) == nil ? "Open audition round" : "View submitted choices",
                         systemImage: "checkmark.circle") { Task { await desk.open(ballot) } }
                    .buttonStyle(.borderedProminent).foregroundStyle(Color.ink).disabled(desk.busy)
                  Text((castingRole.map { $0 + " is part of this episode ballot. " } ?? "") +
                    "Select a voice or recast each role. Confirm once for the round.")
                    .font(.subheadline)
                } else {
                  Button("Open casting comparison", systemImage: item.icon) { openProject(media) }
                    .buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
                  Text(castingLinks.isEmpty
                    ? "Choose Select next to a candidate, then Queue saved ballot and notes. Back sends nothing. No booking is made."
                    : "No single current ballot is available. Sync to check for a new ballot. The comparison sends feedback only.")
                    .font(.subheadline)
                }
              } else {
                Button("Open " + item.kind.capitalized, systemImage: item.icon) { openProject(media) }
                  .buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
                Text("Save your changes, then tap Queue to return feedback. Back sends nothing.")
                  .font(.footnote).foregroundStyle(.secondary)
              }
            } else if isModel {
              DeskModelView(model: model, url: desk.file(media.file))
            } else if motion {
              DeskStageView(stage: stage, item: item, files: item.media.map { desk.file($0.file) }, markers: mediaMarkers)
              if item.kind == "scene" || item.kind == "cut" {
                Button("Frame review and comparison", systemImage: "film") { openProject(media) }
              }
            } else {
              gallery
            }
          }
          if !hidden {
            if item.kind == "story" {
              DisclosureGroup("References and feedback · Open after retelling", isExpanded: $feedbackOpen) {
                relationships
                ForEach(entries) { e in entry(e) }
              }.onChange(of: feedbackOpen) { _, expanded in
                if !expanded { playback.stop() }
              }
            } else {
              if !item.isEvidence { relationships }
              Divider()
              Text("Feedback · \(entries.count)").font(.headline)
              ForEach(entries) { e in entry(e) }
            }
          }
        }.padding().frame(maxWidth: 900).frame(maxWidth: .infinity)
      }.onChange(of: jump) { _, _ in
        withAnimation { proxy.scrollTo(block.isEmpty ? "desk-top" : block, anchor: .top) }
      }
    }.background(Color.ink)
      .navigationTitle(item.kind == "story" ? "Spoken story" : item.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { DeskSyncToolbar(desk: desk) }
      .safeAreaInset(edge: .bottom) {
        HStack {
          Button(motion ? "Mark time" : activity == nil ? "Note" : "Add note", systemImage: "square.and.pencil") { start() }
          Spacer()
          if photo != nil || isModel || (motion && item.kind != "audio") {
            Button(motion ? "Mark frame" : "Mark up", systemImage: "pencil.tip.crop.circle") { capture() }
            Spacer()
          }
          if desk.decisionStatus(item) == nil && entries.contains(where: { $0.author == ProductionDesk.author &&
              $0.item == item.id && $0.revision == item.revision && desk.rejectedDecision($0) }) {
            Text("Rejected · Decide again").font(.caption)
          }
          if let status = desk.decisionStatus(item) {
            if activity == nil {
              Text(status).font(.caption.bold()).foregroundStyle(.secondary)
            }
          } else if item.kind == "casting" && item.decisionMode == nil {
            if desk.auditions.earlier.contains(item.id) {
              Text("Earlier audition").font(.caption)
            } else if let ballot = castingBallot {
              Button(desk.checkpointEvent(ballot) == nil ? "Choose voices" : "View choices") {
                Task { await desk.open(ballot) }
              }.disabled(desk.busy)
            } else if let media {
              Button("Compare") { openProject(media) }
            }
          } else if item.kind != "classification" {
            Menu {
              if let mode = item.decisionMode {
                Button(decisionTitle("pass")) { start("decision", "pass") }
                if !item.isEvidence {
                  Button(decisionTitle("notes")) { start("decision", "notes") }
                }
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
      .sheet(item: $artwork) { review in
        ArtworkSheet(desk: desk, item: item, art: review)
      }
      .sheet(item: $confirmListener) { offer in
        NavigationStack {
          List {
            if let message = desk.audioEvent(item, token: offer.token),
               let raw = message.anchor["response"],
               let answers = try? JSONDecoder().decode([String:String].self, from: Data(raw.utf8)) {
              ListenerConfirmation(desk: desk, item: item, offer: offer, answers: answers, original: message.id)
            } else { Text("Open the device used for the original response.") }
          }.navigationTitle("Listener confirmation").navigationBarTitleDisplayMode(.inline)
        }
      }
      .fullScreenCover(item: $audioRoom, onDismiss: {
        if marking { marking = false; cleanVoice() }
        mark = nil
      }) { playback in
        DeskAudioRoom(desk: desk, item: item, offer: playback.offer, directory: desk.root) { point in
          prepare("note", "", nil)
          draftAnchor = [:]
          change = nil
          mark = point
          marking = true
        }
        .sheet(isPresented: $marking, onDismiss: { cleanVoice(); mark = nil }) { composer }
      }
      .sheet(item: $listening, onDismiss: {
        if let line = listeningLine {
          listeningLine = nil
          block = line
          start("note")
        }
      }) { read in
        ScriptListener(desk: desk, source: item, performance: read) { listeningLine = $0 }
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
          ProjectView(p: player, opening: $opening, connected: true,
                      historical: desk.auditions.earlier.contains(item.id)) { saved in
            if let saved { returnFeedback(saved) } else { self.player = nil }
          }
          .disabled(opening)
          .alert("Feedback remains on this device", isPresented: .constant(queueError != nil)) {
            Button("OK") { queueError = nil }
          } message: {
            Text(queueError ?? "")
          }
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
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
        .receive(on: RunLoop.main)) { notice in
        if let type = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
           type == AVAudioSession.InterruptionType.began.rawValue, voice != nil || askingMic { cancelRetake() }
      }
      .onChange(of: stage.playing) { _, playing in if playing { playback.stop() } }
      .activityClock(desk.doc, time: $activityTime)
      .onDisappear {
        stage.close()
        playback.stop()
      }
      .onChange(of: phase) { _, p in
        if p != .active {
          stage.leaveForeground()
          playback.stop()
          if voice != nil || p == .background { cancelRetake() }
        }
      }
  }

  private var evidence: some View {
    VStack(alignment: .leading, spacing: 14) {
      ForEach(item.blocks.filter { !$0.id.hasPrefix("L") }) { line in
        VStack(alignment: .leading, spacing: 8) {
          if line.id == "claim" {
            Text("Claim").font(.headline).foregroundStyle(Color.accent)
            Text(line.text).font(.system(.title2, design: .serif)).lineSpacing(4)
              .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Text(item.details).font(.subheadline)
            Text("A plan may describe a proposal. Check the date and viewpoint. Missing evidence calls for a hold. Conflicting evidence calls for a correction.").font(.footnote)
            ForEach(desk.doc?.items.filter { item.refs.contains($0.id) } ?? []) { page in
              Button(page.title, systemImage: "doc.richtext") {
                Task { await desk.open(page) }
              }.buttonStyle(.bordered)
            }
          } else if let url = line.publicSource {
            Link(destination: url) {
              Label("Open original · \(url.host ?? "")", systemImage: "arrow.up.right.square")
            }
          } else if line.id.hasPrefix("link") {
            Text("Source link unavailable. If you can’t verify the claim, choose Decide, then Hold for more evidence.").foregroundStyle(.orange)
          } else {
            Text(line.text).font(line.id.hasPrefix("source") ? .headline : .body)
              .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
          }
          if !line.id.hasPrefix("link") {
            Button("Annotate", systemImage: "text.bubble") {
              block = line.id
              start()
            }.font(.caption)
          }
        }.id(line.id)
      }
      DisclosureGroup("Supporting references") {
        ForEach(item.blocks.filter { $0.id.hasPrefix("L") }) { line in
          Text(line.text).font(.callout).textSelection(.enabled).padding(.vertical, 4)
        }
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding()
      .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
  }

  private var script: some View {
    let canCheck = item.decisionMode == .draft && desk.decisionStatus(item) == nil
    return VStack(alignment: .leading, spacing: 12) {
      if !hidden && (item.kind == "story" || item.kind == "direction") {
        if let read = ScriptRead.find(item, in: desk.doc, preferred: UserDefaults.standard.string(forKey: "scriptVoice." + item.id)) {
          Button("Listen", systemImage: "headphones") {
            stage.close()
            playback.stop()
            listening = read
          }.buttonStyle(.borderedProminent)
        }
        Button("Reading copy", systemImage: "text.book.closed") {
          stage.close()
          playback.stop()
          reading = true
        }.font(.subheadline.bold())
      }
      if item.kind == "story" {
        Button(
          hidden ? "Show text" : "Hide for retelling", systemImage: hidden ? "eye" : "eye.slash"
        ) {
          playback.stop()
          feedbackOpen = false
          hidden.toggle()
        }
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
      if e.author == ProductionDesk.author {
        Text(desk.transferStatus(e)).font(.caption.bold()).foregroundStyle(.secondary)
      }
      if let suggestion = e.anchor["suggestion"] {
        Text("Suggested · " + suggestion).foregroundStyle(.mint)
      }
      ForEach(e.attachments, id: \.self) { file in
        if file.hasSuffix(".png"), let image = UIImage(contentsOfFile: desk.file(file).path) {
          Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 240)
        } else if file.hasSuffix(".m4a") {
          RecordingRow(playback: playback, url: desk.file(file), subject: "feedback recording", beforePlay: stage.close)
        } else {
          Button("Share attachment") { inspecting = desk.file(file) }
        }
      }
      HStack {
        Button("Reply") { start("reply", "", e.id) }
        if item.id != e.item, let original = desk.doc?.items.first(where: { $0.id == e.item }) {
          Button("Open R\(original.revision)") { Task { await desk.open(original) } }
            .disabled(desk.busy)
        } else if item.id == e.item, let id = e.anchor["block"], !id.isEmpty,
                  !item.blocks.contains(where: { $0.id == id }) {
          Text("Original passage unavailable").font(.caption)
        } else if item.id == e.item {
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
    stage.close()
    playback.stop()
    decision = kind == "decision" ? initial.lowercased() : ""
    stageAssignment = desk.doc?.producerStages?[item.id]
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
    if item.decisionMode == .stage && kind == "decision" { block = "" }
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
        if let mark {
          Section(mark.label) {
            ForEach(PerformanceAction.allCases, id: \.rawValue) { option in
              Button {
                change = option
              } label: {
                Label(option.title, systemImage: change == option ? "checkmark.circle.fill" : "circle")
              }.buttonStyle(.borderless)
            }
            if let change { Text(change.detail).font(.footnote) }
          }
        } else if action == "note", desk.doc?.steps?[item.id]?.needsHuman == true,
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
            if item.isEvidence {
              Text(item.blocks[0].text).fixedSize(horizontal: false, vertical: true)
              if decision == "pass" {
                Text("To add a note, use Annotate separately. Approval requires an unchanged claim.")
                  .font(.subheadline)
              }
            } else { Text(scopeExplanation).font(.subheadline) }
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
        if scoped && item.decisionMode == .stage {
          if decision != "pass" {
            Section("What should production check?") {
              TextField(notePrompt, text: $comment, axis: .vertical).lineLimit(3...12)
              Text("Type or dictate your feedback here. To send a recording, close this form and add a separate note.").font(.footnote)
            }
          } else if !item.isEvidence {
            Text("Approval covers the whole stage. To hold for feedback, choose Add notes and hold.")
          }
        } else {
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
            ) { record() }.disabled(askingMic || stopping)
            if clip != nil, voice == nil { Text("Recording attached").font(.caption) }
            if voice != nil { Button("Cancel recording") { cancelRetake() } }
            if let attachment {
              Image(uiImage: attachment).resizable().scaledToFit().frame(maxHeight: 150)
            }
          }
        }
      }
      .navigationTitle(mark == nil ? "Feedback" : "Performance feedback").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { if marking { marking = false } else { compose = false } } }
        ToolbarItem(placement: .confirmationAction) {
          Button(marking ? "Send feedback" : scoped ? "Submit decision" : "Save") { save() }.disabled(!canSave)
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
      guard voice.isRecording else { cancelRetake(); return }
      stopping = true
      let request = micRequest
      voice.stop()
      Task {
        try? await Task.sleep(for: .seconds(10))
        if stopping && micRequest == request {
          cancelRetake()
          error = "Recording could not finish. Your earlier attachment is unchanged."
        }
      }
      return
    }
    guard !askingMic else { return }
    askingMic = true
    let request = UUID()
    micRequest = request
    Task {
      let allowed = await AVAudioApplication.requestRecordPermission()
      guard request == micRequest else { return }
      askingMic = false
      guard compose || marking else { return }
      guard VoiceReplacement.mayStart(request, current: micRequest, composing: compose || marking, phase: phase) else {
        error = "Recording did not start. Tap Record when you return."
        return
      }
      guard allowed else {
        error = "Allow microphone access in Settings."
        return
      }
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
      do {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, options: [.defaultToSpeaker])
        try session.setActive(true)
        let rec = try AVAudioRecorder(
          url: url,
          settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
          ])
        let listener = VoiceCompletion { success in
          guard micRequest == request, voice?.url == url else { return }
          let finished = success && stopping && (compose || marking) && phase == .active
          voice = nil
          completion = nil
          stopping = false
          try? AVAudioSession.sharedInstance().setCategory(.playback)
          do { try VoiceReplacement.finish(url, active: finished, clip: &clip) }
          catch { self.error = error.localizedDescription }
        }
        rec.delegate = listener
        guard rec.record() else { throw ReviewError("Unable to record.") }
        completion = listener
        voice = rec
      } catch {
        try? FileManager.default.removeItem(at: url)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        self.error = error.localizedDescription
      }
    }
  }
  func cancelRetake() {
    micRequest = UUID()
    askingMic = false
    completion = nil
    stopping = false
    guard let pending = voice else { return }
    pending.stop()
    voice = nil
    VoiceReplacement.cancel(pending.url)
    try? AVAudioSession.sharedInstance().setCategory(.playback)
  }
  func cleanVoice() {
    cancelRetake()
    if let clip { try? FileManager.default.removeItem(at: clip) }
    clip = nil
    try? AVAudioSession.sharedInstance().setCategory(.playback)
  }
  func save() {
    do {
      var submission = draftAnchor
      guard (compose || marking), canSave, !decisionSaved else { return }
      if marking {
        guard let mark, let change, desk.doc?.items.contains(item) == true else { throw ReviewError("The assignment changed.") }
        let attachments = try clip.map { [try desk.save(Data(contentsOf: $0), ext: "m4a")] } ?? []
        try desk.sendPerformance(item, mark: mark, change: change, note: comment, attachments: attachments)
        marking = false
        return
      }
      var text = comment.isEmpty ? "Voice feedback" : comment
      if scoped, let mode = item.decisionMode {
        guard stageAssignment == desk.doc?.producerStages?[item.id] else {
          throw ReviewError("This assignment changed. Reopen the current check before deciding.")
        }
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
      decisionSaved = scoped || (action == "decision" && desk.storyboardReview(item) != nil)
      compose = false
    } catch { self.error = error.localizedDescription }
  }
  func openProject(_ media: DeskItem.Media) {
    guard let library = desk.doc?.id, desk.doc?.items.contains(item) == true, !opening else { return }
    stage.close()
    opening = true
    let url = desk.file(media.file)
    let local = desk.root
    let selection = item
    Task {
      let transfer = BackgroundTransfer.hold("Open review project")
      defer { transfer.finish() }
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
        guard library == desk.doc?.id, desk.doc?.items.contains(selection) == true,
              desk.doc?.isArchived(selection) == false else { throw ReviewError("Reopen this edition.") }
        projectLibrary = library
        player = TimelinePlayer(project)
        opening = false
      } catch {
        self.error = error.localizedDescription
        opening = false
      }
    }
  }
  func returnFeedback(_ project: EditTimeline) {
    guard !opening, let projectLibrary else { return }
    opening = true
    Task {
      defer { opening = false }
      do {
        try await desk.queueFeedback(project, for: item, library: projectLibrary)
        player?.close()
        player = nil
      } catch { queueError = error.localizedDescription }
    }
  }
}

extension ProductionDesk {
  func queueFeedback(_ project: EditTimeline, for item: DeskItem, library: String) async throws {
    guard !auditions.earlier.contains(item.id), library == doc?.id, doc?.items.contains(item) == true else { throw ReviewError("Reopen this edition.") }
    let transfer = BackgroundTransfer.hold("Queue project feedback")
    defer { transfer.finish() }
    let export = try await Task.detached { try project.exportFeedback() }.value
    defer { try? FileManager.default.removeItem(at: export.url) }
    #if REVIEW_SMOKE && targetEnvironment(simulator)
    afterFeedbackExport?()
    #endif
    guard !auditions.earlier.contains(item.id), library == doc?.id, doc?.items.contains(item) == true, doc?.isArchived(item) == false else {
      throw ReviewError("The edition changed. Saved feedback stays on this device.")
    }
    let name = export.sha256 + ".zip"
    let target = file(name)
    let damaged = file("damaged-" + UUID().uuidString + ".zip")
    try await Task.detached {
      try ProductionDesk.storeFeedback(export.url, hash: export.sha256, at: target, damaged: damaged)
    }.value
    guard !auditions.earlier.contains(item.id), library == doc?.id, doc?.items.contains(item) == true, doc?.isArchived(item) == false else {
      throw ReviewError("Reopen this edition. Saved feedback stays on this device.")
    }
    try add(item, action: "snapshot", text: "Project feedback", anchor: ["project": project.id], attachments: [name])
  }

  nonisolated static func storeFeedback(_ source: URL, hash: String, at target: URL, damaged: URL) throws {
    let fm = FileManager.default
    let tmp = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tmp")
    defer { try? fm.removeItem(at: tmp) }
    try fm.copyItem(at: source, to: tmp)
    guard try Source.identify(Review.regularFile(tmp), name: target.lastPathComponent).sha256 == hash else {
      throw ReviewError("Feedback package changed. Check the saved copy.")
    }
    if fm.fileExists(atPath: target.path) {
      if try Source.identify(Review.regularFile(target), name: target.lastPathComponent).sha256 == hash { return }
      try fm.copyItem(at: target, to: damaged)
      _ = try fm.replaceItemAt(target, withItemAt: tmp)
    } else {
      try fm.moveItem(at: tmp, to: target)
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

private struct RightsPanel: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  let report: RightsChecklist
  @State private var issue: String?
  @State private var selected: RightsChecklist.Source?
  private struct Draft: Codable {
    let token: String
    let decision: RightsChecklist.Decision
  }
  @State private var drafts: [String: Draft] = [:]
  @State private var marked = Set<String>()
  @State private var confirmBatch = false
  @State private var startAction = ""
  private var selectable: Set<String> {
    Set(report.sources.filter { source in
      !drafts.keys.contains { covers($0, source) } && !waiting.contains { covers($0, source) }
    }.map(\.id))
  }
  private func group(_ operation: String) {
    startAction = operation
    selected = .init(id: "selection", kind: "\(marked.count) selected sources", reason: "group", shots: [])
  }
  @State private var choosing = false
  @State private var unreadable = false
  private var waiting: Set<String> { desk.pendingRights(item, report.token) }
  private func covers(_ key: String, _ source: RightsChecklist.Source) -> Bool {
    key == "all" || key == source.id || key == source.kind
  }

  init(desk: ProductionDesk, item: DeskItem, report: RightsChecklist) {
    self.desk = desk
    self.item = item
    self.report = report
  }

  private var draftFile: URL {
    desk.file("rights-draft-\(DeskStore.hash(Data(item.id.utf8)))-\(item.revision).json")
  }
  private func loadDrafts() {
    guard FileManager.default.fileExists(atPath: draftFile.path) else { return }
    do { drafts = try JSONDecoder().decode([String: Draft].self, from: Data(contentsOf: draftFile)) }
    catch { unreadable = true; issue = "Could not read saved source choices. No choices have been sent." }
  }
  private func persist(_ next: [String: Draft]) throws {
    guard !unreadable else { throw ReviewError("Saved drafts are unavailable.") }
    if next.isEmpty {
      if FileManager.default.fileExists(atPath: draftFile.path) { try FileManager.default.removeItem(at: draftFile) }
    } else {
      try JSONEncoder().encode(next).write(to: draftFile, options: [.atomic, .completeFileProtection])
    }
    drafts = next
  }
  private func removeDraft(_ target: String) {
    var next = drafts
    next.removeValue(forKey: target)
    do { try persist(next); issue = nil }
    catch { issue = "Could not remove the saved draft." }
  }
  private var pending: Bool { desk.sentRights(item, report.token) }
  private var staleDrafts: Bool { drafts.values.contains { $0.token != report.token } }
  private func stage(_ target: String, _ operation: String, _ note: String) {
    let ids = target == "selection" ? marked.sorted() : [target]
    var next = drafts
    for id in ids {
      let decision = RightsChecklist.Decision(target: id, operation: operation, note: note)
      guard report.allowsBatch([decision]), !waiting.contains(where: { report.overlaps($0, id) }),
        !next.values.contains(where: { $0.decision.target != id && report.overlaps($0.decision.target, id) })
      else {
        issue = "This choice overlaps a pending decision or another draft. Review that source first."
        selected = nil
        return
      }
      next[id] = Draft(token: report.token, decision: decision)
    }
    do {
      try persist(next)
      marked.removeAll()
      choosing = false
      selected = nil
      issue = nil
    } catch {
      selected = nil
      issue = "Could not save the draft on this device. No choice was sent."
    }
  }
  @State private var limitUse = false
  @State private var useThrough = Calendar.current.date(byAdding: .day, value: 30, to: Date()) ?? Date()
  @State private var loaded = false
  @ViewBuilder private func quickApproval(_ ids: Set<String>) -> some View {
    if let region = report.sharedTerritory(ids),
       report.sources.filter({ ids.contains($0.id) }).allSatisfy({ $0.reason == "study" && $0.detail?.lane == "decision" && $0.detail?.outcome == nil }) {
      let ends = report.sources.filter { ids.contains($0.id) }.compactMap { $0.detail?.sourceEnd }
      if let earliest = ends.min(), earliest < RightsChecklist.Terms.dayFormatter().string(from: Date()) {
        Text("Source terms ended \(earliest). Enter renewed terms or provide evidence.").font(.subheadline)
      } else {
      VStack(alignment: .leading, spacing: 7) {
        Toggle("Set expiration date", isOn: $limitUse)
        if limitUse {
          DatePicker("Private use through", selection: $useThrough, in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date)
        } else {
          Text("No added expiry").font(.subheadline)
        }
        if let earliest = ends.min() {
          let chosen = RightsChecklist.Terms.dayFormatter().string(from: useThrough)
          let end = limitUse ? min(chosen, earliest) : earliest
          Text(ids.count == 1 ? "Private use through \(end)" : "Earliest expiry · \(end). Each source keeps its limit.")
            .font(.subheadline.bold())
          if limitUse && earliest < chosen {
            Text("The earlier source limit still applies.").font(.footnote)
          }
        }
        if let member = desk.doc?.administration?.members.first(where: { $0.id == desk.autoLink?.identifier }) {
          Text("Submitting from \(member.user) · \(member.label)").font(.caption)
        }
        Text("I confirm permission for this edit and private screening in \(region). Existing source limits, conditions and credits still apply.")
          .font(.footnote)
        Text("Submits now for producer access checks. No public release or spending.").font(.caption)
        Button(ids.count == 1 ? "Submit private approval" : "Submit private approval · \(ids.count) sources") {
          do {
            guard loaded, !unreadable, !pending, ids.isSubset(of: selectable) else {
              throw ReviewError("Check outstanding choices before approving.")
            }
            let choices = try report.privateOverride(ids, through: limitUse ? useThrough : nil)
            try desk.resolveRightsBatch(item, report.token, decisions: choices)
            marked.removeAll()
            choosing = false
            issue = nil
            Task { await desk.sync() }
          } catch { issue = error.localizedDescription }
        }.buttonStyle(.borderedProminent).disabled(!loaded || unreadable || pending || desk.busy || !ids.isSubset(of: selectable))
      }
      }
    }
  }
  private func sendDrafts() {
    guard !staleDrafts else { return }
    do {
      try desk.resolveRightsBatch(item, report.token, decisions: drafts.values.map(\.decision).sorted { $0.target < $1.target })
      do { try persist([:]); issue = nil }
      catch { issue = "Decisions were queued, but the saved drafts could not be cleared." }
    } catch { issue = error.localizedDescription }
  }
  private func refresh() {
    do {
      try desk.resolveRights(item, report.token, target: "all", operation: "refresh", note: "Refresh the current production rights report")
      issue = nil
    } catch { issue = error.localizedDescription }
  }
  @ViewBuilder private func list(_ rows: [RightsChecklist.Source]) -> some View {
    ForEach(rows) { source in
      Button {
        if choosing {
          guard selectable.contains(source.id) else { return }
          if !marked.insert(source.id).inserted { marked.remove(source.id) }
        } else { selected = source }
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text(source.detail == nil ? source.name : source.id + " · " + source.name).font(.subheadline.bold())
            Text(source.detail?.need ?? source.explanation)
              .font(.footnote).foregroundStyle(.secondary)
            if waiting.contains(where: { covers($0, source) }) {
              Label("Submitted · awaiting updated report", systemImage: "clock").font(.caption)
            }
            if let draft = drafts.values.first(where: { covers($0.decision.target, source) }) {
              Text(draft.token == report.token ? "Decision drafted" : "Draft needs review against the updated report")
                .font(.caption).foregroundStyle(.tint)
            }
          }
          Spacer()
          Image(systemName: choosing ? (marked.contains(source.id) ? "checkmark.circle.fill" : "circle") : "chevron.right").font(.caption)
        }.padding(.vertical, 6).contentShape(Rectangle())
      }.buttonStyle(.plain)
        .accessibilityAddTraits(choosing && marked.contains(source.id) ? .isSelected : [])
        .disabled(choosing && !selectable.contains(source.id))
      Divider()
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if report.state == "blocked" {
        if !pending {
          if choosing {
            Text("\(marked.count) of \(selectable.count) selected").font(.headline)
            HStack {
              Button("Select all") { marked = selectable }.disabled(marked == selectable)
              Button("Clear selection") { marked.removeAll() }.disabled(marked.isEmpty)
            }.buttonStyle(.bordered)
            Text("Use a shared decision only if the same terms cover every selected source. Existing drafts are skipped.").font(.footnote)
            if !marked.isEmpty {
              if report.sharedTerritory(marked) != nil {
                quickApproval(marked)
                Button("Enter detailed terms…") { group("screen") }
              } else {
                Text("Group approval requires matching files and one territory for all selected sources. Open each source for details.").font(.footnote)
              }
              Button("Provide shared evidence…") { group("evidence") }
              Button("Request replacements…") { group("replace") }
            }
            Button("Cancel selection") { choosing = false; marked.removeAll() }
          } else {
            if report.openChoices.isEmpty {
              Text("No decision due. Production must check the remaining sources.").font(.footnote)
            }
            if let next = report.openChoices.first(where: { selectable.contains($0.id) }) {
              Text(next.detail == nil ? next.name : next.id + " · " + next.name).bold()
              Text(next.detail?.need ?? next.explanation).font(.footnote)
              if next.detail?.territory != nil {
                quickApproval([next.id])
                Button("Enter detailed terms…") { startAction = "screen"; selected = next }
              }
              Button("See evidence and other options") { startAction = ""; selected = next }
            }
            if !selectable.isEmpty {
              HStack {
                Button("Select sources") { choosing = true }
                Button("Select all (\(selectable.count))") { marked = selectable; choosing = true }
              }.buttonStyle(.bordered)
            }
          }
        }
        if report.last == "refresh" {
          Text("File check complete. Existing use limits still apply.").font(.footnote)
        }
        if choosing {
          list(report.sources)
        } else {
          DisclosureGroup("Source details (\(report.sources.count))") { list(report.sources) }
        }
      } else if report.state == "unavailable" {
        Text("Production couldn’t read the report. Run the check again.")
      } else {
        Text("Source checks passed. Production must verify the recording edition before a fresh estimate.")
      }
      if pending {
        Label(desk.rightsStatus(item, token: report.token) ?? "Saved on this device", systemImage: "clock")
        Text("Waiting for an updated report. If it stays unchanged, ask the operator to check this device’s access for this edition.").font(.footnote)
      }
      if !drafts.isEmpty {
        Text("Draft decisions (\(drafts.count))").font(.headline)
        ForEach(drafts.keys.sorted(), id: \.self) { target in
          if let draft = drafts[target] {
            HStack {
              VStack(alignment: .leading) {
                Text(draft.token != report.token ? "Earlier report · " + target : report.sources.first(where: { $0.id == target })?.name ?? target).font(.subheadline.bold())
                if draft.decision.operation == "screen",
                   let saved = try? JSONDecoder().decode(RightsChecklist.Terms.self, from: Data(draft.decision.note.utf8)) {
                  Text(saved.expires == "perpetual" ? "Private screening · No added expiry" : "Private screening through " + saved.expires)
                    .font(.caption).foregroundStyle(.secondary)
                  if draft.token == report.token, let source = report.sources.first(where: { $0.id == target }) {
                    if !saved.valid(in: source.detail?.territory, renewal: source.detail?.needsRenewal == true) {
                      Text("Check the date and terms before sending.").font(.caption).foregroundStyle(.orange)
                    }
                    Button("Edit terms") { startAction = "screen"; selected = source }.buttonStyle(.borderless)
                  }
                } else {
                  Text(draft.decision.operation == "screen" ? "Check saved terms" : draft.decision.note)
                    .font(.caption).foregroundStyle(.secondary)
                }
                if draft.token != report.token { Text("Review again before sending").font(.caption).foregroundStyle(.orange) }
              }
              Spacer()
              Button("Remove", systemImage: "xmark.circle") { removeDraft(target) }
                .labelStyle(.iconOnly).accessibilityLabel("Remove draft")
            }
          }
        }
        if staleDrafts {
          Text("Earlier drafts stay on this device. Remove a draft if its source has already cleared. Only open sources still need attention.").font(.footnote)
        }
        if drafts.values.contains(where: { $0.token == report.token }) {
        Button("Submit all (\(drafts.count))") { confirmBatch = true }
          .confirmationDialog("Send \(drafts.count) saved choices to production?", isPresented: $confirmBatch, titleVisibility: .visible) {
            Button("Submit all") { sendDrafts() }
          } message: { Text("Only the drafts listed here will be sent. Production will validate each permission.") }
          .buttonStyle(.borderedProminent)
          .disabled(pending || staleDrafts || !report.allowsBatch(drafts.values.map(\.decision)))
        }
      }
      if report.state != "enrollment", !pending {
        Button("Check all sources on Mac", systemImage: "arrow.clockwise") { refresh() }
          .buttonStyle(.bordered).disabled(!drafts.isEmpty)
        Text("Checks retained records. No permissions or spending are approved.").font(.caption)
      }
      if let issue { Text(issue).foregroundStyle(.orange) }
    }
    .onAppear { loadDrafts(); loaded = true }
    .onChange(of: report.token) { _, _ in selected = nil; marked.removeAll(); choosing = false; limitUse = false }
    .sheet(item: $selected, onDismiss: { startAction = "" }) { source in
      SourceDecision(desk: desk, source: source, initial: startAction,
        group: source.id == "selection" ? report.sources.filter { marked.contains($0.id) } : [],
        pending: pending, prior: drafts[source.id]?.token == report.token ? drafts[source.id]?.decision : nil) { op, text in
        stage(source.id, op, text)
      }
    }
  }
}

private struct SourceDecision: View {
  @ObservedObject var desk: ProductionDesk
  let source: RightsChecklist.Source
  let initial: String
  let group: [RightsChecklist.Source]
  let pending: Bool
  let prior: RightsChecklist.Decision?
  let submit: (String, String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var action = "verify"
  @State private var note = ""
  @State private var credit = ""
  @State private var conditions = ""
  @State private var expiry = ""
  private var terms: RightsChecklist.Terms {
    .init(scope: "screening", territory: territory ?? "",
          evidence: note.trimmingCharacters(in: .whitespacesAndNewlines),
          conditions: conditions.trimmingCharacters(in: .whitespacesAndNewlines), expires: expiry.isEmpty ? "perpetual" : expiry)
  }
  @State private var confirm = false

  private var territory: String? { detail?.territory ?? group.first?.detail?.territory }
  private var detail: RightsChecklist.Detail? { source.detail }
  private var needsRenewal: Bool { detail?.needsRenewal == true || group.contains { $0.detail?.needsRenewal == true } }
  private var instructions: String {
    switch action {
    case "screen": "I checked the original, the permission evidence, editing conditions and required credits. I confirm production and private screening rights in \(terms.territory). Existing source limits still apply. Public release and spending remain separate."
    case "verify": "Match this source against the retained files and rerun the production check. If terms are unclear, choose a replacement or provide evidence."
    case "credit": "Draft an upper-right credit for up to four seconds during each use. Production must verify permission and any required license text or links before using it."
    case "own": "I control the rights needed for this use, including commercial video."
    case "permit": "I have permission for this use, including commercial video."
    case "evidence": "Tell production where to check, such as a license title and date or an archive accession number. Keep contracts and private information off Drive."
    case "remove": "Prepare a cut list for these uses. Check dependent claims, sound and continuity before editing."
    case "generate": "Request a brief and price for an original replacement. The held source stays private. No generation starts now."
    case "authorize": "Authorize up to \(detail?.credits ?? 0) credits for this replacement."
    default: "Search the episode register for cleared alternatives. If there are none, production will report that here."
    }
  }
  private var message: String {
    if action == "screen" {
      return (try? String(decoding: JSONEncoder().encode(terms), as: UTF8.self)) ?? ""
    }
    if action == "credit" { return credit.trimmingCharacters(in: .whitespacesAndNewlines) }
    let extra = note.trimmingCharacters(in: .whitespacesAndNewlines)
    return extra.isEmpty || action == "authorize" ? instructions : instructions + " " + extra
  }
  private var button: String {
    switch action {
    case "screen": "Confirm private screening terms"
    case "verify": "Verify on Mac"
    case "credit": "Prepare corner credit"
    case "own","permit": "Record my statement"
    case "evidence": "Send evidence reference"
    case "remove": "Prepare removal plan"
    case "generate": "Request estimate"
    case "authorize": "Authorize up to \(detail?.credits ?? 0) credits"
    default: "Find a cleared replacement"
    }
  }
  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(source.reason == "group" ? source.kind : source.name).font(.title3.bold())
          if let d = detail {
            Text(d.origin).foregroundStyle(.secondary)
            Text(d.preview)
          }
          if !source.shots.isEmpty { Text("Shots " + source.shots.map(String.init).joined(separator: ", ")).font(.caption) }
        } header: { Text(source.id + " · " + source.kind.capitalized) }
        if let d = detail {
          Section("Evidence found") {
            Text("What we verified").font(.headline)
            Text(d.basis)
            if let check = d.fileCheck {
              Label(check == "matched" ? "Retained files match. Permission is separate." :
                "File check failed or incomplete. Production must verify the source.",
                systemImage: check == "matched" ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.footnote)
            }
          }
          Section("What you need to decide") {
            Text(d.need)
            if source.reason != "study" { Text(source.explanation) }
            if let outcome = d.outcome { Text(outcome).foregroundStyle(.secondary) }
          }
        } else if source.reason == "group" {
          Section("Included sources") {
            ForEach(group) { row in
              VStack(alignment: .leading) {
                Text(row.name).bold()
                Text(row.detail?.basis ?? row.explanation).font(.footnote)
                Text(row.detail?.need ?? row.explanation).font(.footnote)
              }
            }
          }
        } else { Text(source.explanation) }
        if pending {
          Section {
            Text("Production is updating the report. You can draft a decision now and review it against the updated report before sending.")
          }
        }
        Section("What should happen?") {
            if group.isEmpty {
            Picker("Next step", selection: $action) {
              Text("Choose an action").tag("")
              if detail?.territory != nil { Text("Approve use for production and private screening").tag("screen") }
              if detail != nil { Text("Check file identity only").tag("verify") }
              Text("Use another source").tag("replace")
              if detail != nil {
                Text("Draft a corner credit").tag("credit")
                Text("Confirm ownership").tag("own")
                Text("Confirm permission").tag("permit")
                Text("Commission an original").tag("generate")
                Text("Remove from episode").tag("remove")
                if detail?.credits != nil { Text("Review replacement estimate").tag("authorize") }
              }
              Text("Provide evidence").tag("evidence")
            }.pickerStyle(.inline).labelsHidden()
            } else {
              Text(action == "screen" ? "Approve use of all \(group.count) sources for private screening" :
                action == "evidence" ? "Provide evidence for all \(group.count) sources" : "Request \(group.count) replacements").bold()
            }
            if !action.isEmpty {
            Text(instructions).font(.footnote)
            if action == "screen" {
              TextField("Evidence, e.g. plan and invoice date or catalog ID", text: $note, axis: .vertical)
              TextField("Conditions and credit requirements", text: $conditions, axis: .vertical)
              TextField(needsRenewal ? "Renewed through YYYY-MM-DD" : "Optional end date · YYYY-MM-DD", text: $expiry)
                .keyboardType(.numbersAndPunctuation)
              if let end = ([source] + group).compactMap({ $0.detail?.sourceEnd }).min() {
                Text(needsRenewal ? "Source terms expired. Enter renewal evidence and its end date." : "Existing source limit · \(end)").font(.footnote)
              }
              Text(needsRenewal ? "Keep private documents off this form." : "Use a short reference without links or private documents. Leave the date blank for no added expiry.").font(.caption)
            } else if action == "credit" {
              TextField("Short credit", text: $credit)
              ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 10).fill(.black).aspectRatio(16/9, contentMode: .fit)
                Text(credit).font(.caption).foregroundStyle(.white).padding(10)
              }.accessibilityLabel("Upper-right credit preview")
              Text("Up to 72 characters. Credit alone does not grant permission.").font(.caption)
            } else if action == "authorize" {
              Text(detail?.estimate ?? "")
              Text("Valid through " + (detail?.until ?? "") + ". Production checks still apply.")
            } else {
              TextField(action == "evidence" ? "Document or catalog reference" : "Optional directions",
                        text: $note, axis: .vertical).lineLimit(1...4)
            }
            Button(action == "authorize" ? "Save budget authorization" : "Save choice") {
              if ["own","permit","authorize","screen"].contains(action) { confirm = true }
              else { submit(action, message) }
            }.disabled(message.unicodeScalars.count > 1000 || (action == "screen" && !terms.valid(in: territory, renewal: needsRenewal)) || (action == "evidence" && note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
              || (action == "credit" && !RightsChecklist.Detail.clean(message, limit: 72)))
            Text("Save creates a draft on this device. Submit all sends your choices to production.").font(.caption)
            }
        }
      }
      .navigationTitle("Source rights").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
        if pending { DeskSyncToolbar(desk: desk) }
      }
      .onAppear {
        credit = detail?.credit ?? ""
        action = prior?.operation ?? initial
        if let prior {
          if action == "screen", let saved = try? JSONDecoder().decode(RightsChecklist.Terms.self, from: Data(prior.note.utf8)),
             saved.territory == detail?.territory {
            note = saved.evidence
            conditions = saved.conditions
            expiry = saved.expires == "perpetual" ? "" : saved.expires
          } else if action == "screen" { action = "verify" }
          else if action == "credit" { credit = prior.note }
          else if action == "authorize" && detail?.credits == nil { action = "verify" }
          else if prior.note.hasPrefix(instructions) { note = String(prior.note.dropFirst(instructions.count)).trimmingCharacters(in: .whitespaces) }
        }
      }
      .confirmationDialog(source.name, isPresented: $confirm, titleVisibility: .visible) {
        Button(button) { submit(action, message) }
      } message: {
        Text(action == "screen" ? "\(instructions)\n\(terms.evidence)\n\(terms.conditions)\n\(expiry.isEmpty ? "No added expiry" : expiry)" : message)
      }
    }
  }
}

private struct RecoveryPanel: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  let plan: RecordingEstimate
  let recovery: RecordingEstimate.Recovery
  @State private var confirm = false
  private var label: String {
    switch recovery.kind {
    case "rate": "Retry missing readings · up to \(recovery.cost) estimated credits"
    case "checks": "Resume audio checks · no credits"
    default: "Check provider history · no credits"
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(recovery.title).font(.headline)
      Text("\(plan.numbers.count - recovery.missing.count) of \(plan.numbers.count) new recordings saved.")
      if !recovery.missing.isEmpty {
        Text("Missing cues · " + recovery.missing.map(String.init).joined(separator: ", ")).font(.footnote)
      }
      if desk.sentRecovery(item, recovery.token) {
        Text("Request saved. Sync for the Mac’s result.")
      } else {
        Text(recovery.kind == "rate" ? "The Mac checks provider history first. Only missing readings can run, once, within the original order." :
          recovery.kind == "checks" ? "No recordings will be generated." : "The Mac must reconcile the order before any retry. A history check cannot spend credits.").font(.footnote)
        Button(label) { confirm = true }.buttonStyle(.borderedProminent).disabled(!desk.paired)
          .confirmationDialog(label + "?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Confirm") {
              guard desk.paired, desk.doc?.steps?[item.id]?.assignment?.generation?.recovery?.token == recovery.token else {
                desk.error = "Sync to check the current order."; return
              }
              do { try desk.add(item, action: "note", text: label, anchor: ["recoverV1": recovery.token,
                "mode": recovery.kind, "estimate": String(recovery.cost)]) }
              catch { desk.error = error.localizedDescription }
            }
          }
      }
    }
  }
}

private struct GenerationPanel: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  let plan: RecordingEstimate
  let audio: AudioDeskOffer
  @State private var allowMore = false
  @State private var budget = ""
  @State private var confirm = false
  @State private var issue: String?
  private var limit: Int? { allowMore ? Int(budget) : nil }
  private var valid: Bool {
    !allowMore || (limit.map { $0 >= plan.minimum && $0 <= 100_000_000 } ?? false)
  }
  private func submit() {
    do { try desk.respondToEstimate(item, plan, limit: limit) }
    catch { issue = error.localizedDescription }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let report = plan.rights {
        RightsPanel(desk: desk, item: item, report: report).id((desk.doc?.id ?? "") + ":" + item.id + ":" + String(item.revision))
      }
      if let recovery = plan.recovery {
        RecoveryPanel(desk: desk, item: item, plan: plan, recovery: recovery)
      } else if let ceiling = plan.ceiling {
        Text("Episode cap · \(ceiling) credits. Ask the owner to review it in Connection → Users & Permissions.")
      } else {
      Text("Estimated \(plan.credits) credits").font(.headline)
      Text("ElevenLabs · \(plan.numbers.count) new readings").font(.subheadline)
      if !plan.preserved.isEmpty {
        Text(plan.preserved.count == 1 ? "One existing recording will be kept." : "\(plan.preserved.count) existing recordings will be kept.").font(.footnote)
      }
      DisclosureGroup("Review lines to generate") {
        ForEach(audio.lines.filter { plan.numbers.contains($0.number) }) { line in
          VStack(alignment: .leading) {
            Text("Cue \(line.number) · \(line.role)").font(.caption.bold())
            Text(line.text).font(.subheadline)
          }.padding(.vertical, 5)
        }
      }
      }
      if (plan.mayApprove || plan.state == "rights") && desk.sentEstimate(item, plan) {
        Label("Saved · Sync for production status", systemImage: "clock")
      } else if plan.mayApprove {
        if plan.state == "setup" {
          Text("The Mac needs its ElevenLabs connection. You can authorize now. Production will wait for setup.").font(.footnote)
        }
        if plan.limit > 0 || plan.reserved > 0 {
          Text("Already committed · \(plan.reserved) credits. Episode limit · \(plan.limit).").font(.footnote)
        }
        Toggle("Allow future batches up to an episode limit", isOn: $allowMore)
        if allowMore {
          TextField("Total credits · minimum \(plan.minimum)", text: $budget)
            .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
          Text("Future narration batches for this episode and cast can run within this total. Above it, you’ll be asked again.").font(.footnote)
        } else {
          Text("Approve only this batch. Actual usage can vary.").font(.footnote)
        }
        Button("Authorize generation") { confirm = true }.buttonStyle(.borderedProminent).disabled(!valid)
      } else if plan.state == "rights" {
        Text("No audio decision is due. Production needs to clear source and voice permissions before recording.")
        Button("Request rights review") { submit() }.buttonStyle(.bordered)
      } else if plan.state == "requested" && plan.rights == nil {
        Text("The Mac hasn’t supplied a rights checklist. Sync after the receiver update. You can send a note to production in the meantime.")
      }
    }
    .confirmationDialog("Authorize an estimated \(plan.credits) ElevenLabs credits?", isPresented: $confirm, titleVisibility: .visible) {
      Button(limit.map { "Authorize with \($0)-credit episode limit" } ?? "Authorize this batch only") { submit() }
    } message: {
      Text(limit == nil
        ? "Only the listed lines will be sent for speech generation. Playback and selection remain separate."
        : "This batch and future batches for this episode and cast can run up to the limit without asking again. Playback and selection remain separate.")
    }
    .alert("Recording request", isPresented: .constant(issue != nil)) {
      Button("OK") { issue = nil }
    } message: { Text(issue ?? "") }
  }
}

extension AudioDeskOffer: Identifiable { var id: String { token } }

// Only the signed assignment determines what can be cached. Never unpack a
// provider-supplied filename into the application directory.
extension ProductionDesk {
  func importReviewAudio(_ url: URL) async {
    guard !importingAudio else { return }
    guard let id = doc?.id else {
      audioImportMessage = "Open your production library first, then share Review Audio.zip again."
      return
    }
    let dir = root
    importingAudio = true
    audioImportMessage = nil
    defer { importingAudio = false }
    do {
      let count = try await BackgroundTransfer.run("Import review recordings") {
        try ReviewAudioFiles.unpackLibrary(nil, from: url, root: dir)
      }
      if doc?.id == id {
        audioImportMessage = "Audio saved on this device for " + String(count) +
          (count == 1 ? " assignment." : " assignments.") + " Open a task in My Work to listen."
      }
    } catch {
      if doc?.id == id {
        audioImportMessage = error is ReviewError ? error.localizedDescription :
          "Drive couldn’t deliver a readable ZIP. Save it to this device and use Import all review audio."
      }
    }
  }
}

enum EpisodeProgress: Sendable, Equatable {
  case local, files, finding, download(Int64), bytes(Int64), checking
}
typealias EpisodeReport = @MainActor @Sendable (EpisodeProgress) -> Void

/// A provider can block its own thread even after cancellation. The screen
/// owns the deadline separately and only accepts results from its latest try.
@MainActor
final class EpisodeOpening: ObservableObject {
  @Published private(set) var loading = false
  @Published private(set) var label = "Checking saved audio…"
  @Published private(set) var total: Int64 = 0
  @Published private(set) var received: Int64 = 0
  @Published private(set) var problem: String?
  private var current: UUID?
  private var worker: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  private var onReady: (() -> Void)?
  private var idleTime = Duration.zero
  private var transfer: BackgroundTransfer?

  func start(idle: Duration = .seconds(45),
             operation: @escaping @Sendable (@escaping EpisodeReport) async throws -> Void,
             ready: @escaping () -> Void) {
    cancel()
    let id = UUID()
    current = id
    loading = true
    problem = nil
    update(.local)
    onReady = ready
    transfer = BackgroundTransfer.hold("Open review audio")
    let report: EpisodeReport = { [weak self] progress in
      if self?.current == id { self?.update(progress) }
    }
    worker = Task.detached(priority: .userInitiated) { [weak self] in
      do {
        try await operation(report)
        try Task.checkCancellation()
        await self?.finish(id, error: nil)
      } catch {
        let message = error is ReviewError ? error.localizedDescription :
          "Couldn’t open this audio. Check your connection or choose a saved copy."
        await self?.finish(id, error: message)
      }
    }
    timer = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        guard let self, self.current == id else { return }
        // Count only ticks delivered while active. A suspended app may wake
        // much later with background download callbacks still queued.
        guard UIApplication.shared.applicationState == .active else { continue }
        self.idleTime += .milliseconds(500)
        if self.idleTime >= idle {
          self.finish(id, error: "Audio stopped making progress. Retry or choose a saved copy.")
          return
        }
      }
    }
  }

  private func update(_ step: EpisodeProgress) {
    if case .bytes(let count) = step {
      guard total > 0, count > received, received < total else { return }
      received = min(total, count)
    } else {
      received = 0
      total = 0
      switch step {
      case .local: label = "Checking saved audio…"
      case .files: label = "Opening audio from Files…"
      case .finding: label = "Finding episode in Google Drive…"
      case .download(let size): label = "Downloading episode audio"; total = size
      case .checking: label = "Verifying episode audio…"
      case .bytes: break
      }
    }
    idleTime = .zero
  }

  private func finish(_ id: UUID, error: String?) {
    guard current == id else { return }
    let done = onReady
    cancel()
    problem = error
    if error == nil { done?() }
  }

  func cancel() {
    current = nil
    timer?.cancel()
    worker?.cancel()
    transfer?.finish()
    timer = nil
    worker = nil
    transfer = nil
    onReady = nil
    loading = false
  }
}

enum ReviewAudioFiles {
  static func isLibraryImport(_ url: URL) -> Bool {
    url.isFileURL && url.pathExtension.lowercased() == "zip" &&
      url.deletingPathExtension().lastPathComponent.lowercased().range(
        of: #"^review audio( [0-9]+| \([0-9]+\))?$"#, options: .regularExpression) != nil
  }

  static func check(_ url: URL, sha: String) throws {
    let source = try Review.regularFile(url)
    let file = try FileHandle(forReadingFrom: source)
    defer { try? file.close() }
    var hasher = SHA256(), count = 0
    while let bytes = try file.read(upToCount: 524288), !bytes.isEmpty {
      try Task.checkCancellation()
      count += bytes.count
      guard count <= 512_000_000 else { throw ReviewError("Review audio is too large.") }
      hasher.update(data: bytes)
    }
    guard count > 0, hasher.finalize().map({ String(format: "%02x", $0) }).joined() == sha
    else { throw ReviewError("This audio doesn’t match the current assignment. Sync and retry.") }
  }

  // The audio bookmark is read-only in this app. It never changes the index,
  // the return file or the device's signing identity.
  static func cached(_ offer: AudioDeskOffer, root: URL) throws {
    for sha in Set(offer.required) {
      try check(root.appendingPathComponent(sha + ".wav"), sha: sha)
    }
  }

  static func open(_ offer: AudioDeskOffer, library: String, root: URL,
                   selected: URL? = nil, mode: ReviewFilePicker.Mode = .folder) throws {
    guard DeskStore.valid(library), root.lastPathComponent == library,
      DeskStore.blob(offer.token + ".wav"), offer.required.allSatisfy({ DeskStore.blob($0 + ".wav") })
    else { throw ReviewError("Check the active library.") }
    if selected == nil, (try? cached(offer, root: root)) != nil { return }
    let defaults = UserDefaults.standard
    let legacy = "audio." + library
    let grant = ReviewLibraryFolder.key(library)
    func readFolder(_ url: URL, save: Bool) throws {
      try VideoFolder.scoped(url) {
        let files = try ReviewLibraryFolder.children(url)
        let doc = try ReviewLibraryFolder.manifest(files)
        let cached = try DeskStore.manifest(DeskStore.bytes(root.appendingPathComponent("production.json")))
        try DeskStore.reconcile(cached, doc, in: root, commit: false)
        guard doc.id == library, cached.id == library,
          doc.steps?.values.contains(where: {
            $0.assignment?.mobile?.token == offer.token && $0.assignment?.mobile?.sha256 == offer.sha256
          }) == true else { throw ReviewError("Choose the current review folder for this episode.") }
        if files.contains(where: { $0.lastPathComponent == offer.filename }) {
          try load(offer, from: ReviewLibraryFolder.child(offer.filename, in: files), root: root)
        } else {
          try unpackLibrary(offer, from: ReviewLibraryFolder.child("Review Audio.zip", in: files), root: root)
        }
        if save {
          let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
          // Never convert writable folder or direct Drive feedback into file mode.
          if defaults.data(forKey: "index." + library) != nil || defaults.data(forKey: grant) != nil {
            defaults.set(bookmark, forKey: grant)
            defaults.removeObject(forKey: legacy)
          } else {
            defaults.set(bookmark, forKey: legacy)
          }
        }
      }
    }
    if let selected {
      switch mode {
      case .folder: try readFolder(selected, save: true)
      case .individual: try load(offer, from: selected, root: root)
      case .libraryAudio: try unpackLibrary(offer, from: selected, root: root)
      }
      return
    }
    var last: Error?
    for source in [grant, legacy, "folder." + library, "index." + library] {
      try Task.checkCancellation()
      guard let data = defaults.data(forKey: source) else { continue }
      do {
        let (url, stale) = try ReviewLibraryFolder.resolve(data)
        if source == "index." + library {
          // An individual index alone does not confer a directory grant.
          try VideoFolder.scoped(url) {
            try load(offer, from: url.deletingLastPathComponent().appendingPathComponent(offer.filename), root: root)
          }
        } else if source == legacy {
          let directory = try coordinatedRead(url, options: .immediatelyAvailableMetadataOnly) {
            try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
          }
          if directory { try readFolder(url, save: true) }
          else { try unpackLibrary(offer, from: url, root: root) }
        } else {
          try readFolder(url, save: source == grant && stale)
        }
        return
      } catch { if last == nil { last = error } }
    }
    throw last ?? ReviewError("Connect review audio once to listen on this device.")
  }

  // A picker import is temporary. Install only audio authorized by the local
  // manifest, so the next episode never needs a bookmark to an imported ZIP.
  @discardableResult
  static func unpackLibrary(_ offer: AudioDeskOffer?, from url: URL, root: URL) throws -> Int {
    let doc = try DeskStore.manifest(DeskStore.bytes(root.appendingPathComponent("production.json")))
    let offers = doc.steps?.values.compactMap { $0.assignment?.mobile }.filter { !$0.required.isEmpty } ?? []
    guard doc.id == root.lastPathComponent, !offers.isEmpty,
      offer.map({ requested in offers.contains { $0.token == requested.token && $0.sha256 == requested.sha256 } }) ?? true
    else { throw ReviewError("Sync for the current audio assignment.") }
    let local = root.appendingPathComponent(".library-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: local) }
    try coordinatedRead(url) { input in
      let source = try Review.regularFile(input)
      guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
        (1...2_000_000_000).contains(size) else { throw ReviewError("Check the review library size.") }
      try FileManager.default.copyItem(at: source, to: local)
    }
    try Task.checkCancellation()
    let archive = try Archive(url: local, accessMode: .read)
    var entries = [String: Entry]()
    let names = Set(offers.map { $0.filename })
    for entry in archive where names.contains(entry.path) {
      guard entries[entry.path] == nil, entry.type == .file,
        (1...512_000_000).contains(entry.uncompressedSize)
      else { throw ReviewError("The audio library contains an invalid or duplicate recording.") }
      entries[entry.path] = entry
    }
    guard !entries.isEmpty, offer.map({ entries[$0.filename] != nil }) ?? true else {
      throw ReviewError("This ZIP lacks the current episode. Sync and import the latest Review Audio.zip.")
    }
    var budget: UInt64 = 2_000_000_000
    let countInstalled = entries.count
    let ordered = (offer.map { [$0] } ?? []) + offers
    for current in ordered where entries[current.filename] != nil {
      guard let entry = entries.removeValue(forKey: current.filename),
        entry.uncompressedSize <= budget else { throw ReviewError("Check the review library size.") }
      budget -= entry.uncompressedSize
      let tmp = root.appendingPathComponent(".audio-" + UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: tmp) }
      try Data().write(to: tmp, options: .withoutOverwriting)
      let handle = try FileHandle(forWritingTo: tmp)
      var count: UInt64 = 0
      do {
        let crc = try archive.extract(entry) { bytes in
          try Task.checkCancellation()
          count += UInt64(bytes.count)
          guard count <= entry.uncompressedSize else { throw ReviewError("Incorrect audio length.") }
          try handle.write(contentsOf: bytes)
        }
        try handle.close()
        guard crc == entry.checksum, count == entry.uncompressedSize else { throw ReviewError("Incomplete audio transfer.") }
      } catch { try? handle.close(); throw error }
      try install(current, input: tmp, root: root)
    }
    return countInstalled
  }

  static func load(_ offer: AudioDeskOffer, from url: URL, root: URL) throws {
    try coordinatedRead(url) { try install(offer, input: $0, root: root) }
  }

  static func commitMix(_ verified: URL, sha: String, root: URL) throws {
    try Task.checkCancellation()
    guard DeskStore.blob(sha + ".wav") else { throw ReviewError("Invalid mix identifier.") }
    let dest = root.appendingPathComponent(sha + ".wav")
    if FileManager.default.fileExists(atPath: dest.path) {
      _ = try FileManager.default.replaceItemAt(dest, withItemAt: verified)
    } else { try FileManager.default.moveItem(at: verified, to: dest) }
  }

  private static func install(_ offer: AudioDeskOffer, input: URL, root: URL) throws {
      try Task.checkCancellation()
      let tmp = root.appendingPathComponent(".import-" + UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: tmp) }
      let source = try Review.regularFile(input)
      guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
        size > 0, size <= 512_000_000 else { throw ReviewError("Invalid review file size.") }
      try FileManager.default.copyItem(at: source, to: tmp)
      try check(tmp, sha: offer.sha256)
      if offer.listen {
        try commitMix(tmp, sha: offer.sha256, root: root)
        return
      }
      let archive = try Archive(url: tmp, accessMode: .read)
      var expected = Set(offer.required)
      var budget = 512_000_000
      for entry in archive {
        let sha = String(entry.path.dropLast(4))
        guard entry.type == .file, entry.path == sha + ".wav", DeskStore.blob(entry.path),
          expected.remove(sha) != nil, entry.uncompressedSize <= UInt64(min(budget, 32_000_000))
        else { throw ReviewError("Unexpected recording in this package.") }
        var bytes = Data()
        let crc = try archive.extract(entry) { part in
          guard bytes.count + part.count <= Int(entry.uncompressedSize) else {
            throw ReviewError("Incorrect recording size.")
          }
          bytes.append(part)
        }
        guard crc == entry.checksum, DeskStore.hash(bytes) == sha else {
          throw ReviewError("This take changed. Sync for a current copy.")
        }
        budget -= bytes.count
        try Task.checkCancellation()
        try bytes.write(to: root.appendingPathComponent(sha + ".wav"), options: .atomic)
      }
      guard expected.isEmpty else { throw ReviewError("This package is missing recordings.") }
  }
}

// Keep these app-wide keys stable across upgrades, libraries and episodes.
struct TakePlaybackSettings: DynamicProperty {
  @AppStorage("review.continuous") var continuous = false
  @AppStorage("review.nextAfterChoice") var nextAfterChoice = false
}

// Work in cue order, never in the order of visible (possibly filtered) rows.
// Exact-offer drafts include missing lines. Carry only identical recordings across refreshes.
struct TakeDraft {
  static let nextStep = "Choices saved on this device. Review and submit them to production."
  let directory: URL
  let itemID: String
  let revision: Int
  let offer: AudioDeskOffer
  var draft: URL { directory.appendingPathComponent("choices-" + offer.token + ".json") }
  var savedTakes: URL {
    let scope = DeskStore.hash(Data((itemID + "/" + String(revision)).utf8))
    return directory.appendingPathComponent("auditions-" + scope + ".json")
  }
  private func choiceKey(_ line: AudioDeskOffer.Line) -> String {
    DeskStore.hash(Data([String(line.number),line.role,line.text,line.take ?? ""].joined(separator: "\u{0}").utf8))
  }
  private func read(_ url: URL) throws -> [String:String] {
    do { return try JSONDecoder().decode([String:String].self, from: Data(contentsOf: url)) }
    catch CocoaError.fileReadNoSuchFile { return [:] }
  }
  private func notesByOffer(_ saved: [String:String]) -> [String:String] {
    var notes = saved.filter { $0.key.hasPrefix("$note.") }
    if let token = saved["$offer"], let note = saved["$note"], !note.isEmpty {
      notes["$note." + token] = note
    }
    return notes
  }
  func load() throws -> (choices: [String:String], note: String, previousNotes: [String]) {
    let saved = try read(savedTakes)
    // Earlier builds kept missing-line requests in a separate, exact-offer file.
    let exact = saved["$offer"] == nil ? try read(draft) : [:]
    var choices = [String:String]()
    for line in offer.lines {
      let key = String(line.number)
      let value = (line.take != nil || saved["$offer"] == offer.token ? saved[choiceKey(line)] : nil) ?? exact[key]
      if value == "replace" || (value == "use" && line.take != nil) { choices[key] = value }
    }
    var notes = notesByOffer(saved)
    let note = notes.removeValue(forKey: "$note." + offer.token) ?? ""
    return (choices, note, notes.values.sorted())
  }
  func complete(_ choices: [String:String], generating: Bool) -> Bool {
    !offer.listen && offer.outcome == nil && choices.count == offer.lines.count &&
      offer.lines.allSatisfy { line in
        let value = choices[String(line.number)]
        return !(generating && line.take == nil) && (value == "replace" || (value == "use" && line.take != nil))
      }
  }
  func save(_ choices: [String:String], note: String) throws {
    // Keep other offers' notes locally. Only this offer's note is attached.
    var saved = notesByOffer(try read(savedTakes))
    saved.removeValue(forKey: "$note." + offer.token)
    saved["$offer"] = offer.token
    saved["$note"] = note
    for line in offer.lines { saved[choiceKey(line)] = choices[String(line.number)] }
    try JSONEncoder().encode(saved).write(to: savedTakes, options: [.atomic, .completeFileProtection])
  }
}

extension ProductionDesk {
  func takesReady(_ item: DeskItem) -> Bool {
    guard paired, doc?.requests[item.id]?.state == .waiting, let job = doc?.steps?[item.id]?.assignment,
      let offer = job.mobile, offer.outcome == nil, !offer.listen, !offer.required.isEmpty,
      pendingAudio(item) == nil else { return false }
    let local = TakeDraft(directory: root, itemID: item.id, revision: item.revision, offer: offer)
    guard let saved = try? local.load() else { return false }
    return local.complete(saved.choices, generating: job.generation != nil)
  }
}

enum TakeSequence {
  struct SectionRows: Identifiable {
    let id: Int
    var lines: [AudioDeskOffer.Line]
  }

  // Only an uninterrupted, playable run gets a shared outline. Filtering must
  // never join the two sides of a gap. Preserve the current run during a redo.
  static func sections(_ lines: [AudioDeskOffer.Line], choices: [String:String],
                       continuous: Bool, remaining: Bool, current: Set<Int>) -> [SectionRows] {
    var result: [SectionRows] = []
    var previous: Int?
    for line in lines {
      let decided = choices[String(line.number)] != nil
      if remaining && decided { previous = nil; continue }
      let canGroup = continuous && line.take != nil && (!decided || current.contains(line.number))
      if canGroup, let prior = previous, line.number == prior + 1,
         current.contains(line.number) == current.contains(prior) {
        result[result.count - 1].lines.append(line)
      } else {
        result.append(SectionRows(id: line.number, lines: [line]))
      }
      previous = canGroup ? line.number : nil
    }
    return result
  }

  static func run(_ lines: [AudioDeskOffer.Line], from start: Int, choices: [String:String], continuous: Bool) -> [Int] {
    var result = [Int]()
    for line in lines.drop(while: { $0.number != start }) {
      guard line.take != nil, line.number == start + result.count,
        result.isEmpty || choices[String(line.number)] == nil else { break }
      result.append(line.number)
      if !continuous || choices[String(start)] != nil { break }
    }
    return result
  }
  static func next(_ lines: [AudioDeskOffer.Line], after number: Int, choices: [String:String]) -> Int? {
    lines.first { $0.number > number && $0.take != nil && choices[String($0.number)] == nil }?.number
  }
  struct Group: Equatable {
    let numbers: [Int]
    let warnings: [Int]
    var unflagged: [Int] {
      let excluded = Set(warnings)
      return numbers.filter { !excluded.contains($0) }
    }
    func accept(in choices: inout [String:String], includingWarnings: Bool) -> [Int] {
      let selected = (includingWarnings ? numbers : unflagged).filter { choices[String($0)] == nil }
      for number in selected { choices[String(number)] = "use" }
      return selected
    }
  }

  static func group(_ lines: [AudioDeskOffer.Line], heard: Set<Int>, fits: Set<Int>,
                    choices: [String:String]) -> Group {
    var numbers = [Int](), warnings = [Int]()
    for line in lines where line.take != nil && heard.contains(line.number) && choices[String(line.number)] == nil {
      numbers.append(line.number)
      if line.flags > 0 || !fits.contains(line.number) { warnings.append(line.number) }
    }
    return Group(numbers: numbers, warnings: warnings)
  }
}

@MainActor
final class DeskAudition: NSObject, ObservableObject, AVAudioPlayerDelegate {
  @Published var playing = false
  @Published var position = 0.0
  @Published var duration = 0.0
  @Published var completed = Set<String>()
  // A partial replay can advance a queue, but cannot earn fresh group credit.
  let finished = PassthroughSubject<(key: String, heardInFull: Bool), Never>()
  let transport = ReviewTransport()
  @Published var issue: String?
  var player: AVAudioPlayer?
  var active: String?
  private var watch: Task<Void, Never>?
  @Published private(set) var skipped = false
  private var heardThrough = 0.0

  // Inspect a verified recording without claiming the system audio session.
  func prepare(_ key: String, url: URL) throws {
    if active == key, player?.url == url { return }
    if player != nil { stop() }
    let audio = try AVAudioPlayer(contentsOf: url)
    guard audio.duration.isFinite, audio.duration > 0 else { throw ReviewError("Empty recording.") }
    audio.delegate = self
    player = audio
    duration = audio.duration
    active = key
  }

  func seek(_ seconds: Double, key: String, url: URL) {
    do {
      if player == nil { try prepare(key, url: url) }
      if active == key { seek(seconds) }
    } catch { issue = error.localizedDescription }
  }

  // Only a contiguous listen earns credit. A seek may replay any heard
  // section, but jumping ahead leaves a gap until playback resumes there.
  func seek(_ seconds: Double) {
    guard let audio = player, seconds.isFinite, let url = audio.url, let key = active else { return }
    let resume = playing
    pause()
    if !skipped { heardThrough = max(heardThrough, position) }
    let target = min(max(0, duration - 0.01), max(0, seconds))
    skipped = target > heardThrough
    audio.currentTime = target
    position = target
    transport.pause(at: target)
    if resume { toggle(key, url: url) }
  }

  func resumeUnheard() { seek(heardThrough) }

  func stop() {
    resetPlayer()
    transport.end()
  }
  private func resetPlayer() {
    watch?.cancel()
    player?.stop()
    player = nil
    active = nil
    playing = false
    position = 0
    skipped = false
    heardThrough = 0
  }

  func toggle(_ key: String, url: URL, start: Double = 0, resuming: Bool = false) {
    issue = nil
    if active == key && playing { pause(); return }
    if active != nil && active != key { stop() }
    do {
      let session = AVAudioSession.sharedInstance()
      try transport.activate()
      guard session.outputVolume > 0 else { throw ReviewError("Turn the volume up before listening.") }
      if player == nil {
        try prepare(key, url: url)
        skipped = start != 0 && !resuming
        player?.currentTime = start
      }
      guard let audio = player, audio.play() else { throw ReviewError("Unable to play this recording.") }
      playing = true
      transport.begin(position: audio.currentTime, duration: duration) { [weak self] play in
        guard let self, self.active == key else { return }
        if play { self.toggle(key, url: url) } else { self.pause() }
      }
      watch?.cancel()
      watch = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(250))
          guard !Task.isCancelled, let self, self.playing, let audio = self.player else { return }
          if session.outputVolume == 0 {
            self.stop()
            self.issue = "Sound was muted. A complete listen with sound is required."
            return
          }
          // The completion delegate owns natural end and queue advancement.
          if !audio.isPlaying {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled, self.player === audio, self.playing, !audio.isPlaying { self.pause() }
            return
          }
          self.position = audio.currentTime
        }
      }
    } catch { stop(); issue = error.localizedDescription }
  }
  func pause() {
    watch?.cancel()
    player?.pause()
    position = player?.currentTime ?? position
    playing = false
    transport.pause(at: position)
  }
  nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    Task { @MainActor [weak self] in
      guard let self, self.player === player else { return }
      self.stop()
      self.issue = "Couldn’t finish this recording. Reopen the verified copy."
    }
  }
  nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    Task { @MainActor [weak self] in
      guard let self, self.player === player, let key = self.active else { return }
      // A delayed finish can arrive after a scrub has already resumed playback.
      guard self.playing, !player.isPlaying, self.transport.ownsSession else { return }
      if flag && self.skipped && !self.completed.contains(key) {
        self.pause()
        self.resumeUnheard()
        self.issue = "A section was skipped. Press Play to continue from the first unheard part."
      } else if flag && AVAudioSession.sharedInstance().outputVolume > 0 {
        let heardInFull = !self.skipped
        if heardInFull { self.completed.insert(key) }
        self.resetPlayer()
        // Subscribers can start the next verified take synchronously. Keep
        // ownership until they finish so another app cannot resume between cues.
        self.finished.send((key, heardInFull))
        if self.player == nil { self.transport.end() }
      } else { self.stop() }
    }
  }
}

struct AuditionTimeline: View {
  @ObservedObject var player: DeskAudition
  let key: String
  let url: URL
  var markers: [Double] = []
  var body: some View {
    VStack(alignment: .leading) {
      ReviewTimelineControls(url: url, position: player.position, duration: player.duration,
        playing: player.playing, markers: markers, toggle: { player.toggle(key, url: url) },
        seek: { player.seek($0, key: key, url: url) })
      if player.skipped && !player.completed.contains(key) {
        Button("Return to first unheard part", systemImage: "arrow.uturn.backward") { player.resumeUnheard() }
      }
    }
  }
}

private struct DeskAudioRoom: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  let offer: AudioDeskOffer
  let directory: URL
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @StateObject private var player = DeskAudition()
  @StateObject private var privateStage = DeskStage()
  @State private var editingMoment: Int?
  @State private var picker: ReviewFilePicker.Mode?
  @State private var reconnect = false
  @StateObject private var opening = EpisodeOpening()
  @State private var started = false
  @State private var ready = false
  @State private var questions = false
  @State private var firstTime = false
  @State private var episodeConfirmed = false
  @State private var episodeIssue = ""
  @State private var customID = false
  @State private var productionToolsOpen = false
  @State private var performanceHistoryOpen = false
  @State private var savedNote: DeskEvent?
  private let episodeClock = Timer.publish(every: 0.15, on: .main, in: .common).autoconnect()
  @State private var drafts = [ListenDraft.Saved]()
  @State private var listen: ListenDraft
  @State private var draftProblem: String?
  @State private var listenerWriteFailed = false
  @State private var saveFailed = false
  @State private var resumed = false
  @FocusState private var answering: Bool
  @State private var choices = [String: String]()
  @State private var reason = ""
  @State private var previousNotes = [String]()
  @State private var unsavedChoices = false
  @State private var confirm = false
  @State private var onlyOpen = false
  private var playback = TakePlaybackSettings()
  private var continuous: Bool { playback.continuous }
  private var nextAfterChoice: Bool { playback.nextAfterChoice }
  @State private var sequence = [Int]()
  @State private var heardInRun = Set<Int>()
  @State private var following: Int?
  @State private var undoGroup = [Int]()
  @State private var reviewGroup: TakeSequence.Group?

  let flag: (PerformanceMark) -> Void

  init(desk: ProductionDesk, item: DeskItem, offer: AudioDeskOffer, directory: URL,
       flag: @escaping (PerformanceMark) -> Void) {
    self.flag = flag
    self.desk = desk
    self.item = item
    self.offer = offer
    self.directory = directory
    _listen = State(initialValue: ListenDraft(binding: ListenDraft.key(item, offer)))
  }

  private var local: TakeDraft { TakeDraft(directory: directory, itemID: item.id, revision: item.revision, offer: offer) }
  private var canSubmit: Bool { !desk.scriptHeld(item) && local.complete(choices, generating: hasPlan) && desk.pendingAudio(item) == nil }
  private func file(_ sha: String) -> URL { directory.appendingPathComponent(sha + ".wav") }
  private func nonempty(_ text: String?) -> Bool { !(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  private func clock(_ secs: Double) -> String { String(format: "%d:%02d", Int(secs)/60, Int(secs)%60) }

  var body: some View {
    NavigationStack {
      ScrollViewReader { proxy in
      List {
        if !ready {
          openingControls
        } else if let draftProblem {
          Text(draftProblem)
          Button("Retry saved draft") { verify(nil) }
        } else if !offer.listen {
          recordingList
        } else if desk.listenStatus(item, offer: offer) != nil {
          Section {
            Label(desk.listenStatus(item, offer: offer) ?? "Submitted on this device", systemImage: "checkmark.circle")
            Text("Please return the device to its owner.")
          }
        } else { episodePlayer }
      }
      .onChange(of: listen.page) { _, _ in proxy.scrollTo("listen-question", anchor: .top) }
      .task(id: ready && draftProblem == nil) {
        guard ready, offer.listen, draftProblem == nil else { return }
        await privateStage.install([file(offer.sha256)], kind: "audio")
        if resumed && listen.position > 0 { privateStage.seek(listen.position) }
      }
      .onReceive(episodeClock) { _ in
        guard offer.listen, ready, privateStage.playing else { return }
        privateStage.tick()
        if abs(privateStage.time - listen.position) >= 3 { checkpointListen() }
      }
      .onChange(of: privateStage.time) { _, _ in
        if offer.listen && !privateStage.playing { checkpointListen() }
      }
      .onChange(of: following) { _, number in
        if let number { proxy.scrollTo(number, anchor: .center) }
      }
      .onReceive(player.finished) { end in
        if !offer.listen { finishTake(end.key, heardInFull: end.heardInFull) }
      }
      .safeAreaInset(edge: .bottom) {
        if ready && draftProblem == nil && !offer.listen && !playable.isEmpty {
          VStack(spacing: 0) {
            playbackBar
            if canSubmit {
              Button("Review and submit choices") { player.stop(); confirm = true }
                .buttonStyle(.borderedProminent).padding(8).frame(maxWidth: .infinity).background(.regularMaterial)
            }
          }
        }
      }
      }
      .navigationTitle(offer.listen ? "Listen" : "Recordings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if showsSync { DeskSyncToolbar(desk: desk) }
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") {
            if unsavedChoices && !saveChoices() { return }
            if listenerWriteFailed {
              player.issue = "Retry saving listener details or discard the unsaved changes before closing."
              return
            }
            opening.cancel()
            pauseFirstListen()
            if ready && offer.listen && draftProblem == nil && !saveListen() { player.issue = "Couldn’t save. Keep this screen open and retry."; return }
            player.stop()
            dismiss()
          }
        }
      }
    }
    .interactiveDismissDisabled()
    .sheet(item: $picker) { mode in
      ReviewFilePicker(mode: mode, library: desk.doc?.id) { url in
        picker = nil
        if let url { verify(url, mode: mode) }
      }
    }
    .onAppear {
      if !started && !desk.importingAudio { verify(nil) }
    }
    .onChange(of: desk.importingAudio) { _, active in
      if active { opening.cancel() }
      else if !ready { verify(nil) }
    }
    .alert("Audio review", isPresented: .constant(player.issue != nil)) {
      if unsavedChoices {
        Button("Discard unsaved edits and close", role: .destructive) {
          player.issue = nil
          player.stop()
          dismiss()
        }
      }
      Button("OK") { player.issue = nil }
    } message: { Text(player.issue ?? "") }
    .confirmationDialog("Include takes with warnings?", isPresented: Binding(
      get: { reviewGroup != nil }, set: { if !$0 { reviewGroup = nil } }
    ), titleVisibility: .visible, presenting: reviewGroup) { group in
      Button("Accept all \(group.numbers.count), including warnings") {
        accept(group, includingWarnings: true)
      }
      if !group.unflagged.isEmpty {
        Button("Accept \(group.unflagged.count) without warnings") {
          accept(group, includingWarnings: false)
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { group in
      Text("Check sound or timing on cues " + group.warnings.map(String.init).joined(separator: ", ")
        + ". Requests for new readings stay unchanged.")
    }
    .confirmationDialog("Submit recording choices for this edition?", isPresented: $confirm) {
      Button("Submit choices") { sendChoices() }
    } message: {
      let selected = choices.values.filter { $0 == "use" }.count
      Text("\(selected) selected · \(choices.count - selected) new readings requested. \(selected > 0 ? "I listened to the selected takes. " : "")Send to production for validation. No credits spent.\(nonempty(reason) ? "\nNote included · " + reason : "")")
    }
    .onChange(of: phase) { _, phase in
      if phase != .active { privateStage.leaveForeground() }
      checkpointListen()
    }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
      checkpointListen()
    }
    .onChange(of: assignmentCurrent) { _, valid in
      if !valid {
        firstTime = false
        pauseFirstListen()
        opening.cancel()
        player.stop()
        if ready && offer.listen && draftProblem == nil && (listenerWriteFailed || !saveListen()) {
          player.issue = "The assignment changed. Keep this screen open until your draft is saved."
          return
        }
        if unsavedChoices && !saveChoices() { return }
        dismiss()
      }
    }
    .onDisappear { opening.cancel(); player.stop(); privateStage.close() }
  }

  // Returning to notes or restoring a listener's draft must not reveal editor feedback.
  private func setQuestions(_ enabled: Bool) {
    productionToolsOpen = false
    performanceHistoryOpen = false
    questions = enabled
  }

  // During a blind listen, keep the editor’s feedback state private.
  private var showsSync: Bool {
    guard ready, draftProblem == nil else { return false }
    if offer.listen {
      if desk.listenStatus(item, offer: offer) != nil {
        return desk.pendingAudio(item) != nil || offer.outcome == "held"
      }
      guard !questions, offer.outcome == nil, productionToolsOpen, performanceHistoryOpen else { return false }
    }
    return !desk.performanceNotes(item, offer.token).isEmpty
  }

  private var assignmentCurrent: Bool {
    guard desk.doc?.id == directory.lastPathComponent,
      let live = desk.doc?.steps?[item.id]?.assignment?.mobile else { return false }
    return live.token == offer.token && live.sha256 == offer.sha256 && live.outcome == offer.outcome
  }

  @ViewBuilder private var openingControls: some View {
    if desk.importingAudio { ProgressView("Saving review audio…") }
    else {
      Section {
        if opening.loading {
          if opening.total > 0 {
            let done = Double(opening.received) / 1_000_000
            let size = Double(opening.total) / 1_000_000
            VStack(alignment: .leading, spacing: 8) {
              Text(opening.label)
              ProgressView(value: done, total: size).progressViewStyle(.linear)
              Text(String(format: "%.1f of %.1f MB · %d%%", done, size, Int(100 * done / size)))
                .font(.subheadline).monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            Text("You can lock the screen or switch apps. Closing this player cancels the download.").font(.footnote)
          } else { ProgressView(opening.label) }
          Button("Cancel download", role: .cancel) { opening.cancel() }
        } else {
          if let message = opening.problem { Text(message).foregroundStyle(.orange) }
          Button(desk.usesDrive ? "Retry Google Drive" : "Try again", systemImage: "arrow.clockwise") {
            verify(nil)
          }
        }
      }
      Section("Import just this episode") {
        Text(offer.filename).font(.footnote.monospaced()).textSelection(.enabled)
        Button("Choose review audio", systemImage: "waveform") {
          opening.cancel()
          picker = .individual
        }
      }
      Section("Other ways to open audio") {
        Button("Import all review audio", systemImage: "archivebox") {
          opening.cancel()
          picker = .libraryAudio
        }
        Text("Choose Review Audio.zip from Files.").font(.footnote)
        if let message = desk.audioImportMessage { Text(message).font(.footnote) }
        if !desk.usesDrive {
          Button("Connect review folder", systemImage: "folder") {
            opening.cancel()
            picker = .folder
          }
          if reconnect { Text("Reconnect if the folder has moved.").font(.footnote) }
        }
      }
    }
  }

  private func verify(_ input: URL?, mode: ReviewFilePicker.Mode = .folder) {
    started = true
    ready = false
    let current = offer, dir = directory, library = directory.lastPathComponent
    reconnect = ReviewLibraryFolder.saved(library) != nil || UserDefaults.standard.data(forKey: "audio." + library) != nil
    let active: @MainActor @Sendable () -> Bool = { [weak desk, id = item.id] in
      guard desk?.doc?.id == library, let live = desk?.doc?.steps?[id]?.assignment?.mobile else { return false }
      return live.token == current.token && live.sha256 == current.sha256
    }
    opening.start { report in
      if input == nil {
        if (try? ReviewAudioFiles.cached(current, root: dir)) != nil { return }
        try Task.checkCancellation()
        if DriveLibrary.active(library) {
          try await DriveLibrary.load(library).audio(current, root: dir, current: active, report: report)
          return
        }
      }
      await report(.files)
      try ReviewAudioFiles.open(current, library: library, root: dir, selected: input, mode: mode)
    } ready: {
      guard active() else { player.issue = "This assignment changed. Close and sync for the latest audio."; return }
      if current.listen {
        do {
          let key = ListenDraft.key(item, current)
          drafts = try ListenDraft.saved(dir, key)
          resetConfirmation()
          customID = false
          setQuestions(false)
          listen = ListenDraft(binding: key, slot: drafts.isEmpty ? nil : UUID())
          resumed = false
          draftProblem = nil
        } catch { draftProblem = "Saved answers couldn’t be opened. Unlock the device and reopen this review. Your draft was kept." }
      }
      if !current.listen {
        do {
          let saved = try local.load()
          choices = saved.choices
          reason = saved.note
          previousNotes = saved.previousNotes
          draftProblem = nil
        } catch { draftProblem = "Couldn’t open the saved choices. Unlock the device and retry. Your draft was kept." }
      }
      ready = true
    }
  }

  private func markPerformance(_ cue: Int) {
    if cue == 0 { pauseFirstListen() }
    let now = cue == 0 ? privateStage.time : player.active == String(cue) ? (player.player?.currentTime ?? player.position) : 0
    player.pause()
    player.transport.end()
    let limit = cue == 0 ? (offer.frames * 1000 - 1) / max(1, offer.fps) : 86_400_000
    flag(PerformanceMark(offer: offer.token, cue: cue, ms: min(limit, max(0, Int(now * 1000)))))
  }

  private func saveNote() {
    do {
      let rows = (listen.moments ?? []).map { row in
        timecode(Double(row.frame) / Double(offer.fps)) + " · " + row.text
      }
      let text = ([listen.note ?? ""] + rows).filter { nonempty($0) }.joined(separator: "\n")
      try desk.saveListeningNote(item, offer: offer, text: text, firstTime: firstTime)
      savedNote = desk.notes.first
      listen.note = nil
      listen.moments = nil
      editingMoment = nil
      firstTime = false
      saveListen()
    } catch { player.issue = error.localizedDescription }
  }

  @ViewBuilder private var episodePlayer: some View {
    Section {
      DeskStageView(stage: privateStage, item: item, files: [file(offer.sha256)], episode: true,
        markers: (listen.moments ?? []).map { Double($0.frame) / Double(max(1, offer.fps)) })
    }
    if saveFailed {
      Text("Couldn’t save this draft. Keep this screen open and try again.").foregroundStyle(.orange)
      Button("Retry save") { saveListen() }
    }
    if !resumed && !drafts.isEmpty && !listen.hasWriting && !questions && savedNote == nil {
      Section {
        Menu("Resume my saved notes") {
          ForEach(drafts) { draft in
            Button(draft.modified.formatted(date: .abbreviated, time: .standard)) {
              do {
                guard FileManager.default.fileExists(atPath: ListenDraft.file(directory, listen.binding, slot: draft.slot).path)
                else { throw ReviewError("This draft is unavailable.") }
                resetConfirmation()
                customID = false
                listen = try ListenDraft.load(directory, listen.binding, slot: draft.slot)
                resumed = true
                firstTime = false
                privateStage.seek(listen.position)
                setQuestions(!listen.answers.isEmpty)
              } catch { player.issue = "Unlock this device to open the saved draft." }
            }
          }
        }
        Text("Only open your own draft. New notes start blank.").font(.footnote)
      }
    }
    if questions {
      storyQuestions
    } else if shortReview {
      episodeForm
    } else if offer.outcome == nil {
      Section("Notes") {
        TextField("What did you notice?", text: Binding(get: { listen.note ?? "" }, set: {
          listen.note = $0
          saveListen()
        }), axis: .vertical).lineLimit(2...6)
        momentEditor
        Button {
          firstTime.toggle()
        } label: {
          Label("I’m an independent listener hearing this mix for the first time.",
                systemImage: firstTime ? "checkmark.square.fill" : "square")
            .foregroundStyle(.primary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }.buttonStyle(.borderless).accessibilityValue(firstTime ? "Checked" : "Unchecked")
        Button(firstTime ? "Save first listen" : "Save notes") { saveNote() }
          .buttonStyle(.borderedProminent)
          .disabled(!momentsFinished || !(firstTime || nonempty(listen.note) || !(listen.moments ?? []).isEmpty))
        if let savedNote {
          Label(savedNote.anchor["firstTime"] == "independent-first-listen" ? "First listen saved" : "Notes saved", systemImage: "checkmark.circle")
          Text(desk.transferStatus(savedNote)).font(.footnote)
        }
      }
    }
    if !questions {
      Section {
        Button(shortReview ? "Use detailed review" : "Answer story questions", systemImage: "text.bubble") {
          privateStage.pause()
          firstTime = false
          episodeConfirmed = false
          setQuestions(true)
        }.disabled((!shortReview && nonempty(listen.note)) || !momentsFinished)
        if !shortReview && nonempty(listen.note) { Text("Save your notes before starting the story review.").font(.footnote) }
        if offer.outcome == nil {
          DisclosureGroup("Production tools", isExpanded: $productionToolsOpen) {
            if shortReview {
              Button("Send notes only") { saveNote() }
                .disabled(!momentsFinished || !(nonempty(listen.note) || !(listen.moments ?? []).isEmpty))
              Text("Sends feedback and leaves the episode review open.").font(.footnote)
              if let savedNote { Text(desk.transferStatus(savedNote)).font(.footnote) }
            }
            Text("For the editor. Return the device before opening production feedback.").font(.footnote)
            Button("Flag this moment", systemImage: "flag") { markPerformance(0) }
            DisclosureGroup("Production feedback", isExpanded: $performanceHistoryOpen) { performanceHistory }
          }.onChange(of: productionToolsOpen) { _, open in
            if !open { performanceHistoryOpen = false }
          }
        }
      }
    }
  }

  private var shortReview: Bool {
    offer.outcome == nil && desk.doc?.steps?[item.id]?.assignment?.episodeReview == "episode-v1"
  }
  private var episodeTitles: [String] {
    let factual = offer.questions["distinction"] != nil
    let children = offer.questions["child_experience"] != nil || offer.questions["understanding"] != nil
    return [factual ? "Was the account easy to follow?" : "Was the story easy to follow?",
      "Did you enjoy the episode?", "How were the voices and sound?",
      children ? "Was it appropriate for children?" : factual ?
        "Was it clear what was documented and what was reconstructed?" : "Was it appropriate for the audience?",
      "Would you move forward?"]
  }
  private let episodeLabels = [
    ["Yes, completely", "Mostly", "Hard to follow"], ["Loved it", "Liked it", "It was okay", "Not for me"],
    ["Great", "Could improve", "Distracting or unclear"], ["Yes", "I have concerns", "No"],
    ["Yes, as is", "With minor changes", "Needs another revision"]
  ]
  private func episodeAnswer(_ index: Int) -> Binding<String> {
    let key = EpisodeResponse.keys[index]
    return Binding(get: { listen.ratings?[key] ?? "" }, set: { value in
      var answers = listen.ratings ?? [:]
      answers[key] = value.isEmpty ? nil : value
      listen.ratings = answers.isEmpty ? nil : answers
      saveListen()
    })
  }
  private var reviewerID: Binding<String> {
    Binding(get: { listen.reviewerID ?? "" }, set: { listen.reviewerID = $0; saveListen() })
  }
  @ViewBuilder private var episodeForm: some View {
    Section("Episode review") {
      ForEach(EpisodeResponse.keys.indices, id: \.self) { i in
        VStack(alignment: .leading, spacing: 6) {
          Text(episodeTitles[i]).font(.headline)
          Picker(episodeTitles[i], selection: episodeAnswer(i)) {
            Text("Choose an answer").tag("")
            ForEach(EpisodeResponse.options[i].indices, id: \.self) { j in
              Text(episodeLabels[i][j]).tag(EpisodeResponse.options[i][j])
            }
          }.labelsHidden().pickerStyle(.menu).accessibilityLabel(episodeTitles[i])
        }
      }
    }
    Section("Additional feedback · Optional") {
      Text("Anything confusing, inappropriate, frightening, boring or hard to hear? What did you love or want to change?")
      TextField("Type or dictate feedback", text: Binding(get: { listen.note ?? "" }, set: {
        listen.note = $0
        saveListen()
      }), axis: .vertical).lineLimit(2...6)
      momentEditor
    }
    Section {
      if customID || (nonempty(listen.reviewerID) && !Self.reviewerCodes.contains(reviewerID.wrappedValue)) {
        TextField("Your reviewer ID", text: reviewerID).autocorrectionDisabled()
      } else {
        Picker("Your reviewer ID", selection: reviewerID) {
          Text("Choose").tag("")
          ForEach(Self.reviewerCodes, id: \.self) { Text($0).tag($0) }
        }
        Button("Enter an existing ID") { customID = true; reviewerID.wrappedValue = "" }
      }
      Text("Heard an earlier mix? Use the same ID and mention what improved or still needs work. New listeners should choose an unused ID with the editor.").font(.footnote)
      Toggle("This is my ID. I heard this entire mix for the first time from sound alone, without a briefing or production role.", isOn: $episodeConfirmed)
      if !episodeIssue.isEmpty { Text(episodeIssue).foregroundStyle(.orange) }
      if listen.ratings?.count != 5 {
        Text("Choose all five answers to submit.").font(.footnote)
      }
      if !saveFailed && listen.hasWriting {
        Label("Draft saved on this device · not submitted", systemImage: "bookmark").font(.footnote)
      }
      Button("Submit review") {
        privateStage.pause()
        guard saveListen() else { return }
        do {
          try desk.submitEpisode(item, offer: offer, draft: listen, confirmed: episodeConfirmed)
          // The signed return is queued. Hide this listener’s answers.
          resetConfirmation()
          listen = ListenDraft(binding: listen.binding, slot: UUID())
        } catch { episodeIssue = error.localizedDescription }
      }.buttonStyle(.borderedProminent)
        .disabled(!episodeConfirmed || !momentsFinished || saveFailed || !nonempty(listen.reviewerID)
          || !EpisodeResponse.keys.allSatisfy { nonempty(listen.ratings?[$0]) })
    }
    .onChange(of: listen.slot) { _, _ in resetConfirmation() }
    .onChange(of: listen.binding) { _, _ in resetConfirmation() }
    .onChange(of: listen.ratings) { _, _ in resetConfirmation() }
    .onChange(of: listen.note) { _, _ in resetConfirmation() }
    .onChange(of: listen.moments) { _, _ in resetConfirmation() }
    .onChange(of: listen.reviewerID) { _, _ in resetConfirmation() }
  }
  private func resetConfirmation() { episodeConfirmed = false; episodeIssue = "" }
  private static let reviewerCodes = ["Ash", "Birch", "Cedar", "Elm", "Fir", "Hazel", "Maple", "Oak", "Pine", "Willow"]

  @ViewBuilder private var performanceHistory: some View {
    let saved = desk.performanceNotes(item, offer.token)
    if desk.scriptHeld(item) {
      Label(desk.doc?.steps?[item.id]?.assignment?.scriptHold == true ?
            "Script revision requested · Recording orders paused" : "Script revision saved · Sync to confirm hold",
            systemImage: "pause.circle").foregroundStyle(.orange)
    }
    if !saved.isEmpty {
      Section("Feedback on this device") {
        ForEach(saved) { event in
          VStack(alignment: .leading) {
            Text(event.text)
            if !event.attachments.isEmpty { Label("Voice attached", systemImage: "mic").font(.caption) }
            Text(desk.transferStatus(event)).font(.caption).foregroundStyle(.secondary)
          }
        }
      }
    }
  }

  private func checkpointListen() {
    guard ready, offer.listen, draftProblem == nil, desk.listenStatus(item, offer: offer) == nil else { return }
    if privateStage.duration > 0 {
      privateStage.tick()
      listen.position = privateStage.time
    }
    if UIApplication.shared.isProtectedDataAvailable { saveListen() }
  }
  private func pauseFirstListen() {
    guard offer.listen, privateStage.duration > 0 else { return }
    privateStage.close()
    listen.position = privateStage.time
  }
  private var momentsFinished: Bool {
    (listen.moments ?? []).allSatisfy {
      !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.text.utf8.count <= 1000
    }
  }
  @ViewBuilder private var momentEditor: some View {
    if (listen.moments?.count ?? 0) < 32 {
      Button("Note at this moment", systemImage: "plus.bubble") {
        pauseFirstListen()
        let time = privateStage.time
        guard time.isFinite else { return }
        let frame = max(0, min(offer.frames - 1, Int(time * Double(offer.fps))))
        var rows = listen.moments ?? []
        rows.append(.init(frame: frame, text: ""))
        listen.moments = rows
        editingMoment = rows.count - 1
        saveListen()
      }.disabled(privateStage.duration <= 0)
    }
    ForEach(Array((listen.moments ?? []).indices), id: \.self) { index in
      if let rows = listen.moments, rows.indices.contains(index) {
        let row = rows[index]
        Button {
          editingMoment = editingMoment == index ? nil : index
        } label: {
          Label(clock(Double(row.frame) / Double(offer.fps)) + " · " +
                (row.text.isEmpty ? "Add a note" : row.text), systemImage: "bookmark")
            .lineLimit(2)
        }
        if editingMoment == index || row.text.isEmpty || row.text.utf8.count > 1000 {
          TextField("What did you notice?", text: Binding(get: {
            guard let rows = listen.moments, rows.indices.contains(index) else { return "" }
            return rows[index].text
          }, set: { value in
            guard listen.moments?.indices.contains(index) == true else { return }
            listen.moments?[index].text = value
            saveListen()
          }), axis: .vertical).lineLimit(1...5)
          if row.text.utf8.count > 1000 { Text("Shorten this note before submitting.").foregroundStyle(.orange) }
          Button("Remove note", role: .destructive) {
            editingMoment = nil
            listen.moments?.remove(at: index)
            saveListen()
          }.buttonStyle(.borderless)
        }
      }
    }.buttonStyle(.borderless)
  }
  @discardableResult private func saveListen() -> Bool {
    guard offer.listen, draftProblem == nil else { return false }
    if !resumed && !listen.hasWriting && listen.position == 0 &&
        !FileManager.default.fileExists(atPath: ListenDraft.file(directory, listen.binding, slot: listen.slot).path) { return true }
    guard UIApplication.shared.isProtectedDataAvailable else { saveFailed = true; return false }
    do {
      try listen.persist(directory)
      saveFailed = false
      return true
    } catch { saveFailed = true; return false }
  }
  private var prompts: [(String, String)] {
    var pages = [("retelling", "What happened, and what changed by the end?"),
                 ("heard", "Which moment helped you follow the story or left you confused? What happened there?")]
    for key in offer.questions.keys.sorted() {
      if let prompt = offer.questions[key] { pages.append((key, prompt)) }
    }
    pages.append(("score", "How easy was it to follow on the first listen?"))
    pages.append(("correction", "What would you change, if anything?"))
    return pages
  }
  private func answer(_ key: String) -> Binding<String> {
    Binding(get: { listen.answers[key] ?? "" }, set: { value in
      listen.answers[key] = value
      saveListen()
    })
  }
  private func go(_ page: Int) {
    answering = false
    player.stop()
    listen.page = page
    saveListen()
  }
  @ViewBuilder private var storyQuestions: some View {
      Button(shortReview ? "Back to short review" : "Back to notes") { setQuestions(false) }.disabled(listenerWriteFailed)
      if shortReview && (nonempty(listen.note) || listen.ratings != nil) {
        Text("Your short review stays in its draft. Only detailed answers and timed notes will be submitted.").font(.footnote)
      }
      let pages = prompts
      let index = min(listen.page, pages.count)
      Section {
        Text(index < pages.count ? "Question \(index + 1) of \(pages.count)" : "Ready to submit")
          .font(.subheadline).foregroundStyle(.secondary).id("listen-question")
        if index < pages.count {
          let (key, title) = pages[index]
          Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
          if key == "score" {
            Picker("Clarity", selection: answer(key)) {
              Text("Clear the first time").tag("3")
              Text("One small gap").tag("2")
              Text("Several gaps").tag("1")
              Text("Lost the story").tag("0")
              Text("Unsure").tag("?")
            }.pickerStyle(.inline).labelsHidden()
          } else {
            Text(key == "correction" ? "Optional. Type or use the keyboard microphone." :
              "Type or use the keyboard microphone to dictate.").font(.footnote).foregroundStyle(.secondary)
            TextField("Your answer", text: answer(key), axis: .vertical)
              .lineLimit(3...12).focused($answering).textFieldStyle(.roundedBorder)
            if key == "correction" { moment }
          }
        } else {
          if !(listen.moments ?? []).isEmpty { momentEditor.disabled(listenerWriteFailed) }
          if (!saveFailed || listenerWriteFailed), let fields = try? listen.payload(item, offer, forConfirmation: true), momentsFinished {
            ListenerConfirmation(desk: desk, item: item, offer: offer, answers: fields, original: "fresh", slot: listen.slot,
              reportSaveFailure: { listenerWriteFailed = $0 })
          } else { Text("Complete the answers and timed notes first.") }
        }
        HStack {
          Button("Previous") { go(index - 1) }.disabled(index == 0 || listenerWriteFailed)
          Spacer()
          if index < pages.count {
            Button("Next") { go(index + 1) }
              .disabled(pages[index].0 != "correction" && !nonempty(listen.answers[pages[index].0]))
          }
        }.buttonStyle(.bordered)
        if !saveFailed && !listenerWriteFailed { Label("Draft saved on this device · not submitted", systemImage: "bookmark").font(.footnote) }
      }
  }
  @ViewBuilder private var moment: some View {
    DisclosureGroup("Mark a moment (optional)") {
      let frame = Double(listen.answers["frame"] ?? "0") ?? 0
      Text(clock(frame / Double(offer.fps))).monospacedDigit()
      Slider(value: Binding(get: { frame }, set: { v in
        listen.answers["frame"] = String(Int(v))
        saveListen()
      }), in: 0...Double(offer.frames - 1), step: 1)
        .accessibilityLabel("Marked moment").accessibilityValue(clock(frame / Double(offer.fps)))
      Button("Replay from here") {
        privateStage.moveEpisode(to: frame / Double(offer.fps), resume: true)
      }
      if listen.answers["frame"] != nil {
        Button("Clear marker") { listen.answers.removeValue(forKey: "frame"); saveListen() }
      }
    }.buttonStyle(.borderless)
  }

  private var group: TakeSequence.Group {
    let cues = desk.doc?.steps?[item.id]?.assignment?.cues ?? []
    return TakeSequence.group(offer.lines, heard: heardInRun,
      fits: Set(cues.filter { $0.state == .fits }.map(\.number)), choices: choices)
  }
  private func accept(_ snapshot: TakeSequence.Group, includingWarnings: Bool) {
    guard player.active == nil, sequence.isEmpty, group == snapshot, !snapshot.numbers.isEmpty,
      desk.doc?.steps?[item.id]?.assignment?.mobile?.token == offer.token else { return }
    let prior = choices
    let saved = snapshot.accept(in: &choices, includingWarnings: includingWarnings)
    guard !saved.isEmpty else { return }
    guard saveChoices() else { choices = prior; return }
    undoGroup = saved
    let last = heardInRun.max() ?? 0
    heardInRun.removeAll()
    if !includingWarnings, let warning = snapshot.warnings.first {
      following = warning
    } else if nextAfterChoice { advance(after: last) }
  }
  private func playTake(_ number: Int, continuing: Bool = false) {
    guard continuing || phase == .active, let take = offer.lines.first(where: { $0.number == number })?.take else { return }
    following = number
    player.toggle(String(number), url: file(take))
  }
  private func begin(_ number: Int) {
    if player.active == String(number) { playTake(number); return }
    player.stop()
    sequence = TakeSequence.run(offer.lines, from: number, choices: choices, continuous: continuous)
    heardInRun.removeAll()
    if let first = sequence.first { playTake(first) }
  }
  private func finishTake(_ key: String, heardInFull: Bool) {
    guard !offer.listen, let n = sequence.first, key == String(n), player.active == nil else { return }
    if heardInFull { heardInRun.insert(n) }
    sequence.removeFirst()
    while let next = sequence.first, choices[String(next)] != nil { sequence.removeFirst() }
    if continuous, let next = sequence.first { playTake(next, continuing: true) }
    else { sequence.removeAll() }
  }
  private func advance(after number: Int) {
    if let next = TakeSequence.next(offer.lines, after: number, choices: choices) { begin(next) }
  }
  private func choose(_ number: Int, _ value: String) {
    let key = String(number)
    let prior = choices
    choices[key] = choices[key] == value ? nil : value
    guard saveChoices() else { choices = prior; return }
    undoGroup.removeAll { $0 == number }
    guard choices[key] != nil else { return }
    if player.active == key {
      player.stop()
      if continuous && sequence.first == number {
        sequence.removeFirst()
        if let next = sequence.first { playTake(next); return }
      }
      sequence.removeAll()
    }
    if nextAfterChoice && player.active == nil && (!continuous || group.numbers.isEmpty) { advance(after: number) }
  }
  @ViewBuilder private var playbackBar: some View {
    if player.active != nil || !undoGroup.isEmpty || heardInRun.count > 1 ||
        (continuous && (!heardInRun.isEmpty || TakeSequence.next(offer.lines, after: following ?? 0, choices: choices) != nil)) {
      VStack(spacing: 6) {
        if let key = player.active, let number = Int(key) {
          HStack {
            Button("Flag", systemImage: "flag") { markPerformance(number) }
            Text("Cue " + key).monospacedDigit()
            Spacer()
            Button("Stop") { player.stop(); sequence.removeAll() }
          }
          if let source = player.player?.url {
            AuditionTimeline(player: player, key: key, url: source)
          }
        }
        if player.active == nil && sequence.isEmpty && (continuous || heardInRun.count > 1) && !heardInRun.isEmpty {
          let finished = group
          if !finished.numbers.isEmpty {
            VStack(spacing: 6) {
              Text("Group finished · \(heardInRun.count) heard").font(.subheadline.bold())
              if !finished.warnings.isEmpty {
                Label("\(finished.warnings.count) with sound or timing warnings",
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
              }
              Button {
                if finished.warnings.isEmpty { accept(finished, includingWarnings: false) }
                else { reviewGroup = finished }
              } label: {
                Label("Accept all (\(finished.numbers.count))", systemImage: "checkmark.circle.fill")
                  .frame(maxWidth: .infinity)
              }.buttonStyle(.borderedProminent).controlSize(.large)
                .accessibilityIdentifier("accept-heard-group")
                .accessibilityHint("Saves only fully heard, undecided takes in this group. Keeps redo requests.")
            }
          }
        }
        HStack {
          if !undoGroup.isEmpty {
            Button("Undo group") {
              let prior = choices
              for n in undoGroup { choices.removeValue(forKey: String(n)) }
              guard saveChoices() else { choices = prior; return }
              undoGroup.removeAll()
            }
          }
          if player.active == nil && continuous,
            let next = TakeSequence.next(offer.lines, after: following ?? 0, choices: choices) {
            Button("Play from \(next)") { begin(next) }.buttonStyle(.bordered)
          }
        }
      }.padding(.horizontal).padding(.vertical, 8).background(.regularMaterial)
    }
  }
  @discardableResult private func saveChoices() -> Bool {
    do {
      try local.save(choices, note: reason)
      unsavedChoices = false
      desk.objectWillChange.send()
      return true
    } catch {
      unsavedChoices = true
      player.issue = "Couldn’t save changes. Close retries the save. Discard keeps your last saved draft."
      return false
    }
  }
  private func sendChoices() {
    guard canSubmit else { player.issue = "Reopen the current recording choices before submitting."; return }
    var result = choices
    if nonempty(reason) { result["reason"] = reason }
    result["confirmed"] = "listened-to-selected"
    do {
      try desk.returnAudio(item, offer: offer, fields: result)
      try? FileManager.default.removeItem(at: local.draft)
      try? FileManager.default.removeItem(at: local.savedTakes)
      dismiss()
    } catch { player.issue = error.localizedDescription }
  }
  private var hasPlan: Bool { desk.doc?.steps?[item.id]?.assignment?.generation != nil }
  private var playable: [AudioDeskOffer.Line] { offer.lines.filter { $0.take != nil } }
  @ViewBuilder private var recordingList: some View {
    performanceHistory
    if !previousNotes.isEmpty {
      DisclosureGroup("Notes on earlier recordings") {
        Text("Saved on this device. These notes won’t be sent with your current choices.").font(.footnote)
        ForEach(previousNotes.indices, id: \.self) { i in
          Text(verbatim: previousNotes[i]).textSelection(.enabled)
        }
      }
    }
    if playable.isEmpty {
      Section("No recordings to review") {
        Text("Production needs to prepare \(offer.lines.count) readings. You can request them all at once. No credits will be spent.")
        Button("Request all readings") {
          for line in offer.lines { choices[String(line.number)] = "replace" }
          reason = "Prepare recordings for review"
          confirm = true
        }
      }
      ForEach(offer.lines) { line in Section("Cue \(line.number) · \(line.role)") { Text(line.text) } }
    } else {
    let waiting = hasPlan && playable.count < offer.lines.count
    let rows = waiting ? playable : offer.lines

    Section("Choices · \(choices.count) of \(rows.count)") {
      if canSubmit {
        Label("All choices made", systemImage: "checkmark.circle")
        Text("Submit to send your choices to production.").font(.subheadline)
        if onlyOpen { Button("Show all takes") { onlyOpen = false } }
      }
      Toggle("Play consecutive takes", isOn: playback.$continuous)
        .onChange(of: continuous) { _, enabled in
          if !enabled { sequence = Array(sequence.prefix(1)) }
        }
      Toggle("Play next after choosing", isOn: playback.$nextAfterChoice)
      if continuous {
        Text("Playback stops at a gap or saved choice. Tap Accept all when the group finishes. New reading requests stay unchanged.").font(.footnote)
      }
      Text("Choices stay here until submission. Requesting a new reading spends no credits.").font(.footnote)
      Toggle("Show remaining only", isOn: $onlyOpen)
      if waiting {
        if !desk.restricted(item, "generation"), let plan = desk.doc?.steps?[item.id]?.assignment?.generation, let recovery = plan.recovery {
          RecoveryPanel(desk: desk, item: item, plan: plan, recovery: recovery)
        }
        if choices.count == rows.count {
          Label("All available choices saved on this device", systemImage: "bookmark.fill")
          Text("Close and return on this device when the other \(offer.lines.count - rows.count) readings arrive. Submit appears when all \(offer.lines.count) are available.").font(.footnote)
          Button("Save and close") { if saveChoices() { player.stop(); dismiss() } }
        } else {
          Text("\(offer.lines.count - rows.count) readings are missing. Choices stay on this device until all recordings are ready.").font(.footnote)
        }
      } else {
      if offer.lines.contains(where: { $0.take == nil }) {
        Button("Request all missing readings") {
          let prior = choices
          for line in offer.lines where line.take == nil { choices[String(line.number)] = "replace" }
          if !saveChoices() { choices = prior }
        }
      }
      DisclosureGroup(nonempty(reason) ? "Review note included" : "Add a note (optional)") {
        TextField("Notes or directions for new readings", text: $reason, axis: .vertical)
          .onChange(of: reason) { _, _ in saveChoices() }
      }
      }
    }
    let groups = TakeSequence.sections(rows, choices: choices, continuous: continuous,
      remaining: onlyOpen, current: heardInRun.union(sequence))
    ForEach(groups) { group in
      if group.lines.count > 1, let end = group.lines.last?.number {
        Section {
          ForEach(group.lines) { line in
            VStack(alignment: .leading, spacing: 10) {
              Text("Cue \(line.number) · \(line.role)").font(.subheadline.bold()).foregroundStyle(.secondary)
              recordingCue(line)
            }
            .id(line.number)
            .listRowInsets(EdgeInsets(top: 15, leading: 17, bottom: 15, trailing: 17))
            .listRowSeparator(.hidden)
            .listRowBackground(DialogueOutline(first: line.number == group.id, last: line.number == end))
          }
        } header: {
          Label("Cues \(group.id)–\(end)", systemImage: "waveform")
        }
      } else if let line = group.lines.first {
        Section("Cue \(line.number) · \(line.role)") {
          VStack(alignment: .leading, spacing: 10) { recordingCue(line) }.id(line.number)
        }
      }
    }
    }
  }

  @ViewBuilder private func recordingCue(_ line: AudioDeskOffer.Line) -> some View {
    let chosen = choices[String(line.number)]
    Text(line.text)
    if player.active == String(line.number) {
      Label(player.playing ? "Now playing" : "Paused", systemImage: "waveform").foregroundStyle(.tint)
    }
    if let cue = desk.doc?.steps?[item.id]?.assignment?.cues.first(where: { $0.number == line.number }) {
      Text(cue.label).font(.caption).foregroundStyle(.secondary)
    }
    if line.take != nil {
      if line.flags > 0 { Text("Check for clarity, noise and distortion. Technical review flagged this take.").font(.caption) }
      let key = String(line.number)
      if chosen != "use" && !player.completed.contains(key) {
        Text("Play the full take to enable Use take.").font(.caption).foregroundStyle(.secondary)
      }
      ViewThatFits(in: .horizontal) {
        HStack { takeButtons(line, key: key, chosen: chosen) }
        VStack(alignment: .leading) { takeButtons(line, key: key, chosen: chosen) }
      }.buttonStyle(.bordered)
    }
    Button(chosen == "replace" ? "New reading requested ✓" : "Request new reading") {
      choose(line.number, "replace")
    }.buttonStyle(.borderless)
  }

  @ViewBuilder private func takeButtons(_ line: AudioDeskOffer.Line, key: String, chosen: String?) -> some View {
        Button(player.active == key ? (player.playing ? "Pause" : "Resume") : "Play",
               systemImage: player.active == key && player.playing ? "pause.fill" : "play.fill") {
          begin(line.number)
        }
        Button("Flag cue", systemImage: "flag") { markPerformance(line.number) }
        Button(chosen == "use" ? "Selected ✓" : "Use take") { choose(line.number, "use") }
          .disabled(!player.completed.contains(key) && chosen != "use")
  }
}

// Each row draws only its share of the border so a long group remains lazy
// and individual cues stay addressable by ScrollViewReader.
private struct DialogueOutline: View {
  let first: Bool
  let last: Bool
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    Color(uiColor: .secondarySystemGroupedBackground)
      .overlay {
        GeometryReader { geometry in
          let inset: CGFloat = 2
          let left = inset, right = geometry.size.width - inset
          let top = first ? inset : 0
          let bottom = geometry.size.height - (last ? inset : 0)
          let radius = max(0, min(28, (right - left) / 2, (bottom - top) / 2))
          // Draw a single open stroke around the outside of each section,
          // inset from the native grouped-list mask; never clip a rounded
          // rectangle or draw artificial horizontal strokes between rows.
          Path { path in
            guard right > left, bottom > top else { return }
            path.move(to: CGPoint(x: left, y: bottom - (last ? radius : 0)))
            path.addLine(to: CGPoint(x: left, y: top + (first ? radius : 0)))
            if first {
              path.addQuadCurve(to: CGPoint(x: left + radius, y: top), control: CGPoint(x: left, y: top))
              path.addLine(to: CGPoint(x: right - radius, y: top))
              path.addQuadCurve(to: CGPoint(x: right, y: top + radius), control: CGPoint(x: right, y: top))
            } else {
              path.move(to: CGPoint(x: right, y: top))
            }
            path.addLine(to: CGPoint(x: right, y: bottom - (last ? radius : 0)))
            if last {
              path.addQuadCurve(to: CGPoint(x: right - radius, y: bottom), control: CGPoint(x: right, y: bottom))
              path.addLine(to: CGPoint(x: left + radius, y: bottom))
              path.addQuadCurve(to: CGPoint(x: left, y: bottom - radius), control: CGPoint(x: left, y: bottom))
            }
          }.stroke(Color.accentColor.opacity(contrast == .increased ? 0.9 : 0.52),
            style: StrokeStyle(lineWidth: 1.25, lineCap: .butt, lineJoin: .round))
        }
      }
      .overlay(alignment: .bottom) {
        if !last { Divider().padding(.horizontal, 17) }
      }
      .accessibilityHidden(true)
  }
}


private struct ListenerConfirmation: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  let offer: AudioDeskOffer
  let answers: [String:String]
  let original: String
  var slot: UUID? = nil
  var reportSaveFailure: (Bool) -> Void = { _ in }
  @Environment(\.dismiss) private var dismiss
  @State private var discardDetails = false
  @State private var details = ListenerDetails(binding: "")
  @State private var loadFailed = false
  @State private var saveFailed = false
  private var key: String {
    ListenerDetails.key(item, offer, original: slot?.uuidString ?? original, author: ProductionDesk.author)
  }
  private func restore() {
    confirmed = false
    do {
      details = try ListenerDetails.load(desk.root, key)
      loadFailed = false
    } catch { loadFailed = true }
  }
  private func save() {
    guard details.binding == key, !loadFailed else { return }
    do {
      try details.persist(desk.root)
      saveFailed = false
    } catch { saveFailed = true }
  }
  private func field(_ path: WritableKeyPath<ListenerDetails, String>) -> Binding<String> {
    Binding(get: { details[keyPath: path] }, set: { value in
      details[keyPath: path] = value
      confirmed = false
      save()
    })
  }
  @State private var confirmed = false
  @State private var issue = ""
  private var needsRepair: Bool { !["3","?"].contains(answers["score"] ?? "") }
  private func frame(_ value: String) -> Int? {
    guard let n = Int(value), n >= 0, n <= (offer.frames - 1) / offer.fps else { return nil }
    return n * offer.fps
  }
  private func send() {
    let reviewer = details.reviewer, evidence = details.evidence
    guard confirmed, !saveFailed, !loadFailed, details.binding == key, desk.paired, let time = frame(details.seconds), !reviewer.trimmingCharacters(in: .whitespaces).isEmpty,
      !evidence.trimmingCharacters(in: .whitespaces).isEmpty, let current = desk.doc?.steps?[item.id]?.assignment?.mobile,
      current.token == offer.token, current.outcome == offer.outcome, current.sha256 == offer.sha256 else {
      issue = "Check your listener ID, example and time, or sync to check this episode."; return
    }
    var fields = ["reviewer":reviewer, "evidence":evidence, "frame":String(time), "confirmed":"complete-first-listen"]
    if needsRepair {
      guard let start = frame(details.setup), start <= time, !details.repair.trimmingCharacters(in: .whitespaces).isEmpty else {
        issue = "Give an earlier setup time and a suggested correction."; return
      }
      fields["setup"] = String(start); fields["action"] = details.kind; fields["correction"] = details.repair
    }
    do {
      try desk.confirmListen(item, offer: offer, original: original, answers: answers, fields: fields, slot: slot)
      try? FileManager.default.removeItem(at: ListenerDetails.file(desk.root, key))
      dismiss()
    } catch { issue = error.localizedDescription }
  }
  var body: some View {
    Section("For the listener only") {
      if loadFailed {
        Text("Unlock the device to recover the saved listener details.")
        Button("Retry") { restore() }
      } else if details.binding == key {
        confirmationForm
      } else { ProgressView() }
    }
    .task(id: key) { restore() }
    .onChange(of: answers) { _, _ in confirmed = false }
    .onChange(of: saveFailed) { _, failed in reportSaveFailure(failed) }
    .interactiveDismissDisabled(saveFailed)
    .confirmationDialog("Discard only the latest unsaved listener details?",
      isPresented: $discardDetails, titleVisibility: .visible) {
      Button("Discard unsaved changes", role: .destructive) {
        saveFailed = false
        restore()
      }
    }
  }
  @ViewBuilder private var confirmationForm: some View {
      Text("Use a consistent listener ID, different from the editor. Your ID and answers go to production through the private review folder.")
      ForEach(answers.keys.filter { !$0.hasPrefix("$") }.sorted(), id: \.self) { key in
        VStack(alignment: .leading) {
          Text(offer.questions[key] ?? key.capitalized).font(.caption)
          Text(answers[key] ?? "")
        }
      }
      TextField("Listener ID", text: field(\.reviewer))
      TextField("What sound or line helped or confused you?", text: field(\.evidence), axis: .vertical)
      TextField("When, in seconds from the start (0–\((offer.frames - 1) / offer.fps))", text: field(\.seconds)).keyboardType(.numberPad)
      if needsRepair {
        TextField("Setup time in seconds", text: field(\.setup)).keyboardType(.numberPad)
        Picker("Suggested change",selection:field(\.kind)) { Text("Edit").tag("edit"); Text("Voice").tag("voice") }
        TextField("What needs to change?",text:field(\.repair))
      }
      Toggle("These are my answers. I heard the full mix for the first time without a briefing and had no production role.", isOn: $confirmed)
      if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
      if saveFailed {
        Text("Listener details couldn’t be saved. Retry before leaving.").foregroundStyle(.orange)
        Button("Retry save") { save() }
        Button("Discard unsaved changes…", role: .destructive) { discardDetails = true }
      }
      Button("Save story review") { send() }.disabled(!confirmed || saveFailed)
  }
}

struct SoundNotesReview: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  @StateObject private var player = DeskAudition()
  @State private var draft = SoundChoices()
  @State private var loaded: URL?
  @State private var message: String?
  @State private var saveFailed = false
  @Environment(\.dismiss) private var dismiss
  private var activeDraft: URL? {
    guard desk.currentSoundReview(item), desk.canReviewSound(item), desk.soundEvent(item) == nil else { return nil }
    return desk.soundDraft(item)
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        Text(item.title).font(.title2.bold())
        if let saved = desk.soundEvent(item) {
          Label("Sound choices saved", systemImage: "checkmark.circle.fill").font(.headline)
          Text(desk.currentSoundReview(item) ? desk.transferStatus(saved) :
            desk.doc?.requests[item.id]?.label ?? "Check My Work for the latest status.")
          Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        } else if !desk.currentSoundReview(item) {
          Text(desk.doc?.requests[item.id]?.label ?? "This review has closed. Sync for the current episode.")
        } else if !desk.canReviewSound(item) {
          Text("Connect a paired device with audio review access to submit choices.")
        } else if loaded == desk.soundDraft(item) {
          Text("Play each clip and choose what to do. This won’t change the first listen or order recordings.")
          ProgressView(value: Double(draft.picks.count), total: Double(item.media.count)) {
            Text("\(draft.picks.count) of \(item.media.count) chosen").font(.subheadline)
          }
          ForEach(item.media.indices, id: \.self) { i in clip(i) }
          TextField("Additional feedback (optional)", text: $draft.note, axis: .vertical)
            .textFieldStyle(.roundedBorder).lineLimit(2...6)
          if draft.note.utf8.count > 8000 { Text("Please shorten the feedback.").foregroundStyle(.orange) }
          if saveFailed { Button("Retry saving draft") { persist() } }
          Button("Submit sound review") {
            player.stop()
            persist()
            do { if !saveFailed { try desk.submitSound(item, draft) } }
            catch { message = error.localizedDescription }
          }.buttonStyle(.borderedProminent).disabled(saveFailed || !draft.ready(item))
          if !saveFailed && !draft.picks.isEmpty { Text("Draft saved on this device.").font(.footnote) }
        }
        if activeDraft != nil, let message { Text(message).foregroundStyle(.orange) }
      }.frame(maxWidth: 720, alignment: .leading).padding()
    }
    .navigationTitle("Sound notes").navigationBarTitleDisplayMode(.inline)
    .task(id: activeDraft) {
      player.stop()
      player.completed = []
      guard let url = activeDraft else { return }
      if loaded == url && saveFailed { return }
      loaded = nil
      message = nil
      saveFailed = false
      do {
        draft = try SoundChoices.load(url)
        loaded = url
      } catch { message = "Unlock this device and reopen the review. Your draft was kept." }
    }
    .onChange(of: draft) { _, _ in persist() }
    .onChange(of: desk.currentSoundReview(item)) { _, active in if !active { player.stop() } }
    .onDisappear { player.stop() }
  }
  private func persist() {
    guard let loaded, loaded == activeDraft else { return }
    do { try draft.save(loaded); saveFailed = false; message = nil }
    catch { saveFailed = true; message = "Couldn’t save. Keep this screen open and retry." }
  }
  private func clip(_ i: Int) -> some View {
    let media = item.media[i], key = media.file
    let heard = player.completed.contains(key) || draft.picks[key] != nil
    return VStack(alignment: .leading, spacing: 10) {
      Text(media.label).font(.headline)
      Text(item.blocks[i].text)
      if player.active == key {
        AuditionTimeline(player: player, key: key, url: desk.file(key))
      } else {
      Button(heard ? "Replay" : "Play clip", systemImage: "play.fill") {
        do {
          let file = desk.file(key)
          try ReviewAudioFiles.check(file, sha: String(key.prefix(64)))
          player.issue = nil
          player.toggle(key, url: file)
        } catch { player.stop(); player.issue = "This clip couldn’t be verified. Sync and reopen the review." }
      }.buttonStyle(.bordered).accessibilityHint(media.label)
      }
      if let issue = player.issue { Text(issue).font(.caption).foregroundStyle(.orange) }
      ViewThatFits(in: .horizontal) {
        HStack { options(key) }.fixedSize(horizontal: true, vertical: false)
        VStack(alignment: .leading) { options(key) }
      }.disabled(!heard)
    }.padding().frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
  }
  @ViewBuilder private func options(_ key: String) -> some View {
    ForEach([SoundChoices.Choice.keep, .change], id: \.rawValue) { pick in
      let selected = draft.picks[key] == pick
      Button(pick == .keep ? "Keep as is" : "Request changes",
             systemImage: selected ? "checkmark.circle.fill" : "circle") { draft.picks[key] = pick }
        .buttonStyle(.bordered).accessibilityAddTraits(selected ? .isSelected : [])
    }
  }
}

private struct PreviousArtwork: View {
  @ObservedObject var desk: ProductionDesk
  let row: ArtworkReview.Panel
  let versions: [ArtworkReview.Panel.Version]
  let pick: String?
  let choose: (String) -> Void
  @State private var expanded = false
  @State private var selected = ""
  @State private var preview: UIImage?
  @State private var loaded = ""
  @State private var retry = 0

  var body: some View {
    DisclosureGroup("Previous versions (\(versions.count))", isExpanded: $expanded) {
      if expanded, let version = versions.first(where: { $0.pick == selected }) ?? versions.first,
         let index = versions.firstIndex(of: version) {
        VStack(alignment: .leading, spacing: 8) {
          if versions.count > 1 {
            Picker("Compare", selection: Binding(get: { version.pick }, set: { selected = $0 })) {
              ForEach(Array(versions.enumerated()), id: \.element.pick) { n, item in Text(row.name(n)).tag(item.pick) }
            }.pickerStyle(.menu)
          } else { Text("Original").bold() }
          if loaded != version.file {
            ProgressView("Loading image…")
          } else if let image = preview {
            Image(uiImage: image).resizable().scaledToFit().accessibilityLabel(row.name(index) + " for " + row.shot)
            Button {
              choose(version.pick)
            } label: {
              Label(row.summary(version.pick), systemImage: pick == version.pick ? "checkmark.circle.fill" : "circle")
            }.buttonStyle(.bordered)
          } else {
            Text("This version couldn’t load. Check your connection and try again.")
            Button("Retry image") { retry += 1 }.buttonStyle(.bordered).disabled(desk.busy)
          }
        }
        .task(id: version.pick + String(retry)) {
          loaded = ""
          guard let card = desk.doc?.items.first(where: { $0.id == version.gallery }) else {
            preview = nil
            loaded = version.file
            return
          }
          await desk.open(card, navigate: false)
          let dir = desk.root
          let data = await Task.detached { ArtworkReview.verifiedImage(version.file, at: dir) }.value
          guard !Task.isCancelled else { return }
          preview = data.flatMap { UIImage(data: $0) }
          loaded = version.file
        }
      }
    }.onAppear {
      selected = pick ?? ""
    }
  }
}

private struct ArtworkSheet: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  let art: ArtworkReview
  @Environment(\.dismiss) private var dismiss
  @State private var gallery = ""
  @State private var images: [String:UIImage] = [:]
  @State private var picks: [String:String] = [:]
  @State private var message = ""
  @State private var confirming = false
  @State private var batch: [String:String] = [:]
  @State private var checking = false
  @State private var loading = false
  @State private var exceptions = false

  private var scenes: [String] {
    art.rows.reduce(into: [String]()) { if !$0.contains($1.gallery) { $0.append($1.gallery) } }
  }
  private var panels: [ArtworkReview.Panel] { art.rows.filter { $0.gallery == gallery } }
  private var shown: [ArtworkReview.Panel] {
    panels.filter { !exceptions || $0.suggestion != .keep || $0.flagged == true }
  }
  private var suggested: [ArtworkReview.Panel] {
    shown.filter { $0.choice == nil && picks[$0.shot] == nil && $0.suggestion != .check &&
      $0.flagged != true && images[$0.file] != nil }
  }
  private var draftKey: String {
    ["artwork", desk.doc?.id ?? "", item.id, String(item.revision), art.key].joined(separator: "/")
  }
  private var saved: Int { art.rows.count - art.remaining }
  private var keepCount: Int { batch.values.filter { $0 != "replace" }.count }
  private func change(_ panel: ArtworkReview.Panel, _ value: String?) {
    picks[panel.shot] = value
    UserDefaults.standard.set(art.draft(picks), forKey: draftKey)
  }
  private func prepareBatch() async {
    checking = true
    defer { checking = false }
    let dir = desk.root
    let review = art, saved = picks
    batch = await Task.detached { review.available(saved, at: dir) }.value
    if batch.isEmpty {
      message = "Saved panels are unavailable. Reopen their scenes and retry."
    } else { confirming = true }
  }
  private func load() async {
    let id = gallery
    guard let card = desk.doc?.items.first(where: { $0.id == id }) else { return }
    images = [:]
    loading = true
    message = ""
    await desk.open(card, navigate: false)
    let dir = desk.root
    let files = panels.map(\.file)
    let checked = await Task.detached {
      files.compactMap { name -> (String,Data)? in
        guard let data = try? DeskStore.bytes(dir.appendingPathComponent(name)),
          DeskStore.hash(data) + ".jpg" == name else { return nil }
        return (name, data)
      }
    }.value
    guard gallery == id else { return }
    for (name, data) in checked { images[name] = UIImage(data: data) }
    if images.count != Set(files).count { message = "Some panels couldn’t load. Check your connection and retry." }
    loading = false
  }
  @ViewBuilder private func panel(_ row: ArtworkReview.Panel) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      Text(row.shot).font(.headline)
      if let versions = row.previous { Text("Latest · Redraw \(versions.count)").font(.subheadline.bold()) }
      if let image = images[row.file] {
        Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("Reference and draft notes for " + row.shot)
        if let choice = row.choice {
          Text(choice == .keep ? "Production received · Use image" :
               choice == .replace ? "Replacement requested" : "Conflicting choices").bold()
        } else {
          Text(row.flagged == true ? "Check the draft note against the shot direction." :
                row.suggestion == .keep ? "Suggested · Use this image" :
                row.suggestion == .replace ? "Suggested · Request a redraw" : "Check the staging before choosing.")
          ViewThatFits(in: .horizontal) {
            HStack { choices(row) }
            VStack(alignment: .leading) { choices(row) }
          }
          if let versions = row.previous {
            PreviousArtwork(desk: desk, row: row, versions: versions, pick: picks[row.shot]) {
              change(row, $0)
            }
          }
        }
      } else if !loading { Text("Panel unavailable") }
      if let pick = picks[row.shot] {
        Text("Saved · " + row.summary(pick)).bold()
        Button("Undo") { change(row, nil) }.buttonStyle(.borderless)
      }
    }.padding(.vertical, 6)
  }
  @ViewBuilder private func choices(_ row: ArtworkReview.Panel) -> some View {
    ForEach(["keep","replace"], id: \.self) { value in
      Button {
        change(row, value)
      } label: {
        Label(row.summary(value),
              systemImage: picks[row.shot] == value ? "checkmark.circle.fill" : "circle")
      }.buttonStyle(.bordered).tint(picks[row.shot] == value ? Color.accent : Color.secondary)
    }
  }
  var body: some View {
    NavigationStack {
      List {
        Section {
          Text("Choose the artwork to use as a reference. Redraws come back for review. No generation or spending.")
          Text("\(saved) received · \(picks.count) saved here · \(art.remaining - picks.count) left").font(.subheadline.bold())
          Picker("Scene", selection: $gallery) {
            ForEach(scenes, id: \.self) { id in
              let group = art.rows.filter { $0.gallery == id }
              let left = group.filter { $0.choice == nil && picks[$0.shot] == nil }.count
              Text("\(group.first?.scene ?? "") · \(left) left").tag(id)
            }
          }.disabled(loading)
          Toggle("Only exceptions", isOn: $exceptions)
          if loading { ProgressView("Loading panels…") }
          if !message.isEmpty {
            Text(message).foregroundStyle(.orange)
            Button("Retry panels") { Task { await load() } }.disabled(loading)
          }
        }
        ForEach(shown) { row in panel(row) }
        if shown.isEmpty && !loading { Text("No exceptions in this scene. Turn off the filter to see all panels.") }
        if !suggested.isEmpty {
          let group = suggested
          let keeps = group.filter { $0.suggestion == .keep }.count
          Button("Use scene suggestions · \(keeps) keep, \(group.count - keeps) redraw") {
            var updated = picks
            for row in group { updated[row.shot] = row.suggestion.rawValue }
            picks = updated
            UserDefaults.standard.set(art.draft(updated), forKey: draftKey)
          }
          Text("Only shown, undecided suggestions. Staging checks still need your choice.").font(.footnote)
        }
        if let i = scenes.firstIndex(of: gallery), i + 1 < scenes.count {
          Button("Next scene") { gallery = scenes[i+1] }.disabled(loading)
        }
      }
      .disabled(checking)
      .safeAreaInset(edge: .bottom) {
        Button("Review and send \(picks.count) choices") { Task { await prepareBatch() } }
          .buttonStyle(.borderedProminent).disabled(picks.isEmpty || loading || checking || desk.busy)
          .padding().frame(maxWidth: .infinity).background(.regularMaterial)
      }
      .navigationTitle("Review artwork").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
      .onAppear {
        picks = art.restore(UserDefaults.standard.dictionary(forKey: draftKey) as? [String:[String]] ?? [:])
        gallery = art.rows.first { $0.choice == nil && picks[$0.shot] == nil }?.gallery ?? scenes.first ?? ""
      }
      .onChange(of: desk.doc?.artworkReviews?[item.id], initial: true) { _, current in
        // Return to the current episode controls if another device made a choice.
        // Reopening restores only unaffected picks bound to this offer.
        if current != art { dismiss() }
      }
      .task(id: gallery) { await load() }
      .confirmationDialog("All scenes · Use \(keepCount) images and request \(batch.count - keepCount) redraws?",
                          isPresented: $confirming, titleVisibility: .visible) {
        Button("Send artwork choices") {
          do {
            try desk.submitArtwork(item, art, picks: batch)
            // Preserve the draft until production confirms each exact selection.
            // A rejected batch can reopen with its original choices.
            UserDefaults.standard.set(art.draft(picks), forKey: draftKey)
            dismiss()
          } catch { message = error.localizedDescription }
        }
      } message: {
        Text("\(batch.values.filter { $0.hasSuffix(".jpg") }.count) earlier versions selected. \(picks.count - batch.count) unavailable choices will stay saved. No spending or rights approval.")
      }
    }
  }
}
