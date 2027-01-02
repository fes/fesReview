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
      let first = row.blocks.first, let kind = Kind(rawValue: first.text == "readers" ? "cast" : first.text),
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
      if first.text == "readers" {
        guard row.refs.isEmpty, prompts.count == 1, prompts[0].id.hasPrefix("vr"),
          (3...6).contains(files.count), Set(files.values).count == files.count,
          row.media.enumerated().allSatisfy({ i, m in m.label == row.blocks[1].id + "-" + String("ABCDEF".dropFirst(i).prefix(1)) })
        else { return nil }
      }
    case .mix:
      guard row.media.count == 1, row.media.first?.file.hasSuffix(".wav") == true else { return nil }
    case .reading, .exception:
      guard files.isEmpty else { return nil }
    }
  }

  // Descriptions and notes never define a signed outcome.
  enum ExceptionOutcome: String, CaseIterable {
    case verify, changes, hold

    var label: String {
      switch self {
      case .verify: "Verify · Confirm this private request"
      case .changes: "Request changes · Send revision feedback"
      case .hold: "Hold · Pause this request"
      }
    }

    static let scope = "This decision covers only this request. No option authorizes recording, spending, licensing or release."
  }

  func samples(_ role: String) -> [DeskItem.Media] {
    item.media.filter { media in
      guard let split = media.label.lastIndex(of: "-") else { return false }
      return media.label[..<split] == role
    }
  }

  // Letters are presentation only. Drafts, completion and the returned
  // ballot always use the production sample code, even for numeric slates.
  struct Voice: Identifiable {
    let media: DeskItem.Media
    let code: String
    let label: String
    var id: String { media.label }
    var summary: String { label == code ? code : label + " (sample " + code + ")" }
  }

  func voices(_ role: String) -> [Voice] {
    let rows = samples(role)
    let codes = rows.map { String($0.label.dropFirst(role.count + 1)) }
    let letters = rows.count <= 26 && codes.allSatisfy { $0.allSatisfy(\.isNumber) }
    return rows.indices.map { index in
      let code = codes[index]
      let label = letters ? String(UnicodeScalar(65 + index)!) : code
      return Voice(media: rows[index], code: code, label: label)
    }
  }

  // New single-edition rounds use the existing immutable checkpoint and outbox.
  var usesRounds: Bool {
    kind == .cast && (prompts.first?.id.hasPrefix("vr") == true ||
      (!item.refs.isEmpty && item.refs.count == prompts.count &&
       !prompts.contains { $0.text.range(of: #"^E[0-9]+ · "#, options: .regularExpression) != nil }))
  }

  var studioReader: Bool { item.blocks.first?.text == "readers" }

  var roundNumber: Int? {
    guard let id = prompts.first?.id, id.hasPrefix("vr"),
      let n = Int(id.dropFirst(2).prefix(while: { $0.isNumber })), n > 0,
      prompts.allSatisfy({ $0.id.hasPrefix("vr\(n)_") || (studioReader && $0.id == "vr\(n)Reader") })
    else { return nil }
    return n
  }

  var roundTitle: String {
    studioReader ? item.title : "Current voice auditions · Round \(roundNumber ?? 1)"
  }

  struct VoiceDecision: Codable, Equatable {
    var readers: [String]?
    var select: String?
    var clone: Bool?
    var keep: [String:String]?
    var new: Int?
    var direction: String?
    static var recast: Self { Self(keep: [:], new: 6, direction: "") }
  }

  func roundResponse(_ decisions: [String:VoiceDecision], played: Set<String>) ->
    (text: String, anchor: [String:String])? {
    guard kind == .cast, Set(decisions.keys) == Set(prompts.map(\.id)) else { return nil }
    var lines = [String]()
    var picks = [String:String]()
    for role in prompts {
      guard let choice = decisions[role.id] else { return nil }
      let options = voices(role.id)
      if let group = choice.readers {
        guard studioReader, group.count == 3, Set(group).count == 3, choice.select == nil,
          choice.clone == nil, choice.new == nil, choice.keep == nil, choice.direction == nil,
          group.allSatisfy({ code in options.contains { $0.code == code && played.contains($0.id) } })
        else { return nil }
        lines.append("Script readers · " + group.joined(separator: ", "))
        picks[role.id] = group.joined()
      } else if let code = choice.select, let clone = choice.clone {
        guard !studioReader, choice.keep == nil, choice.new == nil, choice.direction == nil,
              let take = options.first(where: { $0.code == code }), played.contains(take.id) else { return nil }
        picks[role.id] = code
        lines.append(role.text + " · Select " + take.summary + (clone ? " · Request clone review if local" : ""))
      } else {
        guard choice.select == nil, choice.clone == nil, let keep = choice.keep,
              let count = choice.new, count > 0, count <= 6 - keep.count, !studioReader || count + keep.count >= 3,
              let direction = choice.direction, direction.unicodeScalars.count <= 400 else { return nil }
        let carried = options.filter { keep.keys.contains($0.code) }
        guard carried.count == keep.count, carried.allSatisfy({ played.contains($0.id) }),
              keep.values.allSatisfy({ $0.unicodeScalars.count <= 240 }) else { return nil }
        var line = role.text + " · Recast · " + String(count) + " new"
        for voice in carried {
          let note = keep[voice.code] ?? ""
          line += "\nKeep " + voice.summary + (note.isEmpty ? "" : " — " + note)
        }
        if !direction.isEmpty { line += "\n" + direction }
        lines.append(line)
      }
    }
    let recast = picks.count != prompts.count
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let bytes = try? encoder.encode(["round": decisions]), bytes.count <= 4000,
          let payload = String(data: bytes, encoding: .utf8) else { return nil }
    var fields = recast ? [:] : picks
    fields["checkpointV1"] = item.id
    fields["outcome"] = recast ? "changes" : "verify"
    if studioReader {
      fields = ["checkpointV1": item.id, "outcome": recast ? "changes" : "verify", "readerRound": payload]
    } else { fields[recast ? "recastV1" : "voiceRound"] = payload }
    let text = lines.joined(separator: "\n")
    return text.unicodeScalars.count <= 4000 ? (text, fields) : nil
  }

  struct Answer: Codable, Equatable {
    var outcome = ""
    var text = ""
    var independent = false
    var picks = [String: String]()
    var viewed = Set<String>()
    var marks: [Int] = []
    var recast: [String: String]?
    var round: [String: VoiceDecision]?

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

  // A signed revision request is distinct from both a shortlist and an order.
  // The prompt ID and sample code are stable even if two roles display the same letter.
  func recastSummary(_ answer: Answer, played: Set<String>) -> [String]? {
    guard kind == .cast, answer.outcome == "recast", let roles = answer.recast,
      !roles.isEmpty, Set(roles.keys).isSubset(of: Set(prompts.map(\.id))) else { return nil }
    var rows = [String]()
    for role in prompts {
      guard let choice = roles[role.id] else { continue }
      if choice == "fresh" {
        rows.append(role.text + " — new design")
      } else {
        guard let sample = voices(role.id).first(where: { choice == "modify:" + $0.code }),
          played.contains(sample.id) else { return nil }
        rows.append(role.text + " — variation on " + sample.summary)
      }
    }
    return rows
  }

  func response(_ answer: Answer, played: Set<String>) -> (text: String, anchor: [String: String])? {
    if let round = answer.round { return roundResponse(round, played: played) }
    if studioReader { return nil }
    if answer.outcome == "recast" {
      guard let rows = recastSummary(answer, played: played), let choices = answer.recast else { return nil }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      guard let data = try? encoder.encode(choices), data.count <= 4000,
        let roles = String(data: data, encoding: .utf8) else { return nil }
      let direction = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
      let text = (["New auditions requested"] + rows + (direction.isEmpty ? [] : [direction]))
        .joined(separator: "\n")
      guard text.unicodeScalars.count <= 4000 else { return nil }
      return (text, ["checkpointV1": item.id, "outcome": "changes", "recastV1": roles])
    }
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
        let saved = desk.checkpointEvent(item)
        if saved != nil || desk.canReviewCheckpoint(item), DeskCheckpoint(item)?.kind == .exception {
          Text(verbatim: [item.show.isEmpty ? "Show unspecified" : item.show,
            item.season.isEmpty ? "Season unspecified" : item.season,
            item.episode.isEmpty ? "Episode unspecified" : item.episode,
            "Revision \(item.revision)"].joined(separator: " · "))
            .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
        }
        Text(saved == nil ? (desk.auditions.current[item.id] ?? item.title) : item.title).font(.title2.bold())
        if let event = saved {
          Label(desk.transferStatus(event), systemImage: "tray").font(.headline)
          if DeskCheckpoint(item)?.kind == .exception, let code = event.anchor["outcome"] {
            exceptionSummary(code)
          }
          Text(event.text)
          if desk.pendingAccessChange(event, item) {
            Text("Reviewer access changed before delivery. Keep the saved response and check pairing in Connection.")
          }
          Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        } else if desk.doc?.requests[item.id]?.state != .action {
          Text("This review has closed.")
          Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        } else if !desk.canReviewCheckpoint(item) {
          Text("Use the paired owner device with production and audio access.")
        } else if let form = DeskCheckpoint(item) {
          if !item.details.isEmpty && !form.usesRounds { Text(item.details) }
          if draftIssue {
            Text("Couldn’t save your draft. Keep this review open and retry.").foregroundStyle(.orange)
            Button("Retry save") { saveDraft() }
          }
          if ready {
            if restored {
              Text(form.kind == .exception ? "Draft restored. Check your selection before sending." :
                form.kind == .cuts ? "Draft restored with your viewed cuts and assessments." :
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
      }.frame(maxWidth: 820, alignment: .leading).padding()
    }
    .navigationTitle("Review").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if desk.checkpointEvent(item) != nil || !desk.checkpointOpen(item) || DeskCheckpoint(item) == nil {
        DeskSyncToolbar(desk: desk)
      }
    }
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
    case .reading:
      ForEach(form.prompts) { prompt in Text(verbatim: prompt.text) }
    case .exception:
      VStack(alignment: .leading, spacing: 8) {
        Text("From production").font(.headline)
        ForEach(form.prompts) { prompt in Text(verbatim: prompt.text) }
      }.padding().background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
      Text("Choose one outcome").font(.headline)
      Text(DeskCheckpoint.ExceptionOutcome.scope).font(.footnote)
      ForEach(DeskCheckpoint.ExceptionOutcome.allCases, id: \.self) { choice in
        let selected = answer.outcome == choice.rawValue
        Button { answer.outcome = choice.rawValue } label: {
          Label(choice.label, systemImage: selected ? "checkmark.circle.fill" : "circle")
            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }.buttonStyle(.bordered).accessibilityAddTraits(selected ? .isSelected : [])
      }
      Text("To change your selection, choose another option above. Editing your note keeps the same choice.")
        .font(.footnote)
    case .mix:
      mixPlayback(item.media[0])
      ForEach(form.prompts) { prompt in
        Text(verbatim: prompt.text)
        disposition(prompt.id)
      }
    case .cast:
      if form.studioReader {
        Text("Play each favorite in full, then choose three for private script listening. You can switch readers on any prepared script.")
      } else if form.usesRounds {
        Text("Listen in full to select a voice. Choose Recast to keep favorites and add new voices, up to six total per role.")
          .font(.subheadline)
      } else {
      Text(answer.outcome.isEmpty || answer.outcome == "verify"
        ? "Play a sample in full to unlock Choose. You can change a choice until you submit the ballot."
        : answer.outcome == "recast" ? "Compare the samples here. Choose the roles to recast below."
        : "No choices will be sent. Select Accept my choices below to choose voices again.")
        .font(.subheadline).foregroundStyle(.secondary)
      }
      BallotVoices(form: form, desk: desk, player: player, answer: $answer)
        .id(draftFile)
    }
    if form.usesRounds {
      roundSummary(form)
    } else {
    Divider()
    if form.independent {
      Toggle("I reviewed this independently", isOn: $answer.independent)
    }
    if form.perPrompt {
      let result = form.outcome(answer)
      Text(result == "hold" ? "Review on hold" : result == "changes" ? "Changes requested" :
        "\(answer.picks.count) of \(form.prompts.count) assessed").font(.headline)
    } else if form.kind != .exception {
      LabeledContent("Outcome") {
        Picker("Outcome", selection: $answer.outcome) {
          Text("Select outcome").tag("")
          Text(form.kind == .cast ? "Accept my choices" : "Verify").tag("verify")
          if form.kind == .cast { Text("Recast roles").tag("recast") }
          Text("Request changes").tag("changes")
          Text("Hold").tag("hold")
        }.labelsHidden().pickerStyle(.menu)
      }
      if form.kind == .mix {
        Text(answer.outcome == "changes" ? "Send feedback for a revised edit. This keeps the review on hold." :
          answer.outcome == "hold" ? "Pause the review and explain why." :
          form.independent ? "Verify records your independent account. It doesn’t approve release." :
          "Verify confirms the passages you checked. It doesn’t approve release.").font(.footnote)
      }
    }
    if form.kind == .cast {
      if answer.outcome == "recast" {
        recastOptions(form)
      } else if answer.outcome == "verify" || answer.outcome.isEmpty {
        Text("Your choices").font(.headline)
        ForEach(form.prompts) { role in
          let selected = form.voices(role.id).first { $0.code == answer.picks[role.id] }
          Text(role.text + " — " + (selected?.summary ?? "Choose a voice"))
        }
        Text("Submit one choice for every role. Production receives the selected samples for comparison. No booking or spending is authorized.")
      } else {
        Text(answer.outcome == "changes" ?
          "Request new options and explain what to change. No voice choices will be submitted." :
          "Pause this casting round and explain why. No voice choices will be submitted.")
      }
    }
    if form.outcome(answer) != "verify" || (form.kind != .cuts && form.kind != .cast) {
      let prompt = answer.outcome == "recast" ? "Direction for the new auditions (optional)" :
        form.kind == .exception ? "Your note is required." :
        form.kind == .reading ? "Retell what happened in your own words." :
        form.kind == .mix ? "Describe what you heard and any concerns." : "Explain your assessment."
      Text(prompt)
      TextField("Your response", text: $answer.text, axis: .vertical)
        .textFieldStyle(.roundedBorder).lineLimit(3...12)
      if responseLength > 4000 { Text("Limit your response to 4,000 characters.").foregroundStyle(.orange) }
    }
    if form.response(answer, played: player.completed) == nil {
      Label(requirement(form), systemImage: "info.circle").font(.footnote)
    }
    if form.kind == .exception {
      exceptionSummary(answer.outcome)
      Button("Send decision") { submit() }.buttonStyle(.borderedProminent)
        .disabled(form.response(answer, played: player.completed) == nil)
    } else {
      standardSubmit(form)
    }
  }

  }

  @ViewBuilder private func roundSummary(_ form: DeskCheckpoint) -> some View {
    let choices = answer.round ?? [:]
    let result = form.roundResponse(choices, played: player.completed)
    let recasting = choices.values.contains { $0.new != nil }
    Divider()
    ForEach(form.prompts) { role in
      let choice = choices[role.id]
      let chosen = form.voices(role.id).first { $0.code == choice?.select }
      let kept = (choice?.keep ?? [:]).keys.sorted().joined(separator: ", ")
      let detail = chosen.map { "Selected · " + $0.label } ??
        (choice?.new.map { kept.isEmpty ? "Recast · \($0) new" : "Keep \(kept) · \($0) new" } ?? "Undecided")
      if let group = choice?.readers {
        LabeledContent("Readers · \(group.count) of 3", value: group.joined(separator: ", "))
      } else { LabeledContent(role.text, value: detail) }
    }
    if result == nil {
      Text(form.studioReader ? "Choose three readers after listening, or recast to hear new options." :
        choices.count < form.prompts.count ? "Decide each role before sending." :
        "Replay selected and shortlisted voices in full. Check that notes fit the limits.").font(.footnote)
    }
    Button(recasting ? "Confirm round" : form.studioReader ? "Confirm three readers" : "Confirm selections") { confirmingCast = true }
      .buttonStyle(.borderedProminent).disabled(result == nil)
      .alert("Finish this round?", isPresented: $confirmingCast) {
        Button("Send round") { submit() }
        Button("Keep editing", role: .cancel) {}
      } message: {
        if form.studioReader {
          Text((result?.text ?? "") + (recasting
            ? "\nArchive this round and request a new comparison. Current readers stay available."
            : "\nUse these three for private listening across the library. Episode casting is unchanged."))
        } else {
        Text((result?.text ?? "") + "\nSelections are final." +
          (recasting ? " This round will be archived. Only recast roles return." : "") +
          " No recording, upload, cloning or spending is authorized.")
        }
      }
  }

  @ViewBuilder private func exceptionSummary(_ code: String) -> some View {
    if let choice = DeskCheckpoint.ExceptionOutcome(rawValue: code) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Selected · " + choice.label).font(.headline)
        Text(DeskCheckpoint.ExceptionOutcome.scope).font(.footnote)
      }
    }
  }

  private func standardSubmit(_ form: DeskCheckpoint) -> some View {
    Button(form.kind != .cast ? "Submit review" : answer.outcome == "hold" ? "Submit hold" :
      answer.outcome == "recast" ? "Review recast request" :
      answer.outcome == "changes" ? "Request new options" : "Confirm and send choices") {
      if form.kind == .cast && ["verify", "recast"].contains(answer.outcome) { confirmingCast = true }
      else { submit() }
    }.buttonStyle(.borderedProminent)
      .disabled(form.response(answer, played: player.completed) == nil)
      .alert(answer.outcome == "recast" ? "Request these auditions?" : "Confirm these voices?", isPresented: $confirmingCast) {
        Button(answer.outcome == "recast" ? "Send request" : "Send choices") { submit() }
        Button("Keep editing", role: .cancel) {}
      } message: {
        Text((form.response(answer, played: player.completed)?.text ?? "") +
          (answer.outcome == "recast" ? "\nOther roles are unchanged. No voice selection or spending." :
            "\nThis sends one ballot for all listed roles. You can’t edit it after sending."))
      }
  }

  @ViewBuilder private func recastOptions(_ form: DeskCheckpoint) -> some View {
    Text("Request new auditions").font(.headline)
    Text("Only marked roles get new options. Existing choices and recordings stay in place. No booking, cloning or spending is authorized.")
      .font(.subheadline)
    if form.prompts.count > 1 {
      Button("New designs for all roles") {
        answer.recast = Dictionary(uniqueKeysWithValues: form.prompts.map { ($0.id, "fresh") })
      }
    }
    ForEach(form.prompts) { role in
      VStack(alignment: .leading) {
        Text(role.text).font(.headline)
        Picker(role.text, selection: Binding(
          get: { answer.recast?[role.id] ?? "" },
          set: { choice in
            var draft = answer.recast ?? [:]
            draft[role.id] = choice.isEmpty ? nil : choice
            answer.recast = draft
          }
        )) {
          Text("Keep unchanged").tag("")
          Text("New design").tag("fresh")
          ForEach(form.voices(role.id)) { voice in
            Text("Variation on " + voice.summary).tag("modify:" + voice.code)
          }
        }.pickerStyle(.menu).labelsHidden()
          .accessibilityLabel("New audition for " + role.text)
        if let mode = answer.recast?[role.id], mode.hasPrefix("modify:"),
          let voice = form.voices(role.id).first(where: { mode == "modify:" + $0.code }),
          !player.completed.contains(voice.id) {
          Text("Play " + voice.summary + " for " + role.text + " in full above.")
            .foregroundStyle(.orange).font(.footnote)
        }
      }
    }
  }

  private func requirement(_ form: DeskCheckpoint) -> String {
    if answer.outcome == "recast" {
      if (answer.recast ?? [:]).isEmpty { return "Choose at least one role for a new audition." }
      if form.recastSummary(answer, played: player.completed) == nil {
        return "Check your roles and play each reference in full."
      }
      return "Shorten the audition request before sending."
    }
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

  private func mixPlayback(_ media: DeskItem.Media) -> some View {
    VStack(alignment: .leading) {
      Text("Full mix").font(.headline)
      AuditionTimeline(player: player, key: media.label, url: desk.file(media.file),
        markers: answer.marks.map { Double($0) / 1000 })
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
      if player.completed.contains(media.label) {
        Label("Played in full", systemImage: "checkmark").font(.caption)
      }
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

private struct BallotVoices: View {
  let form: DeskCheckpoint
  @ObservedObject var desk: ProductionDesk
  @ObservedObject var player: DeskAudition
  @Binding var answer: DeskCheckpoint.Answer
  @State private var roleIndex = 0
  @State private var focus = 0
  @State private var loop = false
  @State private var playAll = false

  private var role: DeskItem.Block { form.prompts[roleIndex] }
  private var previous: [String: String] { desk.auditions.kept[form.item.id] ?? [:] }
  private var slate: [DeskCheckpoint.Voice] {
    desk.auditions.playOrder(form, role.id)
  }

  private func select(_ index: Int, start: Bool = true, all: Bool = false) {
    if player.active != nil { player.stop() }
    playAll = all
    focus = index
    let voice = slate[index]
    let url = desk.file(voice.media.file)
    player.issue = nil
    if start { player.toggle(voice.id, url: url) }
    else {
      do { try player.prepare(voice.id, url: url) }
      catch { player.issue = error.localizedDescription }
    }
  }

  private func restoreFocus() {
    let selected = slate.firstIndex { $0.code == (decision?.select ?? answer.picks[role.id]) }
    select(selected ?? 0, start: false)
  }

  private var decision: DeskCheckpoint.VoiceDecision? { answer.round?[role.id] }

  private func update(_ choice: DeskCheckpoint.VoiceDecision) {
    var all = answer.round ?? [:]
    all[role.id] = choice
    answer.round = all
  }

  @ViewBuilder private func roundControls(_ voice: DeskCheckpoint.Voice, _ heard: Bool) -> some View {
    let current = decision
    let chosen = current?.select == voice.code
    let keep = current?.keep ?? [:]
    let carried = keep[voice.code] != nil
    if form.studioReader {
      let group = current?.readers ?? []
      if current?.new == nil {
        let picked = group.contains(voice.code)
        Toggle("Reader " + voice.label + " · " + String(group.count) + " of 3", isOn: Binding(
          get: { picked }, set: { on in
            update(.init(readers: on ? group + [voice.code] : group.filter { $0 != voice.code }))
          })).disabled(!picked && (!heard || group.count >= 3))
        Button("Recast") {
          update(.init(keep: Dictionary(uniqueKeysWithValues: Set(group).map { ($0, "") }),
                       new: 6 - group.count, direction: ""))
        }.buttonStyle(.bordered)
      } else {
        Button("Choose three instead") { update(.init(readers: Array(keep.keys.sorted().prefix(3)))) }
      }
    } else {
    HStack {
      Button(chosen ? "Selected " + voice.label : "Select " + voice.label) {
        update(.init(select: voice.code, clone: false))
      }.disabled(!heard || chosen).buttonStyle(.borderedProminent)
      Button("Recast") { update(.recast) }.disabled(current?.new != nil).buttonStyle(.bordered)
    }
    }
    // Blind labels carry no eligibility evidence. Only expose a previously saved request.
    if chosen && !form.studioReader && current?.clone == true {
      Button("Remove saved clone request") { update(.init(select: voice.code, clone: false)) }
      Text("This draft requests a separate review. It cannot authorize an upload.").font(.footnote)
    }
    if var draft = current, let count = draft.new {
      Toggle("Shortlist " + voice.label, isOn: Binding(
        get: { carried },
        set: { value in
          var next = keep
          if value { next[voice.code] = "" } else { next.removeValue(forKey: voice.code) }
          draft.keep = next
          let requested = count + keep.count == 6 ? 6 - next.count : count
          draft.new = max(form.studioReader ? 3 - next.count : 1, min(requested, 6 - next.count))
          update(draft)
        })).disabled(!carried && (!heard || keep.count >= 5))
      if carried {
        TextField("Refine " + voice.label + " (optional)", text: Binding(
          get: { keep[voice.code] ?? "" },
          set: { draft.keep?[voice.code] = $0; update(draft) }), axis: .vertical)
          .textFieldStyle(.roundedBorder)
        if (keep[voice.code]?.unicodeScalars.count ?? 0) > 240 { Text("Use up to 240 characters.").foregroundStyle(.orange) }
      }
      Stepper("New voices: \(count)", value: Binding(get: { count }, set: {
        draft.new = $0; update(draft)
      }), in: max(1, form.studioReader ? 3 - keep.count : 1)...max(1, 6 - keep.count))
      Text("\(keep.count) kept + \(count) new · \(keep.count + count) of 6").font(.footnote)
      TextField("Direction for new voices (optional)", text: Binding(
        get: { draft.direction ?? "" }, set: { draft.direction = $0; update(draft) }), axis: .vertical)
        .textFieldStyle(.roundedBorder)
      if (draft.direction?.unicodeScalars.count ?? 0) > 400 { Text("Use up to 400 characters.").foregroundStyle(.orange) }
    }
  }

  private func choose(_ voice: DeskCheckpoint.Voice) {
    guard player.completed.contains(voice.id) else { return }
    answer.picks[role.id] = voice.code
    if answer.outcome.isEmpty { answer.outcome = "verify" }
  }

  private func strip(_ voices: [DeskCheckpoint.Voice], range: Range<Int>) -> some View {
    let group = Array(voices[range])
    return VoiceStrip(labels: group.map(\.label), focus: focus - range.lowerBound, playing: player.playing, status: {
      let code = group[$0].code
      if decision?.readers?.contains(code) == true { return .select }
      if form.usesRounds { return decision?.select == code ? .select : decision?.keep?[code] != nil ? .shortlist : .unrated }
      return code == answer.picks[role.id] ? .select : .unrated
    }, heard: { player.completed.contains(group[$0].id) },
       previous: { previous[group[$0].id] }) { index in
      let i = range.lowerBound + index
      if focus == i && player.playing { player.pause() }
      else { select(i) }
    }
  }

  var body: some View {
    let voices = slate
    let voice = voices[min(focus, voices.count - 1)]
    let chosen = answer.picks[role.id] == voice.code
    let heard = player.completed.contains(voice.id)
    let url = desk.file(voice.media.file)
    VStack(alignment: .leading, spacing: 10) {
      if form.prompts.count > 1 {
        Menu {
          ForEach(form.prompts.indices, id: \.self) { i in
            let prompt = form.prompts[i]
            Button {
              player.stop()
              roleIndex = i
              restoreFocus()
            } label: {
              Label(prompt.text, systemImage: answer.picks[prompt.id] == nil && answer.round?[prompt.id] == nil ? "circle" : "checkmark.circle")
            }
          }
        } label: {
          HStack {
            Text(role.text).font(.headline).multilineTextAlignment(.leading)
            Spacer()
            Text("Role \(roleIndex + 1) of \(form.prompts.count)").font(.caption)
            Image(systemName: "chevron.down")
          }.frame(minHeight: 44)
        }.accessibilityHint("Switch roles")
      } else { Text(role.text).font(.headline) }
      let kept = voices.prefix { previous[$0.id] != nil }.count
      if kept > 0 {
        Text("Kept from Round \((form.roundNumber ?? 1) - 1)").font(.subheadline.bold())
        strip(voices, range: 0..<kept)
        if kept < voices.count { Text("New voices").font(.subheadline.bold()) }
      }
      if kept < voices.count { strip(voices, range: kept..<voices.count) }
      HStack {
        Text("Voice " + voice.summary).font(.headline)
        Spacer()
        if heard { Label("Played in full", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary) }
      }
      ReviewTimelineControls(url: url, position: player.position, duration: player.duration,
        playing: player.playing, markers: [],
        toggle: { player.toggle(voice.id, url: url) },
        seek: { player.seek($0, key: voice.id, url: url) },
        voices: VoiceNavigation(all: { select(0, all: true) },
          previous: { select((focus + voices.count - 1) % voices.count) },
          next: { select((focus + 1) % voices.count) }, loop: $loop))
        .id(voice.id)
      if player.skipped && !heard {
        Button("Return to first unheard part", systemImage: "arrow.uturn.backward") { player.resumeUnheard() }
      }
      Divider()
      if form.usesRounds { roundControls(voice, heard) }
      HStack {
        if playAll && player.active != nil {
          Button("Stop queue", systemImage: "stop.fill") { select(focus, start: false) }
        } else if form.prompts.count > 1 {
          Button(roleIndex + 1 < form.prompts.count ? "Next role" : "First role") {
            player.stop()
            roleIndex = (roleIndex + 1) % form.prompts.count
            restoreFocus()
          }.frame(minHeight: 44)
        }
        Spacer()
        if !form.usesRounds {
        Button((chosen ? "Chosen " : "Choose ") + voice.label) { choose(voice) }
          .buttonStyle(.borderedProminent).foregroundStyle(Color.ink)
          .accessibilityLabel("Choose sample " + voice.summary + " for " + role.text)
          .accessibilityAddTraits(chosen ? .isSelected : [])
          .disabled(!heard || chosen || (!answer.outcome.isEmpty && answer.outcome != "verify"))
        }
      }
    }.padding(12).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
      .onAppear { restoreFocus() }
      .onReceive(player.finished) { end in
        guard end.key == voice.id else { return }
        if playAll && focus + 1 < voices.count { select(focus + 1, all: true) }
        else if loop { select(playAll ? 0 : focus, all: playAll) }
        else { playAll = false }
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
