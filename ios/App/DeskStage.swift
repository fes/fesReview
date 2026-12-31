import Accelerate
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
  var markers: [Double] = []
  @State private var controls = false
  private let timer = Timer.publish(every: 0.033, on: .main, in: .common).autoconnect()
  var body: some View {
    VStack(spacing: 12) {
      if !episode && item.kind != "audio" {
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
      if let source = stage.mode == 1 ? files.dropFirst().first : files.first {
        ReviewTimelineControls(url: source, position: stage.time, duration: stage.duration,
          playing: stage.playing, markers: markers,
          toggle: { stage.playing ? stage.pause() : stage.play() },
          seek: { seconds in
            let resume = stage.playing
            stage.seek(seconds)
            if resume && stage.time < stage.duration - 0.01 { stage.play() }
          })
          .disabled(stage.duration <= 0)
      }
      if !episode {
        HStack {
          Button(stage.loop ? "Stop looping" : "Loop", systemImage: "repeat") {
            stage.loop.toggle()
          }
          Button("Preview loop point") {
            stage.loop = true
            stage.seek(max(0, stage.duration - 1))
            stage.play()
          }.accessibilityHint("Plays from the last second and repeats from the beginning.")
        }.buttonStyle(.borderless).disabled(stage.duration <= 0)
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
}

// Decode the local audio track a buffer at a time. The preview never drives
// playback or counts as having heard a sample. Silent video keeps its timeline.
enum ReviewWaveform {
  nonisolated static func peaks(_ url: URL, bins: Int = 160, through: Double? = nil) async -> [Float] {
    guard url.isFileURL, (1...2048).contains(bins), !Task.isCancelled else { return [] }
    let work = Task.detached(priority: .utility) { () -> [Float] in
      let asset = AVURLAsset(url: url)
      guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
        let length = try? await asset.load(.duration).seconds,
        let reader = try? AVAssetReader(asset: asset) else { return [] }
      let end = min(length, through ?? length)
      guard end.isFinite, end > 0, !Task.isCancelled else { return [] }
      let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
      ])
      guard reader.canAdd(output) else { return [] }
      reader.add(output)
      reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: end, preferredTimescale: 60000))
      guard reader.startReading() else { return [] }
      defer { if reader.status == .reading { reader.cancelReading() } }
      var peaks = [Float](repeating: 0, count: bins)
      var scratch = [Float](repeating: 0, count: 8192)
      while !Task.isCancelled, let sample = output.copyNextSampleBuffer() {
        guard let data = CMSampleBufferGetDataBuffer(sample),
          let description = CMSampleBufferGetFormatDescription(sample),
          let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else { return [] }
        let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        let rate = format.mSampleRate
        let channels = Int(format.mChannelsPerFrame)
        let frames = CMSampleBufferGetNumSamples(sample)
        guard start.isFinite, rate.isFinite, rate > 0, (1...32).contains(channels),
          frames == CMBlockBufferGetDataLength(data) / (channels * 4) else { return [] }
        var frame = 0
        while frame < frames {
          if Task.isCancelled { return [] }
          let t = start + Double(frame) / rate
          if t >= end { break }
          let bin = Int(max(0, t / end) * Double(bins))
          guard bin < bins else { break }
          let boundary = Double(bin + 1) * end / Double(bins)
          let count = min(frames - frame, scratch.count / channels)
          let n = max(1, Int(min(Double(count), ceil((boundary - t) * rate))))
          guard CMBlockBufferCopyDataBytes(data, atOffset: frame * channels * 4,
            dataLength: n * channels * 4, destination: &scratch) == kCMBlockBufferNoErr else { return [] }
          var peak: Float = 0
          vDSP_maxmgv(scratch, 1, &peak, vDSP_Length(n * channels))
          if peak.isFinite { peaks[bin] = min(1, max(peaks[bin], peak)) }
          frame += n
        }
      }
      return !Task.isCancelled && reader.status == .completed ? peaks : []
    }
    return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
  }
}

