import AVFoundation
import SwiftUI

// Only play the independent voice asset. A look's compatibility movie can
// contain a completely different voice and must never enter this mix.
@MainActor
final class CastingAudio: ObservableObject {
    @Published var focus = 0
    @Published var playing = false
    @Published var loop = false
    @Published var position = 0.0
    @Published var error: String?
    private var player: AVAudioPlayer?
    private var task: Task<Void, Never>?

    private var playlist = [Int]()
    private var cursor = 0

    func stop() {
        pause()
        playlist = []
        cursor = 0
        position = 0
    }

    func pause() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        playing = false
    }

    func play(_ order: [Int], in project: EditTimeline, round: CastingRound, cue: Int?) {
        guard let first = order.first else { return }
        stop()
        playlist = order
        focus = first
        position = round.range(first, cue).lowerBound
        resume(in: project, round: round, cue: cue)
    }

    func seek(_ seconds: Double, in project: EditTimeline, round: CastingRound, cue: Int?) {
        guard seconds.isFinite else { return }
        let wasPlaying = playing
        pause()
        let bounds = round.range(focus, cue)
        position = min(bounds.upperBound, max(bounds.lowerBound, seconds))
        if wasPlaying && position < bounds.upperBound { resume(in: project, round: round, cue: cue) }
    }

    func resume(in project: EditTimeline, round: CastingRound, cue: Int?) {
        guard let group = round.voices, !playing else { return }
        if playlist.isEmpty { playlist = [focus]; cursor = 0 }
        let bounds = round.range(focus, cue)
        if !bounds.contains(position) { position = bounds.lowerBound }
        error = nil
        playing = true
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                while !Task.isCancelled, let self, self.playlist.indices.contains(self.cursor) {
                    let index = self.playlist[self.cursor]
                    let range = round.range(index, cue)
                    let take = project.shots[group].takes[index]
                    guard let voice = take.voice else { throw ReviewError("Missing audition recording.") }
                    let source = try AVAudioPlayer(contentsOf: voice.url)
                    let offset = take.voiceStart
                    source.currentTime = offset + self.position
                    guard source.currentTime < source.duration, source.play()
                    else { throw ReviewError("Couldn’t play " + take.label) }
                    self.player = source
                    while source.isPlaying && source.currentTime - offset < range.upperBound {
                        self.position = max(range.lowerBound, source.currentTime - offset)
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    try Task.checkCancellation()
                    source.stop()
                    self.cursor += 1
                    if self.cursor == self.playlist.count {
                        if !self.loop { self.stop(); return }
                        self.cursor = 0
                    }
                    self.focus = self.playlist[self.cursor]
                    self.position = round.range(self.focus, cue).lowerBound
                }
            } catch is CancellationError {
                return
            } catch {
                self?.error = error.localizedDescription
                self?.stop()
            }
        }
    }
}

private struct CastingArt: View {
    let take: AuditionTake
    let pose: Int?
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if failed {
                Label("Image unavailable", systemImage: "photo")
            } else { ProgressView() }
        }
        .aspectRatio(pose == nil ? 16.0 / 9 : 8.0 / 9, contentMode: .fit)
        .task(id: take.id + String(pose ?? -1)) {
            image = nil
            failed = false
            do {
                image = try await CastingRound.art(take, pose: pose)
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

extension CastingRound {
    static func art(_ take: AuditionTake, pose: Int?) async throws -> UIImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: take.media.url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 2560, height: 2560)
        let frame = try await generator.image(at: CMTime(seconds: take.start, preferredTimescale: 60000)).image
        try Task.checkCancellation()
        guard let pose else { return UIImage(cgImage: frame) }
        let width = frame.width / 2
        guard let half = frame.cropping(to: CGRect(x: pose * width, y: 0, width: width, height: frame.height))
        else { throw ReviewError("Couldn’t display this pose.") }
        return UIImage(cgImage: half)
    }
}

