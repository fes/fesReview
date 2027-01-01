import AVFoundation
import SwiftUI

// Only an explicit owner copy may link to a performance. A blind story has no
// media, scene cues, or lookup by episode title.
struct ScriptRead: Identifiable {
  struct Cue: Identifiable, Equatable {
    let id, text: String
    let spoken: Double?
    let expanded: Double
  }
  let item: DeskItem
  let cues: [Cue]
  var id: String { item.id }
  var scenes: Bool { item.media.count == 2 }

  static func find(_ source: DeskItem, in doc: DeskManifest?, preferred: String? = nil) -> ScriptRead? {
    let options = roster(source, in: doc)
    return options.first { $0.id == preferred } ?? options.first
  }

  static func roster(_ source: DeskItem, in doc: DeskManifest?) -> [ScriptRead] {
    guard source.kind == "direction", !source.isCheckpoint, let doc,
      doc.visibleItems.contains(source), !doc.isArchived(source) else { return [] }
    let requests = doc.requests
    let matches = doc.visibleItems.filter {
      $0.blocks.first?.id == "scriptReadV1" && $0.refs.contains(source.id) && requests[$0.id]?.state == .library
    }
    let options = matches.compactMap { ScriptRead(source, $0) }.sorted { $0.name < $1.name }
    guard options.count <= 3, Set(options.map(\.name)).count == options.count,
      let first = options.first, options.allSatisfy({ $0.cues.map(\.id) == first.cues.map(\.id) &&
        $0.cues.map { $0.spoken == nil } == first.cues.map { $0.spoken == nil } })
    else { return [] }
    return options
  }

  var name: String { item.blocks[0].text }
  func start(at line: String, scenes: Bool) -> Double? {
    guard let anchor = cues.first(where: { $0.id == line }) else { return nil }
    return scenes ? anchor.expanded : anchor.spoken
  }

  init?(_ source: DeskItem, _ copy: DeskItem) {
    guard source.kind == "direction", !source.isCheckpoint, copy.kind == "audio",
      copy.refs.contains(source.id), copy.show == source.show, copy.season == source.season,
      copy.episode == source.episode, copy.revision == source.revision,
      copy.blocks.first?.id == "scriptReadV1", copy.blocks.count > 1,
      [["Spoken"], ["Spoken", "With scenes"]].contains(copy.media.map(\.label)),
      Set(copy.media.map(\.file)).count == copy.media.count,
      copy.media.allSatisfy({ DeskStore.blob($0.file) && $0.file.hasSuffix(".wav") })
    else { return nil }
    var result = [Cue]()
    var position = source.blocks.startIndex
    var last = -1
    var full = -1
    for block in copy.blocks.dropFirst() {
      guard let i = source.blocks[position...].firstIndex(where: { $0.id == block.id }),
        let times = try? JSONDecoder().decode([Int].self, from: Data(block.text.utf8)),
        times.count == 2, times[0] >= -1, times[1] > full, times[1] < 86_400_000,
        full >= 0 || times[1] == 0 else { return nil }
      position = i + 1
      full = times[1]
      if times[0] >= 0 {
        guard times[0] > last, times[0] <= full, last >= 0 || times[0] == 0 else { return nil }
        last = times[0]
      }
      result.append(Cue(id: block.id, text: source.blocks[i].text,
        spoken: times[0] < 0 ? nil : Double(times[0])/1000, expanded: Double(full)/1000))
    }
    guard last >= 0, (copy.media.count == 2) == result.contains(where: { $0.spoken == nil }),
      copy.media.count == 2 || result.allSatisfy({ $0.spoken == $0.expanded }) else { return nil }
    cues = result
    item = copy
  }

  func index(_ time: Double, scenes: Bool) -> Int {
    cues.lastIndex { (scenes ? $0.expanded : $0.spoken ?? .infinity) <= time }
      ?? cues.firstIndex { $0.spoken != nil } ?? 0
  }