// Playback, progress and listen requirements belong to the caller. Keep only
// the transient scrub preview here so every player uses the same controls.
struct ReviewTimelineControls: View {
  let url: URL
  let position: Double
  let duration: Double
  let playing: Bool
  let markers: [Double]
  let toggle: () -> Void
  let seek: (Double) -> Void
  @State private var peaks = [Float]()
  @State private var scrub: Double?
  @State private var resume = false

  private var current: Double { min(duration, max(0, scrub ?? position)) }
  private var marks: [Double] { markers.filter { $0.isFinite && $0 >= 0 && $0 <= duration } }
  private var timeline: some View {
    Canvas { context, size in
      guard duration > 0 else { return }
      let x = size.width * current / duration
      let step = size.width / CGFloat(max(1, peaks.count))
      for (i, peak) in peaks.enumerated() {
        let height = max(2, CGFloat(peak) * size.height)
        let left = CGFloat(i) * step
        context.fill(Path(CGRect(x: left, y: (size.height - height) / 2, width: step * 0.8, height: height)),
          with: .color(left < x ? .accent : .secondary))
      }
      for mark in marks {
        let left = max(0, min(size.width - 3, size.width * mark / duration - 1.5))
        context.fill(Path(CGRect(x: left, y: 0, width: 3, height: size.height)), with: .color(.yellow))
      }
      context.fill(Path(CGRect(x: min(x, size.width - 2), y: 0, width: 2, height: size.height)),
        with: .color(.primary))
    }.frame(height: peaks.isEmpty ? 18 : 52)
      .background(Color.panel).contentShape(Rectangle()).accessibilityHidden(true)
      .overlay {
        GeometryReader { bounds in
          Color.clear.contentShape(Rectangle()).onTapGesture { point in
            seek(duration * point.x / max(1, bounds.size.width))
          }
        }
      }
  }

  private func jump(_ title: String, _ icon: String, to target: Double?) -> some View {
    Button { if let target { seek(min(duration, max(0, target))) } } label: {
      Image(systemName: icon).frame(minWidth: 44, minHeight: 44)
    }.accessibilityLabel(title).disabled(target == nil || duration <= 0)
  }

  var body: some View {
    VStack(spacing: 4) {
      if duration > 0 {
        if !peaks.isEmpty || !marks.isEmpty { timeline }
        Slider(value: Binding(get: { current }, set: { scrub = $0 }), in: 0...duration,
          onEditingChanged: { dragging in
            if dragging {
              resume = playing
              if playing { toggle() }
            } else {
              let target = current
              scrub = nil
              seek(target)
              if resume && !playing && target < duration - 0.01 { toggle() }
              resume = false
            }
          })
          .accessibilityLabel("Playback position").accessibilityValue(timecode(current))
          .accessibilityAdjustableAction { direction in
            seek(min(duration, max(0, position + (direction == .increment ? 10 : -10))))
          }
        HStack {
          Text(timecode(current))
          Spacer()
          Text(timecode(duration))
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
      HStack(spacing: 8) {
        jump("Restart", "backward.end.fill", to: 0)
        jump("Rewind 15 seconds", "gobackward.15", to: current - 15)
        Button(action: toggle) {
          Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 48))
        }.accessibilityLabel(playing ? "Pause" : "Play")
        jump("Forward 15 seconds", "goforward.15", to: current + 15)
      }.font(.title2)
      if !marks.isEmpty {
        HStack {
          jump("Previous marker", "chevron.left", to: marks.filter { $0 < current - 0.25 }.max())
          Label(marks.count == 1 ? "1 marker" : "\(marks.count) markers", systemImage: "bookmark.fill")
            .font(.subheadline).foregroundStyle(.yellow)
          jump("Next marker", "chevron.right", to: marks.filter { $0 > current + 0.05 }.min())
        }
      }
    }.buttonStyle(.borderless)
      .task(id: url) {
        peaks = []
        scrub = nil
        resume = false
        let samples = await ReviewWaveform.peaks(url, through: duration > 0 ? duration : nil)
        if !Task.isCancelled { peaks = samples }
      }
  }
}