struct CastingView: View {
    @ObservedObject var p: TimelinePlayer
    let round: CastingRound
    let close: () -> Void
    var submit: (() -> Void)? = nil
    var historical = false
    @StateObject private var audio = CastingAudio()
    @Environment(\.scenePhase) private var phase
    @State private var ballot: CastingBallot?
    @State private var restoring = true
    @State private var look = 0
    @State private var pose = 0
    @State private var cue: Int?
    @State private var note: CastingTarget?
    @State private var editing: CastingBallot.Choice?
    @State private var reason = ""
    @State private var enlarged = false
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    @State private var focus = 0
    @State private var alternate: Int?
    @State private var editingField: String?
    @State private var compactProfile = false

    private func characterMenu(_ index: Int, secondary: Bool = false) -> some View {
        Menu {
            ForEach(round.characters.indices, id: \.self) { i in
                if !secondary || i != focus {
                    Button {
                        if secondary {
                            alternate = i
                        } else {
                            if i == alternate { alternate = focus }
                            focus = i
                        }
                    } label: {
                        let c = round.characters[i]
                        let status = ballot?.choices.first { $0.id == c.id }?.status
                        Label(c.label, systemImage: i == index ? "checkmark" : status?.icon ?? "person")
                    }
                }
            }
        } label: {
            Label(round.characters[index].label, systemImage: "chevron.down")
                .font(.subheadline.bold()).frame(minHeight: 40)
        }.disabled(round.characters.count == 1)
    }

    private func characterDecision(_ index: Int) -> some View {
        let c = round.characters[index]
        let row = ballot?.choices.first { $0.id == c.id }
        return HStack {
            Menu {
                ForEach(CastingVote.allCases, id: \.self) { vote in
                    Button {
                        update(c.id, vote: vote)
                    } label: {
                        Label(vote == .retake ? "Request revision" : vote.title, systemImage: vote.icon)
                    }
                }
            } label: {
                let vote = row?.status ?? .unrated
                Label(
                    vote == .unrated
                        ? "Decide" : vote == .retake ? "Revise" : vote == .select ? "Selected" : vote.title,
                    systemImage: vote == .unrated ? "chevron.down.circle" : vote.icon)
            }.accessibilityLabel("Decide on " + c.label)
            Spacer()
            Button {
                audio.stop()
                editingField = nil
                reason = row?.reason ?? ""
                editing = row
            } label: {
                Image(systemName: "square.and.pencil").frame(width: 38, height: 44)
            }
            .accessibilityLabel("Reason for " + c.label)
        }.font(.subheadline.bold()).disabled(row == nil)
    }