  // Retain position in the spoken line. Leaving a description resumes
  // at the next line. An opening description is opt-in even after a restart.
  func mapped(_ time: Double, to scenes: Bool, duration: Double) -> Double {
    if time == 0 { return 0 }
    let i = index(time, scenes: !scenes)
    let cue = cues[i]
    if scenes { return min(duration, cue.expanded + time - (cue.spoken ?? time)) }
    if let start = cue.spoken { return min(duration, start + time - cue.expanded) }
    return cues.dropFirst(i+1).compactMap(\.spoken).first ?? duration
  }
}

struct ScriptListener: View {
  @ObservedObject var desk: ProductionDesk
  let source: DeskItem
  @State var performance: ScriptRead
  @State private var pendingLine: String?
  @State private var restart = false
  let note: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var tracks = [AVAudioPlayer]()
  @State private var scenes = false
  @State private var speed: Float = 1
  @State private var playing = false
  @State private var time = 0.0
  @State private var failure = false
  private var player: AVAudioPlayer? { scenes ? tracks.last : tracks.first }
  private var current: Int { performance.index(time, scenes: scenes) }
  private var bookmark: String { "scriptRead." + (desk.doc?.id ?? "") + "." + performance.id }
  private var roster: [ScriptRead] { ScriptRead.roster(source, in: desk.doc) }
  private var valid: Bool { roster.contains { $0.item == performance.item } }

