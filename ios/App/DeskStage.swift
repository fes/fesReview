import AVFoundation
import Combine
import SwiftUI
import MediaPlayer

/// Only an explicitly started audio review owns system playback controls.
/// Never send item titles, roles, artwork or file names to the Lock Screen.
@MainActor
final class ReviewTransport {
  private static var current: ReviewTransport?
  var ownsSession: Bool { Self.current === self }

  func activate() throws {
    if let prior = Self.current, prior !== self {
      prior.request(false)
      prior.end()
    }
    Self.current = self
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback)
      try session.setActive(true)
    } catch {
      end()
      throw error
    }
  }

  private var targets = [(MPRemoteCommand, Any)]()
  private var interruptions = Set<AnyCancellable>()
  private var generation = UUID()
  private var update: ((Bool) -> Void)?
  private(set) var playing = false

  func begin(position: Double, duration: Double, control: @escaping (Bool) -> Void) {
    guard ownsSession else { return }
    update = control
    playing = true
    let center = MPRemoteCommandCenter.shared()
    if targets.isEmpty {
      let id = generation
      func register(_ command: MPRemoteCommand, _ play: Bool?) {
        let target = command.addTarget { [weak self] _ in
          Task { @MainActor in
            guard let self, self.generation == id else { return }
            self.request(play ?? !self.playing)
          }
          return .success
        }
        targets.append((command, target))
      }
      register(center.playCommand, true)
      register(center.pauseCommand, false)
      register(center.togglePlayPauseCommand, nil)
      let notices = NotificationCenter.default
      notices.publisher(for: AVAudioSession.interruptionNotification)
        .filter { ($0.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue }
        .merge(with: notices.publisher(for: AVAudioSession.routeChangeNotification)
          .filter { ($0.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue })
        .receive(on: RunLoop.main).sink { [weak self] _ in self?.request(false) }
        .store(in: &interruptions)
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = [
      MPMediaItemPropertyTitle: "Private review",
      MPMediaItemPropertyPlaybackDuration: duration,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
      MPNowPlayingInfoPropertyPlaybackRate: 1.0
    ]
  }
  func request(_ play: Bool) {
    if ownsSession && playing != play { update?(play) }
  }
  func pause(at position: Double) {
    guard ownsSession, !targets.isEmpty else { return }
    playing = false
    let center = MPNowPlayingInfoCenter.default()
    var info = center.nowPlayingInfo ?? [:]
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
    info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
    center.nowPlayingInfo = info
  }
  func end() {
    guard ownsSession else { return }
    Self.current = nil
    generation = UUID()
    for (command, target) in targets { command.removeTarget(target) }
    targets.removeAll()
    interruptions.removeAll()
    update = nil
    playing = false
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}

@MainActor
final class DeskStage: ObservableObject {
  let a = AVPlayer(), b = AVPlayer()
  private func clockTime(_ t: Double) -> CMTime { CMTime(seconds: t, preferredTimescale: 60000) }
  @Published var time = 0.0
  @Published var duration = 0.0
  @Published var playing = false
  @Published var loop = false
  @Published var mode = 0
  @Published var mix = 1.0
  @Published var dx = 0.0
  @Published var dy = 0.0
  @Published var guides = false
  @Published var issue: String?
  @Published var samples = [CGFloat]()
  private var scheduled = 0.0
  init() {
    for player in [a, b] { player.automaticallyWaitsToMinimizeStalling = false }
  }
  let transport = ReviewTransport()
  private(set) var audioOnly = false
  var projection = false
  var files = [URL]()
  var paired: Bool { files.count > 1 }
  var anchor: [String: String] {
    guard !files.isEmpty else { return [:] }
    return [
      "seconds": String(time), "layer": String(mode),
      "file": files[mode == 1 && paired ? 1 : 0].lastPathComponent,
      "opacity": String(mix), "x": String(dx), "y": String(dy),
    ]
  }
  func install(_ files: [URL], kind: String) async {
    guard let first = files.first else { return }
    self.files = files
    audioOnly = kind == "audio" && files.count == 1
    a.audiovisualBackgroundPlaybackPolicy = audioOnly ? .continuesIfPossible : .automatic
    projection = kind == "projection"
    mode = projection ? 2 : 0
    do {
      let one = AVURLAsset(url: first)
      let len = try await one.load(.duration).seconds
      guard len.isFinite, len > 0 else { throw ReviewError("Invalid media length.") }
      a.replaceCurrentItem(with: AVPlayerItem(asset: one))
      var end = len
      if paired {
        let two = AVURLAsset(url: files[1])
        let len2 = try await two.load(.duration).seconds
        guard len2.isFinite, len2 > 0 else { throw ReviewError("Invalid alternate track.") }
        end = min(len, len2)
        b.replaceCurrentItem(with: AVPlayerItem(asset: two))
      }
      let players = paired ? [a, b] : [a]
      for _ in 0..<400 where players.contains(where: { $0.currentItem?.status == .unknown }) {
        try await Task.sleep(for: .milliseconds(25))
      }
      guard players.allSatisfy({ $0.currentItem?.status == .readyToPlay }) else {
        throw ReviewError("The player could not prepare these layers.")
      }
      duration = end
      route()
      if kind == "audio" {
        samples = await Task.detached {
          guard let source = try? AVAudioFile(forReading: first), source.length > 0,
            let buf = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 1024)
          else { return [CGFloat]() }
          var peaks = [CGFloat]()
          for n in 0..<100 {
            source.framePosition = source.length * Int64(n) / 100
            guard (try? source.read(into: buf, frameCount: 1024)) != nil,
              let values = buf.floatChannelData?[0]
            else { break }
            let peak = UnsafeBufferPointer(start: values, count: Int(buf.frameLength)).reduce(
              Float(0)
            ) { max($0, abs($1)) }
            peaks.append(min(1, CGFloat(peak)))
          }
          return peaks
        }.value
      }
    } catch { issue = error.localizedDescription }
  }
  func restore(_ anchor: [String: String]) {
    if let t = Double(anchor["seconds"] ?? ""), t.isFinite, t >= 0 { seek(t) }
    if let m = Int(anchor["layer"] ?? ""), m >= 0, m <= (projection ? 2 : paired ? 1 : 0) {
      mode = m
      route()
    }
    if let v = Double(anchor["opacity"] ?? ""), (0...1).contains(v) { mix = v }
    if let v = Double(anchor["x"] ?? ""), (-0.5...0.5).contains(v) { dx = v }
    if let v = Double(anchor["y"] ?? ""), (-0.5...0.5).contains(v) { dy = v }
  }
  func route() {
    a.isMuted = mode == 1
    b.isMuted = mode != 1
  }
  func leaveForeground() {
    if audioOnly { tick() } else { pause() }
  }
  func close() {
    pause()
    transport.end()
  }
  func pause() {
    if playing && audioOnly { tickPosition() }
    a.pause()
    b.pause()
    playing = false
    transport.pause(at: time)
  }
  func play() {
    guard duration > 0, a.currentItem?.status == .readyToPlay,
      !paired || b.currentItem?.status == .readyToPlay
    else { return }
    if audioOnly {
      do { try transport.activate() } catch { issue = "Couldn’t start review audio. Try again."; return }
    }
    scheduled = ProcessInfo.processInfo.systemUptime
    if time >= duration - 0.01 { time = 0 }
    let start =
      CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(seconds: 0.15, preferredTimescale: 60000)
    for p in paired ? [a, b] : [a] { p.setRate(1, time: clockTime(time), atHostTime: start) }
    playing = true
    if audioOnly {
      transport.begin(position: time, duration: duration) { [weak self] play in
        guard let self else { return }
        if play { self.play() } else { self.pause() }
      }
    }
  }
  private func tickPosition() {
    let position = a.currentTime().seconds
    if position.isFinite && ProcessInfo.processInfo.systemUptime - scheduled > 0.16 {
      time = min(duration, max(0, position))
    }
  }
  func seek(_ t: Double) {
    pause()
    time = min(duration, max(0, t))
    transport.pause(at: time)
    for p in paired ? [a, b] : [a] {
      p.seek(to: clockTime(time), toleranceBefore: .zero, toleranceAfter: .zero)
    }
  }
  func moveEpisode(to position: Double, resume: Bool) {
    guard audioOnly, duration > 0, position.isFinite else { return }
    seek(position)
    if resume && time < duration - 0.01 { play() }
  }
  func tick() {
    guard playing, ProcessInfo.processInfo.systemUptime - scheduled > 0.16 else { return }
    let t = a.currentTime().seconds
    guard t.isFinite else { return }
    time = min(duration, max(0, t))
    if a.error != nil || b.error != nil {
      pause()
      issue = "Playback interrupted. Reopen the item."
    }
    if time >= duration - 0.008 {
      pause()
      if loop {
        seek(0)
        play()
      } else { transport.end() }
    } else if paired && ProcessInfo.processInfo.systemUptime - scheduled > 0.8
      && abs(b.currentTime().seconds - time) > 0.12
    {
      pause()
      issue = "Layers drifted. Resume to realign."
    }
  }
  func snapshot() async throws -> UIImage {
    let pos = time
    let view = mode
    func frame(_ file: URL) async throws -> UIImage {
      let gen = AVAssetImageGenerator(asset: AVURLAsset(url: file))
      gen.appliesPreferredTrackTransform = true
      gen.requestedTimeToleranceBefore = .zero
      gen.requestedTimeToleranceAfter = .zero
      return UIImage(
        cgImage: try await gen.image(at: clockTime(min(pos, max(0, duration - 0.001)))).image)
    }
    guard let file = files.first else { throw ReviewError("Open a movie first.") }
    if view == 1 && paired { return try await frame(files[1]) }
    let first = try await frame(file)
    guard view == 2, paired else { return first }
    let second = try await frame(files[1])
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: first.size, format: format).image { _ in
      let rect = CGRect(origin: .zero, size: first.size)
      first.draw(in: rect)
      second.draw(
        in: rect.offsetBy(dx: dx * rect.width, dy: dy * rect.height), blendMode: .screen, alpha: mix
      )
    }
  }
}

struct DeskStageView: View {
  @ObservedObject var stage: DeskStage
  let item: DeskItem
  let files: [URL]
  var episode = false
  @State private var scrub: Double?
  @State private var resumeAfterDrag = false
  @State private var controls = false
  private let timer = Timer.publish(every: 0.033, on: .main, in: .common).autoconnect()
  var body: some View {
    VStack(spacing: 12) {
      if episode || item.kind == "audio" {
        Canvas { ctx, size in
          for (n, peak) in stage.samples.enumerated() {
            let h = max(2, peak * size.height)
            let x = CGFloat(n) * size.width / 100
            ctx.fill(
              Path(CGRect(x: x, y: (size.height - h) / 2, width: size.width / 140, height: h)),
              with: .color(.accent))
          }
        }.frame(height: episode ? 76 : 128).background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
      } else {
        GeometryReader { g in
          ZStack {
            Color.black
            MovieView(player: stage.a).opacity(stage.mode == 1 ? 0 : 1)
            if stage.paired {
              MovieView(player: stage.b).blendMode(stage.mode == 2 ? .screen : .normal)
                .opacity(stage.mode == 0 ? 0 : stage.mode == 1 ? 1 : stage.mix)
                .offset(
                  x: stage.mode == 2 ? stage.dx * g.size.width : 0,
                  y: stage.mode == 2 ? stage.dy * g.size.height : 0)
            }
            if stage.guides {
              Rectangle().strokeBorder(.yellow, style: StrokeStyle(lineWidth: 1, dash: [5]))
                .padding(5)
              Rectangle().frame(width: 1).foregroundStyle(.yellow.opacity(0.6))
              Rectangle().frame(height: 1).foregroundStyle(.yellow.opacity(0.6))
            }
          }.clipped()
        }.aspectRatio(16 / 9, contentMode: .fit)
      }
      if stage.paired {
        Picker("Source", selection: $stage.mode) {
          Text(item.media[0].label).tag(0)
          Text(item.media[1].label).tag(1)
          if stage.projection { Text("Combined").tag(2) }
        }.pickerStyle(.segmented).onChange(of: stage.mode) { _, _ in stage.route() }
      }
      if episode {
        let position = scrub ?? stage.time
        Slider(value: Binding(get: { min(stage.duration, position) }, set: { scrub = $0 }),
               in: 0...max(stage.duration, 0.01), onEditingChanged: { dragging in
          if dragging {
            resumeAfterDrag = stage.playing
            stage.pause()
          } else {
            stage.moveEpisode(to: scrub ?? stage.time, resume: resumeAfterDrag)
            scrub = nil
          }
        }).accessibilityLabel("Playback position")
          .accessibilityValue(clock(position))
          .accessibilityAdjustableAction { direction in
            stage.moveEpisode(to: stage.time + (direction == .increment ? 10 : -10), resume: stage.playing)
          }
        HStack {
          Text(clock(position))
          Spacer()
          Text(clock(stage.duration))
        }.font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        HStack(spacing: 28) {
          Button { stage.moveEpisode(to: stage.time - 15, resume: stage.playing) } label: {
            Image(systemName: "gobackward.15").frame(width: 44, height: 44)
          }.accessibilityLabel("Rewind 15 seconds")
          Button { stage.playing ? stage.pause() : stage.play() } label: {
            Image(systemName: stage.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 50))
          }.accessibilityLabel(stage.playing ? "Pause" : "Play")
          Button { stage.moveEpisode(to: stage.time + 15, resume: stage.playing) } label: {
            Image(systemName: "goforward.15").frame(width: 44, height: 44)
          }.accessibilityLabel("Forward 15 seconds")
        }.font(.title2).buttonStyle(.borderless).disabled(stage.duration <= 0)
      } else {
      HStack {
        Text(timecode(stage.time)).font(.caption.monospacedDigit())
        Slider(
          value: Binding(get: { stage.time }, set: stage.seek), in: 0...max(0.01, stage.duration))
      }
      HStack(spacing: 24) {
        Button {
          stage.seek(0)
        } label: {
          Image(systemName: "backward.end.fill")
        }
        Button {
          stage.playing ? stage.pause() : stage.play()
        } label: {
          Image(systemName: stage.playing ? "pause.circle.fill" : "play.circle.fill").font(
            .largeTitle)
        }
        Button {
          stage.loop.toggle()
        } label: {
          Image(systemName: "repeat").foregroundStyle(stage.loop ? Color.accent : .secondary)
        }
        Button("Seam") {
          stage.loop = true
          stage.seek(max(0, stage.duration - 1))
          stage.play()
        }
      }.disabled(stage.duration <= 0)
      }
      if stage.projection {
        DisclosureGroup("Alignment", isExpanded: $controls) {
          Toggle("Projector guides", isOn: $stage.guides)
          HStack {
            Text("Brightness")
            Slider(value: $stage.mix)
          }
          HStack {
            Text("Horizontal")
            Slider(value: $stage.dx, in: -0.5...0.5)
          }
          HStack {
            Text("Vertical")
            Slider(value: $stage.dy, in: -0.5...0.5)
          }
          Button("Reset") {
            stage.mix = 1
            stage.dx = 0
            stage.dy = 0
          }
        }.font(.subheadline)
      }
      if let issue = stage.issue { Text(issue).foregroundStyle(.orange) }
    }.task {
      if !episode { await stage.install(files, kind: item.kind) }
    }.onReceive(timer) { _ in if !episode { stage.tick() } }
      .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { event in
        guard let current = stage.a.currentItem,
              event.object as? AVPlayerItem === current, current.status == .readyToPlay,
              stage.duration > 0, stage.a.currentTime().seconds >= stage.duration - 0.05 else { return }
        if stage.audioOnly && !stage.loop { stage.close() }
      }
      .onDisappear { if !episode { stage.close() } }
  }

  private func clock(_ seconds: Double) -> String {
    String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
  }
}