    private func trait(_ key: String, _ index: Int) -> some View {
        let c = round.characters[index]
        let row = ballot?.choices.first { $0.id == c.id }
        let text = row?.annotations?[key]
        return VStack(alignment: .leading, spacing: 4) {
            if let value = c.fields[key] {
                Text(value).textSelection(.enabled)
                if let text { Text(text).foregroundStyle(Color.accent).font(.callout) }
                Button {
                    audio.stop()
                    editingField = key
                    reason = text ?? ""
                    editing = row
                } label: {
                    Label(text == nil ? "Annotate" : "Edit note", systemImage: "text.bubble").font(.footnote).frame(
                        minHeight: 38)
                }.accessibilityLabel(
                    (text == nil ? "Annotate " : "Edit note for ") + CharacterProfile.title(key) + " on " + c.label
                )
                .disabled(row == nil)
            } else {
                Text("Unspecified").italic().foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var descriptions: some View {
        let indices = [focus] + (alternate.map { [$0] } ?? [])
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Character").font(.headline)
                Spacer()
                if round.characters.count > 1 {
                    Button(alternate == nil ? "Compare" : "Done", systemImage: "rectangle.split.2x1") {
                        compactProfile = false
                        alternate = alternate == nil ? (focus + 1) % round.characters.count : nil
                    }
                }
                if !looks.isEmpty || !voices.isEmpty {
                    Button {
                        compactProfile.toggle()
                    } label: {
                        Image(systemName: compactProfile ? "chevron.down" : "chevron.up").frame(width: 40, height: 40)
                    }.accessibilityLabel(compactProfile ? "Show character" : "Collapse character")
                }
            }.font(.subheadline.bold())
            if compactProfile {
                characterMenu(focus)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 0) {
                            characterMenu(index, secondary: index != focus)
                            characterDecision(index)
                            if let row = ballot?.choices.first(where: { $0.id == round.characters[index].id }),
                                !row.reason.isEmpty
                            {
                                Text(row.reason).font(.footnote).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(CharacterProfile.keys, id: \.self) { key in
                    if indices.contains(where: { round.characters[$0].fields[key] != nil }) {
                        Divider()
                        Text(CharacterProfile.title(key)).font(.subheadline.bold()).foregroundStyle(.secondary)
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(indices, id: \.self) { i in trait(key, i) }
                        }
                    }
                }
            }
        }.padding(12).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private var previewDescription: some View {
        VStack(alignment: .leading, spacing: 4) {
            characterMenu(focus)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(CharacterProfile.keys, id: \.self) { key in
                        if let value = round.characters[focus].fields[key] {
                            Text(CharacterProfile.title(key)).font(.caption.bold()).foregroundStyle(.secondary)
                            Text(value).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }.frame(maxHeight: looks.isEmpty ? .infinity : 150)
        }
    }

    private var voices: [AuditionTake] { round.voices.map { p.project.shots[$0].takes } ?? [] }
    private var looks: [AuditionTake] { round.looks.map { p.project.shots[$0].takes } ?? [] }
    private var shortlist: [Int] {
        voices.indices.filter { i in
            let vote = ballot?.choice(voices[i])?.status
            return vote == .select || vote == .shortlist
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { audio.stop(); close() } label: {
                    Image(systemName: "chevron.left").frame(width: 38, height: 44)
                }.accessibilityLabel("Back to library")
                VStack(alignment: .leading) {
                    Text(round.role).font(.headline).lineLimit(1)
                    Text("Casting · " + p.project.locationLabel).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !historical { FeedbackButton(p: p, beforeOpen: audio.stop) }
            }.padding(.horizontal, 6)
            ScrollView {
                VStack(spacing: 14) {
                    if historical { Label("Earlier audition · Listen only", systemImage: "clock.arrow.circlepath") }
                    if !round.characters.isEmpty { descriptions.disabled(historical) }
                    if let group = round.looks { gallery(group).disabled(historical) }
                    if let group = round.voices { listening(group) }
                    if !historical { summary }
                }.frame(maxWidth: 840).padding(12).frame(maxWidth: .infinity)
            }.disabled(restoring)
        }
        .background(Color.ink)
        .task {
            guard restoring else { return }
            defer { if !Task.isCancelled { restoring = false } }
            do {
                let project = p.project
                let saved = try await BackgroundTransfer.run("Read casting ballot") { try CastingBallot.read(project) }
                try Task.checkCancellation()
                ballot = saved
                #if REVIEW_SMOKE && targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["REVIEW_CHAR_COMPARE"] == "1", round.characters.count > 1 {
                        alternate = 1
                    }
                #endif
                focus =
                    round.characters.firstIndex { c in saved.choices.contains { $0.id == c.id && $0.status == .select }
                    } ?? 0
                if let current = alternate, current == focus, round.characters.count > 1 {
                    alternate = (focus + 1) % round.characters.count
                }
                look = looks.firstIndex { saved.choice($0)?.status == .select } ?? 0
                audio.focus = voices.firstIndex { saved.choice($0)?.status == .select } ?? 0
            } catch { if !Task.isCancelled { audio.error = error.localizedDescription } }
        }
        .onDisappear { audio.stop() }
        .onChange(of: phase) { _, value in if value != .active { audio.pause() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in audio.pause() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
            if event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                audio.pause()
            }
        }
        .fullScreenCover(item: $note) { target in
            ProjectNotesView(castingTarget: target, p: p).interactiveDismissDisabled()
        }
        .sheet(item: $editing) { row in
            NavigationStack {
                TextEditor(text: $reason).padding()
                    .navigationTitle(row.label + " · " + (editingField.map(CharacterProfile.title) ?? "Reason"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = nil } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                if update(row.id, reason: reason, field: editingField) { editing = nil }
                            }
                                .disabled(reason.unicodeScalars.count > 4096)
                        }
                    }
            }.presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $enlarged, onDismiss: audio.stop) { preview }
        .alert("Casting", isPresented: .constant(audio.error != nil && !enlarged)) {
            Button("OK") { audio.error = nil }
        } message: { Text(audio.error ?? "") }
    }

