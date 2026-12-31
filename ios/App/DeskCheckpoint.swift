import ImageIO
import SwiftUI

extension DeskItem {
  var isCheckpoint: Bool { blocks.first?.id == "checkpointV1" }
}

// A marked item never falls back to ordinary decisions, even on an unsupported edition.
struct DeskCheckpoint {
  enum Kind: String { case cuts, reading, mix, cast, exception }
  let item: DeskItem
  let kind: Kind
  let prompts: [DeskItem.Block]
  let files: [String: String]
  var independent: Bool { kind == .reading || (kind == .mix && prompts.isEmpty) }
  var perPrompt: Bool { kind == .cuts || (kind == .mix && !prompts.isEmpty) }

  init?(_ row: DeskItem) {
    guard row.isCheckpoint, row.kind == "direction", row.decisionMode == nil,
      (row.questions ?? []).isEmpty, row.id == row.subject, DeskStore.blob(row.id + ".wav"),
      let first = row.blocks.first, let kind = Kind(rawValue: first.text),
      Set(row.blocks.map(\.id)).count == row.blocks.count,
      row.blocks.allSatisfy({ DeskStore.valid($0.id) && !["outcome", "independent"].contains($0.id)
        && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
      Set(row.media.map(\.label)).count == row.media.count,
      row.media.allSatisfy({ DeskStore.blob($0.file) }) else { return nil }
    item = row
    self.kind = kind
    prompts = Array(row.blocks.dropFirst())
    files = Dictionary(uniqueKeysWithValues: row.media.map { ($0.label, $0.file) })
    guard kind == .mix || !prompts.isEmpty else { return nil }
    switch kind {
    case .cuts:
      let labels = prompts.flatMap { [$0.id + "-left", $0.id + "-right"] }
      guard Set(files.keys) == Set(labels),
        files.values.allSatisfy({ $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }) else { return nil }
    case .cast:
      let roles = Set(prompts.map(\.id))
      var covered = Set<String>()
      for (label, file) in files {
        guard let split = label.lastIndex(of: "-"), file.hasSuffix(".wav") || file.hasSuffix(".m4a"),
          roles.contains(String(label[..<split])),
          String(label[label.index(after: split)...]).range(of: #"^[A-Za-z0-9]+\z"#, options: .regularExpression) != nil
        else { return nil }
        covered.insert(String(label[..<split]))
      }
      guard covered == roles else { return nil }
    case .mix:
      guard row.media.count == 1, row.media.first?.file.hasSuffix(".wav") == true else { return nil }
    case .reading, .exception:
      guard files.isEmpty else { return nil }
    }
  }

  func samples(_ role: String) -> [DeskItem.Media] {
    item.media.filter { media in
      guard let split = media.label.lastIndex(of: "-") else { return false }
      return media.label[..<split] == role
    }
  }

  struct Answer: Codable, Equatable {
    var outcome = ""
    var text = ""
    var independent = false
    var picks = [String: String]()
    var viewed = Set<String>()
    var marks: [Int] = []

    @discardableResult
    mutating func normalizeMarks(duration: Double) -> Bool {
      let old = marks
      marks = []
      for ms in old.sorted() where ms >= 0 && ms <= 86_400_000 && Double(ms) / 1000 < duration {
        if marks.last.map({ ms - $0 >= 500 }) ?? true { marks.append(ms) }
        if marks.count == 32 { break }
      }
      return old.sorted() != marks
    }

    static func preserveUnreadable(at url: URL) throws -> URL {
      let bytes = try DeskStore.bytes(url)
      guard (try? JSONDecoder().decode(Self.self, from: bytes)) == nil else {
        throw ReviewError("Your draft is readable again. Retry opening it.")
      }
      let backup = url.deletingLastPathComponent().appendingPathComponent("unreadable-\(UUID().uuidString).json")
      try FileManager.default.moveItem(at: url, to: backup)
      return backup
    }

    // Independent testimony and playback completion are never restored as votes.
    func save(to url: URL) throws {
      var draft = self
      draft.independent = false
      try JSONEncoder().encode(draft).write(to: url, options: [.atomic, .completeFileProtection])
    }
  }

  func focus(_ prompt: DeskItem.Block) -> Bool {
    prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("focus")
  }

  func unmarkedCuts(_ answer: Answer) -> [String] {
    guard kind == .cuts else { return [] }
    return prompts.filter { answer.viewed.contains($0.id) && answer.picks[$0.id] == nil && !focus($0) }.map(\.id)
  }

  func outcome(_ answer: Answer) -> String {
    if !perPrompt { return answer.outcome }
    if answer.picks.values.contains("hold") { return "hold" }
    return answer.picks.values.contains("change") ? "changes" : "verify"
  }

  func response(_ answer: Answer, played: Set<String>) -> (text: String, anchor: [String: String])? {
    let result = outcome(answer)
    guard ["verify", "changes", "hold"].contains(result) else { return nil }
    var anchor = ["checkpointV1": item.id, "outcome": result]
    if independent {
      guard answer.independent else { return nil }
      anchor["independent"] = "yes"
    }
    if kind == .mix, !played.contains(item.media[0].label) { return nil }
    if perPrompt || (kind == .cast && result == "verify") {
      guard answer.picks.count == prompts.count else { return nil }
      for prompt in prompts {
        guard let pick = answer.picks[prompt.id] else { return nil }
        if kind == .cast {
          let label = prompt.id + "-" + pick
          guard pick != "", !pick.contains("-"), files[label] != nil, played.contains(label) else { return nil }
        } else {
          guard ["checked", "change", "hold"].contains(pick),
            kind != .cuts || answer.viewed.contains(prompt.id) else { return nil }
        }
        anchor[prompt.id] = pick
      }
    }
    var text = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if kind == .mix, !answer.marks.isEmpty {
      guard text.contains(where: { $0.isLetter || $0.isNumber }), answer.marks.count <= 32,
        answer.marks.allSatisfy({ (0...86_400_000).contains($0) }) else { return nil }
      text += "\nMarked times · " + answer.marks.sorted().map { timecode(Double($0) / 1000) }.joined(separator: ", ")
    }
    if result == "verify" && (kind == .cast || kind == .cuts) {
      text = kind == .cast ? "Selected voices · " + prompts.map {
        $0.text + " — " + (answer.picks[$0.id] ?? "")
      }.joined(separator: ", ") : "Checked every cut."
    }
    guard text.unicodeScalars.count <= 4000, text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
    return (text, anchor)
  }
}

struct CheckpointReview: View {
  @ObservedObject var desk: ProductionDesk
  let item: DeskItem
  @StateObject private var player = DeskAudition()
  @State private var confirmingCast = false
  @State private var answer = DeskCheckpoint.Answer()
  @State private var index = 0
  @State private var ready = false
  @State private var checking = false
  @State private var restored = false
  @State private var draftIssue = false
  @State private var unreadableDraft: URL?
  @State private var adjustedMarks = false
  @State private var attempt = 0
  @State private var loadedDraft: URL?
  private var draftFile: URL {
    let scope = [desk.doc?.id ?? "", ProductionDesk.author, desk.autoLink?.identifier ?? "",
                 item.id, String(item.revision)] + item.media.map(\.file)
    return desk.file("checkpoint-" + DeskStore.hash(Data(scope.joined(separator: "/").utf8)) + ".json")
  }

  private func saveDraft() {
    guard desk.checkpointOpen(item), loadedDraft == draftFile else { return }
    do { try answer.save(to: draftFile); draftIssue = false }
    catch { draftIssue = true }
  }

  private func retryFiles() {
    checking = true
    Task {
      await desk.sync()
      if desk.checkpointOpen(item) { await desk.open(item, navigate: false) }
      checking = false
      attempt += 1
    }
  }
  @State private var issue: String?
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        Text(item.title).font(.title2.bold())
        if let event = desk.checkpointEvent(item) {
          Label(desk.transferStatus(event), systemImage: "tray").font(.headline)
          Text(event.text)
          if desk.pendingAccessChange(event, item) {
            Text("Reviewer access changed before delivery. Keep the saved response and check pairing in Connection.")
          }
          Button("Sync for updates", systemImage: "arrow.clockwise") { Task { await desk.sync() } }
            .buttonStyle(.bordered).disabled(desk.busy)
          Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        } else if desk.doc?.requests[item.id]?.state != .action {
          Text("This review has closed.")
          Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        } else if !desk.canReviewCheckpoint(item) {
          Text("Use the paired owner device with production and audio access.")
        } else if let form = DeskCheckpoint(item) {
          if !item.details.isEmpty { Text(item.details) }
          if draftIssue {
            Text("Couldn’t save your draft. Keep this review open and retry.").foregroundStyle(.orange)
            Button("Retry save") { saveDraft() }
          }
          if ready {
            if restored {
              Text(form.kind == .cuts ? "Draft restored with your viewed cuts and assessments." :
                "Draft restored for this revision. Replay required audio and confirm independence if asked.")
                .font(.footnote)
            }
            if adjustedMarks {
              Text("Kept up to 32 distinct times within this recording. Check the markers before sending.")
                .font(.footnote).foregroundStyle(.orange)
            }
            questions(form)
          }
          else if issue == nil { ProgressView("Checking review files…") }
        } else {
          Text("This review is incomplete. Ask production for an updated copy.")
        }
        if let warning = issue ?? player.issue {
          Text(warning).foregroundStyle(.orange)
          if issue != nil && desk.checkpointOpen(item) {
            if let url = unreadableDraft, url == draftFile {
              Button("Keep a copy and start over") {
                do {
                  _ = try DeskCheckpoint.Answer.preserveUnreadable(at: url)
                  attempt += 1
                } catch { issue = error.localizedDescription }
              }
              Button("Retry opening draft") { attempt += 1 }
            } else {
              Button("Sync and check files again") { retryFiles() }.disabled(desk.busy || checking)
            }
          }
        }
        if desk.checkpointEvent(item) == nil && (!desk.checkpointOpen(item) || DeskCheckpoint(item) == nil) {
          Button("Sync for updates", systemImage: "arrow.clockwise") { Task { await desk.sync() } }
            .buttonStyle(.bordered).disabled(desk.busy)
        }
      }.frame(maxWidth: 820, alignment: .leading).padding()
    }
    .navigationTitle("Review").navigationBarTitleDisplayMode(.inline)
    .onChange(of: answer) { _, _ in saveDraft() }
    .task(id: desk.checkpointOpen(item) ? draftFile.lastPathComponent + String(attempt) : "") {
      player.stop()
      ready = false
      issue = nil
      player.issue = nil
      unreadableDraft = nil
      guard desk.checkpointOpen(item), let form = DeskCheckpoint(item) else {
        loadedDraft = nil
        return
      }
      do {
        if loadedDraft != draftFile {
          adjustedMarks = false
          draftIssue = false
          let url = draftFile
          restored = FileManager.default.fileExists(atPath: url.path)
          do {
            answer = restored ? try JSONDecoder().decode(DeskCheckpoint.Answer.self, from: DeskStore.bytes(url)) : .init()
          } catch is DecodingError {
            unreadableDraft = url
            issue = "This draft can’t be read. Start a new response and keep the original on this device."
            return
          }
          answer.independent = false
          if form.kind != .mix { answer.marks = [] }
          player.completed = []
          loadedDraft = url
          if form.kind == .cuts { index = form.prompts.firstIndex { answer.picks[$0.id] == nil } ?? 0 }
        }
        if form.kind == .cast || form.kind == .mix {
          let root = desk.root
          try await Task.detached {
            for name in Set(form.files.values) {
              let file = try Review.regularFile(root.appendingPathComponent(name))
              guard try Source.identify(file, name: name).sha256 == String(name.prefix(64)) else {
                throw ReviewError("Recording changed. Ask production for a fresh copy.")
              }
            }
          }.value
        }
        try Task.checkCancellation()
        guard desk.checkpointOpen(item), loadedDraft == draftFile else { return }
        if form.kind == .mix {
          let mix = item.media[0]
          try player.prepare(mix.label, url: desk.file(mix.file))
          if answer.normalizeMarks(duration: player.duration) { adjustedMarks = true }
        }
        ready = true
      } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    .onDisappear { player.stop() }
  }

  @ViewBuilder private func questions(_ form: DeskCheckpoint) -> some View {
    switch form.kind {
    case .cuts:
      cuts(form)
    case .reading, .exception:
      ForEach(form.prompts) { prompt in Text(verbatim: prompt.text) }
    case .mix:
      playback(item.media[0], title: "Full mix")
      ForEach(form.prompts) { prompt in
        Text(verbatim: prompt.text)
        disposition(prompt.id)
      }
    case .cast:
      Text(answer.outcome.isEmpty || answer.outcome == "verify"
        ? "Play a sample in full to unlock Choose. You can change a choice until you submit the ballot."
        : "No choices will be sent. Select Accept my choices below to choose voices again.")
        .font(.subheadline).foregroundStyle(.secondary)
      ForEach(form.prompts) { role in
        Text(verbatim: role.text).font(.headline)
        ForEach(form.samples(role.id), id: \.label) { sample in
          let code = String(sample.label.dropFirst(role.id.count + 1))
          VStack(alignment: .leading) {
            playback(sample, title: "Sample " + code)
            Button(answer.picks[role.id] == code ? "Selected" : "Choose") {
              answer.picks[role.id] = code
              if answer.outcome.isEmpty { answer.outcome = "verify" }
            }
              .buttonStyle(.bordered).disabled(!player.completed.contains(sample.label) ||
                (!answer.outcome.isEmpty && answer.outcome != "verify"))
              .accessibilityLabel("Choose sample " + code + " for " + role.text)
              .accessibilityAddTraits(answer.picks[role.id] == code ? .isSelected : [])
          }
        }
      }
    }
    Divider()
    if form.independent {
      Toggle("I reviewed this independently", isOn: $answer.independent)
    }
    if form.perPrompt {
      let result = form.outcome(answer)
      Text(result == "hold" ? "Review on hold" : result == "changes" ? "Changes requested" :
        "\(answer.picks.count) of \(form.prompts.count) assessed").font(.headline)
    } else {
      Picker("Outcome", selection: $answer.outcome) {
        Text("Choose").tag("")
        Text(form.kind == .cast ? "Accept my choices" : "Verify").tag("verify")
        Text("Request changes").tag("changes")
        Text("Hold").tag("hold")
      }.pickerStyle(.inline)
      if form.kind == .mix {
        Text(answer.outcome == "changes" ? "Send feedback for a revised edit. This keeps the review on hold." :
          answer.outcome == "hold" ? "Pause the review and explain why." :
          form.independent ? "Verify records your independent account. It doesn’t approve release." :
          "Verify confirms the passages you checked. It doesn’t approve release.").font(.footnote)
      }
    }
    if form.kind == .cast {
      if answer.outcome == "verify" || answer.outcome.isEmpty {
        Text("Your choices").font(.headline)
        ForEach(form.prompts) { role in
          Text(role.text + " — " + (answer.picks[role.id] ?? "Choose a voice"))
        }
        Text("Submit one choice for every role. Production receives the selected samples for comparison. No booking or spending is authorized.")
      } else {
        Text(answer.outcome == "changes" ?
          "Request new options and explain what to change. No voice choices will be submitted." :
          "Pause this casting round and explain why. No voice choices will be submitted.")
      }
    }
    if form.outcome(answer) != "verify" || (form.kind != .cuts && form.kind != .cast) {
      let prompt = form.kind == .reading ? "Retell what happened in your own words." :
        form.kind == .mix ? "Describe what you heard and any concerns." : "Explain your assessment."
      Text(prompt)
      TextField("Your account", text: $answer.text, axis: .vertical)
        .textFieldStyle(.roundedBorder).lineLimit(3...12)
      if responseLength > 4000 { Text("Limit your response to 4,000 characters.").foregroundStyle(.orange) }
    }
    if form.response(answer, played: player.completed) == nil {
      Label(requirement(form), systemImage: "info.circle").font(.footnote)
    }
    Button(form.kind != .cast ? "Submit review" : answer.outcome == "hold" ? "Submit hold" :
      answer.outcome == "changes" ? "Request new options" : "Confirm and send choices") {
      if form.kind == .cast && answer.outcome == "verify" { confirmingCast = true }
      else { submit() }
    }.buttonStyle(.borderedProminent)
      .disabled(form.response(answer, played: player.completed) == nil)
      .alert("Confirm these voices?", isPresented: $confirmingCast) {
        Button("Send choices") { submit() }
        Button("Keep editing", role: .cancel) {}
      } message: {
        Text((form.response(answer, played: player.completed)?.text ?? "") +
          "\nThis sends one ballot for all listed roles. You can’t edit it after sending.")
      }
  }

  private func requirement(_ form: DeskCheckpoint) -> String {
    if form.kind == .mix, !player.completed.contains(item.media[0].label) {
      return "Play the full mix before submitting."
    }
    if form.perPrompt, let i = form.prompts.firstIndex(where: { answer.picks[$0.id] == nil }) {
      return form.kind == .cuts ? "Review and mark cut \(i + 1)." : "Choose a result for passage \(i + 1)."
    }
    if form.kind == .cast, answer.outcome.isEmpty || answer.outcome == "verify",
       let role = form.prompts.first(where: { answer.picks[$0.id] == nil }) {
      return "Listen and choose a voice for " + role.text + ", or request changes or a hold."
    }
    if form.kind == .cast, answer.outcome == "verify", let role = form.prompts.first(where: {
      !player.completed.contains($0.id + "-" + (answer.picks[$0.id] ?? ""))
    }) { return "Play the selected sample for " + role.text + " in full." }
    if form.independent && !answer.independent { return "Confirm you reviewed independently before submitting." }
    if !form.perPrompt && answer.outcome.isEmpty { return "Choose an outcome before submitting." }
    if responseLength > 4000 { return "Shorten your response before submitting." }
    return "Enter your response before submitting."
  }

  private var responseLength: Int {
    let marks = answer.marks.map { timecode(Double($0) / 1000) }.joined(separator: ", ")
    return answer.text.unicodeScalars.count + (marks.isEmpty ? 0 : ("\nMarked times · " + marks).unicodeScalars.count)
  }

  private func submit() {
    player.stop()
    do {
      // An event is only queued here. A rejected return can reopen the same draft.
      saveDraft()
      try desk.submitCheckpoint(item, answer, played: player.completed)
      issue = nil
    }
    catch { issue = error.localizedDescription }
  }

  private func playback(_ media: DeskItem.Media, title: String) -> some View {
    let mix = item.blocks.first?.text == "mix"
    let heard = player.completed.contains(media.label)
    return VStack(alignment: .leading) {
      if mix || player.active == media.label {
        Text(title).font(.headline)
        AuditionTimeline(player: player, key: media.label, url: desk.file(media.file),
          markers: answer.marks.map { Double($0) / 1000 })
      } else {
        Button(title, systemImage: "play.fill") { player.toggle(media.label, url: desk.file(media.file)) }
      }
      if mix {
        Button("Mark time", systemImage: "bookmark") {
          let ms = Int((player.player?.currentTime ?? player.position) * 1000)
          if answer.marks.allSatisfy({ abs($0 - ms) >= 500 }) {
            answer.marks.append(ms)
            answer.normalizeMarks(duration: player.duration)
          }
        }.disabled(answer.marks.count >= 32)
        if !answer.marks.isEmpty {
          Text(answer.marks.count >= 32 ? "32 markers saved. Remove one to add another." :
            "Times at least half a second apart go with your account.").font(.caption)
          ForEach(answer.marks.sorted(), id: \.self) { mark in
            let seconds = Double(mark) / 1000
            HStack {
              Button(timecode(seconds)) {
                player.seek(seconds, key: media.label, url: desk.file(media.file))
              }.accessibilityLabel("Go to " + timecode(seconds))
              Spacer()
              Button("Remove") { answer.marks.removeAll { $0 == mark } }
                .accessibilityLabel("Remove marker at " + timecode(seconds))
            }
          }
        }
      }
      if heard { Label("Played in full", systemImage: "checkmark").font(.caption) }
    }
  }

  private func disposition(_ id: String) -> some View {
    HStack {
      ForEach(["checked", "change", "hold"], id: \.self) { choice in
        let selected = answer.picks[id] == choice
        Button(choice.capitalized, systemImage: selected ? "checkmark.circle.fill" : "circle") {
          answer.picks[id] = choice
        }.buttonStyle(.bordered).accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
  }

  @ViewBuilder private func cuts(_ form: DeskCheckpoint) -> some View {
    let cut = form.prompts[index]
    HStack {
      Button("Previous") { index -= 1 }.disabled(index == 0)
      Spacer()
      Text("Cut \(index + 1) of \(form.prompts.count)").font(.headline)
      Spacer()
      Button("Next") { index += 1 }.disabled(index + 1 == form.prompts.count)
    }
    Text(verbatim: cut.text)
    if form.focus(cut) { Text("Choose an assessment for this cut.").font(.caption.bold()) }
    if let left = form.files[cut.id + "-left"], let right = form.files[cut.id + "-right"] {
      CutPair(root: desk.root, left: left, right: right, retry: retryFiles) {
        answer.viewed.insert(cut.id)
      }.id(cut.id)
    }
    disposition(cut.id).disabled(!answer.viewed.contains(cut.id))
    let batch = form.unmarkedCuts(answer)
    Button("Mark \(batch.count) viewed cuts checked") {
      for id in batch { answer.picks[id] = "checked" }
    }.disabled(batch.isEmpty)
    Text("\(answer.viewed.count) viewed · \(answer.picks.count) marked").font(.caption)
    if let remaining = form.prompts.firstIndex(where: { answer.picks[$0.id] == nil }), remaining != index {
      Button("Go to unmarked cut \(remaining + 1)") { index = remaining }
    }
  }
}

private struct CutPair: View {
  let root: URL
  let left, right: String
  let retry: () -> Void
  let viewed: () -> Void
  @State private var images: [UIImage] = []
  @State private var failed = false
  @State private var seen = Set<Int>()

  var body: some View {
    Group {
      if images.count == 2 {
        VStack {
          ForEach(0..<2, id: \.self) { i in
            Text(i == 0 ? "Before cut" : "After cut").font(.caption)
            Image(uiImage: images[i]).resizable().scaledToFit()
              .containerRelativeFrame(.vertical) { height, _ in height * 0.8 }
              .onGeometryChange(for: Bool.self) { proxy in
                guard let viewport = proxy.bounds(of: .scrollView), proxy.size.height > 0 else { return false }
                return viewport.intersection(CGRect(origin: .zero, size: proxy.size)).height >= proxy.size.height * 0.75
              } action: { visible in
                if visible, seen.insert(i).inserted, seen.count == 2 { viewed() }
              }
          }
        }
      } else if failed {
        Text("Can’t verify both frames.")
        Button("Sync and check frames again", action: retry)
      }
      else { ProgressView("Opening frames…") }
    }.task {
      let files = [left, right], folder = root
      let frames = await Task.detached {
        files.compactMap { name -> UIImage? in
          guard let bytes = try? DeskStore.bytes(folder.appendingPathComponent(name)),
            DeskStore.hash(bytes) == String(name.prefix(64)),
            let source = CGImageSourceCreateWithData(bytes as CFData, nil),
            let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: 1600
            ] as CFDictionary) else { return nil }
          return UIImage(cgImage: frame)
        }
      }.value
      guard !Task.isCancelled else { return }
      images = frames
      failed = frames.count != 2
    }
  }
}