  var body: some View {
    NavigationStack {
      VStack {
        if valid {
          Menu {
            ForEach(roster) { option in
              Button {
                guard option.id != performance.id else { return }
                let line = pendingLine ?? performance.cues[current].id
                restart = playing
                pause()
                tracks = []
                pendingLine = line
                failure = false
                time = 0
                performance = option
                UserDefaults.standard.set(option.id, forKey: "scriptVoice." + source.id)
              } label: {
                Label(option.name, systemImage: option.id == performance.id ? "checkmark" : "person.wave.2")
              }
            }
          } label: { Label(performance.name, systemImage: "chevron.up.chevron.down") }
          .accessibilityHint("Change reader at this line")
        }
        if failure || !valid {
          Text("This reading is unavailable. Return to the script or sync to try again.").padding()
        } else if let audio = player {
          if performance.scenes {
            Toggle("Include scene descriptions", isOn: Binding(get: { scenes }, set: change))
              .padding(.horizontal)
          }
          lines
          Slider(value: Binding(get: { time }, set: seek), in: 0...audio.duration)
            .accessibilityLabel("Reading position").padding(.horizontal)
          HStack {
            Text(clock(time) + " / " + clock(audio.duration)).monospacedDigit()
            Spacer()
            Picker("Speed", selection: $speed) {
              ForEach([Float(0.75),1,1.25,1.5,2], id: \.self) { n in Text(String(n) + "×").tag(n) }
            }.onChange(of: speed) { _, value in player?.rate = value }
          }.padding(.horizontal)
          HStack(spacing: 24) {
            Button("Back 15 seconds", systemImage: "gobackward.15") { seek(time - 15) }
            Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
              if playing { pause() } else { play() }
            }.buttonStyle(.borderedProminent)
            Button("Forward 15 seconds", systemImage: "goforward.15") { seek(time + 15) }
          }.font(.title2).labelStyle(.iconOnly)
          Button("Add note", systemImage: "square.and.pencil") {
            pause()
            note(performance.cues[current].id)
            dismiss()
          }.padding(.vertical, 8)
        } else { ProgressView("Preparing reading…") }
      }
      .navigationTitle("Listen · R" + String(source.revision))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("Done") { dismiss() } }
    }
    .task(id: performance.id) { await open() }
    .onChange(of: valid) { _, ok in if !ok { pause(); tracks = [] } }
    .onDisappear { pause(); tracks = [] }
  }

  private var lines: some View {
    ScrollViewReader { scroll in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 4) {
          ForEach(performance.cues) { cue in
            if scenes || cue.spoken != nil {
              Button {
                seek(scenes ? cue.expanded : cue.spoken ?? 0)
                play()
              } label: {
                Text(cue.text).font(.system(.body, design: .serif)).italic(cue.spoken == nil)
                  .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                  .background(performance.cues[current].id == cue.id ? Color.accentColor.opacity(0.18) : .clear,
                              in: RoundedRectangle(cornerRadius: 8))
              }.buttonStyle(.plain).id(cue.id)
                .accessibilityAddTraits(performance.cues[current].id == cue.id ? .isSelected : [])
            }
          }
        }.padding(.horizontal)
      }.onChange(of: current, initial: true) { _, i in scroll.scrollTo(performance.cues[i].id, anchor: .center) }
    }
  }

  private func clock(_ seconds: Double) -> String {
    String(format: "%d:%02d", Int(seconds)/60, Int(seconds)%60)
  }
  private func seek(_ seconds: Double) {
    guard let audio = player else { return }
    time = max(0, min(audio.duration, seconds))
    audio.currentTime = time
    if time >= audio.duration { pause() }
  }
  private func change(_ value: Bool) {
    let resume = playing
    pause()
    scenes = value
    seek(performance.mapped(time, to: value, duration: player?.duration ?? 0))
    if resume { play() }
  }
  private func play() {
    guard valid, let audio = player else { return }
    if time >= audio.duration { seek(0) }
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .spokenAudio)
      try session.setActive(true)
      audio.rate = speed
      playing = audio.play()
      failure = !playing
    } catch { failure = true }
  }
  private func save() {
    guard let base = tracks.first else { return }
    let value = scenes ? performance.mapped(time, to: false, duration: base.duration) : time
    UserDefaults.standard.set(value >= base.duration ? 0 : value, forKey: bookmark)
  }
  private func pause() {
    player?.pause()
    playing = false
    save()
  }
  private func open() async {
    let target = performance.id
    if !desk.available(performance.item) { await desk.open(performance.item, navigate: false) }
    guard !Task.isCancelled, performance.id == target else { return }
    guard valid, desk.available(performance.item) else { failure = true; return }
    do {
      let files = performance.item.media.map { desk.file($0.file) }
      try await Task.detached {
        for file in files {
          let source = try Source.identify(Review.regularFile(file), name: file.lastPathComponent)
          guard source.sha256 + ".wav" == file.lastPathComponent else { throw ReviewError("Changed audio") }
        }
      }.value
      guard !Task.isCancelled, performance.id == target, valid else { return }
      let prepared = try files.map { url in
        let audio = try AVAudioPlayer(contentsOf: url)
        audio.enableRate = true
        guard audio.duration.isFinite, audio.duration > 0, audio.prepareToPlay() else { throw ReviewError("Invalid reading") }
        return audio
      }
      guard performance.cues.allSatisfy({ ($0.spoken ?? 0) < prepared[0].duration &&
        $0.expanded < (prepared.last?.duration ?? 0) }) else { throw ReviewError("Changed timing") }
      tracks = prepared
      if let line = pendingLine {
        seek(performance.start(at: line, scenes: scenes) ?? 0)
        pendingLine = nil
        if restart { restart = false; play() }
      } else { seek(UserDefaults.standard.double(forKey: bookmark)) }
      var ticks = 0
      while !Task.isCancelled {
        try await Task.sleep(for: .milliseconds(100))
        guard playing, let audio = player else { continue }
        if audio.isPlaying { time = audio.currentTime }
        else {
          if time + 0.4 >= audio.duration { time = audio.duration }
          pause()
        }
        ticks += 1
        if ticks % 25 == 0 { save() }
      }
    } catch is CancellationError {} catch { if performance.id == target { failure = true } }
  }
}