    private var summary: some View {
        VStack(spacing: 6) {
            if let ballot {
                let selected = ballot.choices.filter { $0.status == .select }.map(\.label)
                if let count = ballot.newVoices {
                    Text("Recast · \(shortlist.count) kept + \(count) new").font(.subheadline.bold())
                }
                if ballot.newVoices == nil || !selected.isEmpty {
                    Text(selected.isEmpty ? "No selections yet" : "Selected · " + selected.joined(separator: " + "))
                        .font(.subheadline.bold())
                }
                if let submit {
                    Button(voices.isEmpty ? "Send ballot" : "Send round") { audio.stop(); submit() }
                        .disabled(p.working || (!voices.isEmpty && ballot.newVoices == nil && !voices.contains { ballot.choice($0)?.status == .select }))
                    Text("Send once when ready. Playback alone never chooses a voice.").font(.footnote)
                } else {
                Text("Share the feedback ZIP to return this round.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            } else { Text("Ballot unavailable").foregroundStyle(.secondary) }
        }.padding(.bottom)
    }

    @discardableResult
    private func update(_ id: String, vote: CastingVote? = nil, reason: String? = nil, field: String? = nil) -> Bool {
        guard let old = ballot else { return false }
        var next = old
        if let field {
            next.annotate(id, field: field, text: reason ?? "")
        } else {
            next.update(id, vote: vote, reason: reason)
        }
        do {
            let transfer = BackgroundTransfer.hold("Save casting ballot")
            defer { transfer.finish() }
            try next.save(p.project, replacing: old)
            ballot = next
            return true
        } catch { audio.error = error.localizedDescription; return false }
    }

    private func badge(_ take: AuditionTake) -> some View {
        Group {
            if let status = ballot?.choice(take)?.status, status != .unrated {
                Image(systemName: status.icon).font(.caption).accessibilityLabel(status.title)
            }
        }
    }

    private func decisions(_ group: Int, _ i: Int) -> some View {
        let take = p.project.shots[group].takes[i]
        let row = ballot?.choice(take)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(CastingVote.allCases, id: \.self) { vote in
                        Button { update(take.id, vote: vote) } label: {
                            Label(vote.title, systemImage: vote.icon)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        badge(take)
                        Text(row?.status == .unrated ? "Decide" : row?.status.title ?? "Decide")
                        Image(systemName: "chevron.down").font(.caption2)
                    }.frame(minHeight: 40)
                }.disabled(row == nil)
                Spacer()
                Button {
                    audio.stop()
                    reason = row?.reason ?? ""
                    editingField = nil
                    editing = row
                } label: { Label("Reason", systemImage: "pencil").frame(minHeight: 40) }.disabled(row == nil)
                Button {
                    let seconds = group == round.voices ? (max(audio.position, round.range(i, cue).lowerBound)) : 0
                    audio.stop()
                    note = CastingTarget(shot: group, take: i, seconds: seconds)
                } label: { Label("Notes", systemImage: "text.bubble").frame(minHeight: 40) }
            }.font(.subheadline.weight(.medium))
            if let row, !row.reason.isEmpty { Text(row.reason).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var poses: some View {
        if !round.poses.isEmpty {
            Picker("Pose", selection: $pose) {
                ForEach(round.poses.indices, id: \.self) { i in Text(round.poses[i]).tag(i) }
            }.pickerStyle(.segmented)
        }
    }

    private func gallery(_ group: Int) -> some View {
        VStack(spacing: 9) {
            HStack {
                Text("Looks").font(.headline)
                Spacer()
                Button {
                    audio.stop()
                    zoom = 1
                    enlarged = true
                } label: {
                    Label(
                        voices.isEmpty && round.characters.isEmpty ? "Enlarge" : "Try together",
                        systemImage: "arrow.up.left.and.arrow.down.right")
                }.font(.subheadline.bold())
            }
            poses
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: min(3, looks.count)), spacing: 10) {
                ForEach(looks.indices, id: \.self) { i in
                    Button { look = i } label: {
                        VStack(spacing: 5) {
                            CastingArt(take: looks[i], pose: round.poses.isEmpty ? nil : pose)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(i == look ? Color.accent : Color.clear, lineWidth: 3))
                            HStack(spacing: 3) { Text(looks[i].label); badge(looks[i]) }.font(.caption.bold())
                        }.foregroundStyle(i == look ? Color.accent : .white)
                    }.accessibilityAddTraits(i == look ? .isSelected : [])
                }
            }
            decisions(group, look)
        }.padding(12).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private func play(_ indices: [Int]) { audio.play(indices, in: p.project, round: round, cue: cue) }

    private var voiceButtons: some View {
        VoiceStrip(labels: voices.map { $0.label.replacingOccurrences(of: "Voice ", with: "") },
                   focus: audio.focus, playing: audio.playing, status: { ballot?.choice(voices[$0])?.status ?? .unrated }) { i in
            if i == audio.focus && audio.playing { audio.pause() } else { play([i]) }
        }
    }

    @ViewBuilder private var transport: some View {
        let i = audio.focus
        let take = voices[i]
        let range = round.range(i, cue)
        if let file = take.voice?.url {
            ReviewTimelineControls(url: file, position: max(0, audio.position - range.lowerBound),
                duration: range.upperBound - range.lowerBound, playing: audio.playing, markers: [],
                toggle: {
                    if audio.playing { audio.pause() }
                    else { audio.resume(in: p.project, round: round, cue: cue) }
                }, seek: { audio.seek(range.lowerBound + $0, in: p.project, round: round, cue: cue) },
                voices: VoiceNavigation(all: { play(Array(voices.indices)) },
                    previous: { play([(i + voices.count - 1) % voices.count]) },
                    next: { play([(i + 1) % voices.count]) }, loop: $audio.loop),
                offset: take.voiceStart + range.lowerBound)
                .id(take.id)
        }
    }

    private func voteButton(_ vote: CastingVote, take: AuditionTake) -> some View {
        let active = ballot?.choice(take)?.status == vote
        return Button {
            update(take.id, vote: active ? .unrated : vote)
        } label: {
            Label(active && vote == .select ? "Selected" : vote.title, systemImage: vote.icon)
                .frame(minHeight: 44).padding(.horizontal, 3)
                .background(active ? Color.accent.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 10))
        }.accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityHint(active ? "Clear this decision" : "Save this decision")
    }

    private func voiceDecision(_ take: AuditionTake, new: Int? = nil, keep: Bool? = nil, clone: Bool? = nil) {
        guard let old = ballot, let choice = old.choice(take) else { return }
        var next = old
        next.decideVoice(choice.id, group: choice.shot_id, recast: new, keep: keep, clone: clone)
        do {
            try next.save(p.project, replacing: old)
            ballot = next
        } catch { audio.error = error.localizedDescription }
    }

    private func voiceDecisions(_ group: Int, _ i: Int) -> some View {
        let take = voices[i]
        let row = ballot?.choice(take)
        let chosen = row?.status == .select
        let kept = row?.status == .shortlist
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(chosen ? "Selected" : "Select") { voiceDecision(take) }
                    .disabled(chosen || row == nil).buttonStyle(.borderedProminent)
                Button("Recast") { voiceDecision(take, new: 3) }
                    .disabled(row == nil || ballot?.newVoices != nil).buttonStyle(.bordered)
            }
            if chosen {
                Toggle("Request an ElevenLabs clone review if local", isOn: Binding(
                    get: { ballot?.cloneIfLocal == true }, set: { voiceDecision(take, clone: $0) }))
                Text("No upload or spending is authorized.").font(.footnote)
            }
            if let number = ballot?.newVoices {
                Toggle("Shortlist " + take.label, isOn: Binding(
                    get: { kept }, set: { voiceDecision(take, new: number, keep: $0) }))
                    .disabled(!kept && shortlist.count >= 5)
                Stepper("New voices: \(number)", value: Binding(get: { number },
                    set: { voiceDecision(take, new: $0) }), in: 1...max(1, 6 - shortlist.count))
                Text("\(shortlist.count) kept + \(number) new · \(shortlist.count + number) of 6")
                    .font(.footnote)
                if kept {
                    Button("Refinement note", systemImage: "pencil") {
                        audio.stop()
                        editingField = nil
                        reason = row?.reason ?? ""
                        editing = row
                    }
                }
                if !shortlist.isEmpty { Button("Play shortlist") { play(shortlist) } }
            }
            if let row, !row.reason.isEmpty {
                Button {
                    audio.stop()
                    editingField = nil
                    reason = row.reason
                    editing = row
                } label: {
                    Label(take.label + " · " + row.reason, systemImage: "pencil")
                        .font(.footnote).multilineTextAlignment(.leading).frame(minHeight: 44)
                }.accessibilityHint("Edit reason")
            }
        }
    }

    private var cuePicker: some View {
        Menu {
            Button("Full read") { audio.stop(); cue = nil }
            if round.timed {
                ForEach(round.cues.indices, id: \.self) { i in
                    Button("\(i + 1) · " + round.cues[i].text) { audio.stop(); cue = i }
                }
            }
        } label: {
            Label(cue.map { "Line \($0 + 1)" } ?? "Full read", systemImage: "chevron.down")
                .font(.subheadline.bold()).frame(minHeight: 36)
        }.disabled(!round.timed)
    }

    private func listening(_ group: Int) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            voiceButtons
            HStack {
                Text(voices[audio.focus].label).font(.headline)
                if looks.isEmpty && !round.characters.isEmpty {
                    Button("Try together") { audio.stop(); enlarged = true }.font(.subheadline.bold())
                }
                Spacer()
                cuePicker
            }
            if let cue { Text(round.cues[cue].text).font(.subheadline) }
            else if !round.cues.isEmpty {
                DisclosureGroup(p.project.raw.info["casting"] == nil ? "Lines" : "Script") {
                    ForEach(round.cues, id: \.id) { line in
                        Text(line.text).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                    }
                }.font(.subheadline)
            }
            transport
            Divider()
            if !historical { voiceDecisions(group, audio.focus) }
        }.padding(12).background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private var preview: some View {
        VStack(spacing: 12) {
            HStack {
                Text(
                    ([looks.isEmpty ? nil : looks[look].label, voices.isEmpty ? nil : voices[audio.focus].label])
                        .compactMap { $0 }.joined(separator: " + ")
                ).font(.headline)
                Spacer()
                Button("Done") { enlarged = false }
            }
            if !round.characters.isEmpty { previewDescription }
            if !looks.isEmpty {
                poses
            GeometryReader { g in
                let factor = min(5, max(1, zoom * pinch))
                ScrollView([.horizontal, .vertical]) {
                    CastingArt(take: looks[look], pose: round.poses.isEmpty ? nil : pose)
                        .frame(width: g.size.width * factor, height: g.size.height * factor)
                }
                .simultaneousGesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                    .onEnded { value in zoom = min(5, max(1, zoom * value.magnification)) })
                .onTapGesture(count: 2) { zoom = zoom == 1 ? 2 : 1 }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(looks.indices, id: \.self) { i in
                        Button(looks[i].label) { look = i }.buttonStyle(.bordered)
                            .tint(look == i ? Color.accent : .secondary)
                    }
                }
            }
            }
            if !voices.isEmpty {
                voiceButtons
                cuePicker
                transport
            }
            if let error = audio.error { Text(error).foregroundStyle(.red) }
        }.padding().background(Color.ink)
    }
}
