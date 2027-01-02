import AVFoundation
import SwiftUI

/// The media owner supplies the clock, seeks and completion policy. These views
/// never start a second decoder for playback or infer a completed listen.
struct PlaybackButton: View {
  let playing: Bool
  var compact = false
  var replay = false
  var subject = ""
  let toggle: () -> Void

  var body: some View {
    Button(action: toggle) {
      Image(systemName: playing ? "pause.fill" : replay ? "arrow.counterclockwise" : "play.fill")
        .font(.system(size: compact ? 17 : 21, weight: .semibold))
        .frame(width: compact ? 40 : 48, height: compact ? 40 : 48)
        .foregroundStyle(Color.ink).background(Color.accent, in: Circle())
        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityLabel([playing ? "Pause" : replay ? "Restart" : "Play", subject].filter { !$0.isEmpty }.joined(separator: " "))
  }
}

struct VoiceNavigation {
  let all: () -> Void
  let previous: () -> Void
  let next: () -> Void
  let loop: Binding<Bool>
}

private struct FrameNavigation {
  let step: (Int) -> Void
  let jump: (Int) -> Void
  var shots = false
  var first = false
  var last = false
}

enum PlaybackMarkers {
  static func adjacent(_ sorted: [Double], at time: Double) -> (previous: Double?, next: Double?) {
    // Accommodate timebase rounding without skipping nearby frame markers.
    (sorted.last { $0 < time - 0.0001 }, sorted.first { $0 > time + 0.0001 })
  }
}

private struct TransportRow: View {
  let playing: Bool
  let toggle: () -> Void
  var voices: VoiceNavigation?
  var frames: FrameNavigation?
  var seek: ((Double) -> Void)?
  var position = 0.0
  var markers: [Double] = []

  private func control(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.title3)
        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }.accessibilityLabel(title)
  }

  @ViewBuilder private func side(_ sign: Int) -> some View {
    let back = sign < 0
    if let voices {
      if back {
        Button("Play all", action: voices.all).font(.subheadline.bold())
          .frame(minWidth: 44, minHeight: 44).foregroundStyle(Color.accent)
      }
      control(back ? "Previous voice" : "Next voice", back ? "backward.end.fill" : "forward.end.fill",
              back ? voices.previous : voices.next)
      if !back {
        control("Loop playback", "repeat") { voices.loop.wrappedValue.toggle() }
          .foregroundStyle(voices.loop.wrappedValue ? Color.accent : .secondary)
          .background(voices.loop.wrappedValue ? Color.accent.opacity(0.16) : .clear, in: Circle())
          .accessibilityValue(voices.loop.wrappedValue ? "On" : "Off")
      }
    } else if let frames {
      if back { outer(frames, sign) }
      control(back ? "Previous frame" : "Next frame", back ? "backward.frame.fill" : "forward.frame.fill") {
        frames.step(sign)
      }
      if !back { outer(frames, sign) }
    } else if let seek {
      let (previous, next) = PlaybackMarkers.adjacent(markers, at: position)
      if back {
        control(markers.isEmpty ? "Restart" : "Previous marker",
                markers.isEmpty ? "backward.end.fill" : "chevron.left") { seek(previous ?? 0) }
          .disabled(!markers.isEmpty && previous == nil)
      }
      control(back ? "Rewind 15 seconds" : "Forward 15 seconds", back ? "gobackward.15" : "goforward.15") {
        seek(position + Double(sign * 15))
      }
      if !back {
        control("Next marker", "chevron.right") { if let next { seek(next) } }
          .disabled(next == nil).opacity(markers.isEmpty ? 0 : 1).accessibilityHidden(markers.isEmpty)
      }
    }
  }

  @ViewBuilder private func outer(_ frames: FrameNavigation, _ sign: Int) -> some View {
    if frames.shots {
      control(sign < 0 ? "Previous shot" : "Next shot", sign < 0 ? "backward.end.fill" : "forward.end.fill") {
        frames.jump(sign)
      }.disabled(sign < 0 ? frames.first : frames.last)
    } else {
      Button(sign < 0 ? "−1s" : "+1s") { frames.jump(sign) }
        .frame(minWidth: 44, minHeight: 44).font(.subheadline.bold())
        .accessibilityLabel(sign < 0 ? "Back one second" : "Forward one second")
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      HStack(spacing: 14) { side(-1) }.frame(maxWidth: .infinity)
      PlaybackButton(playing: playing, toggle: toggle)
      HStack(spacing: 14) { side(1) }.frame(maxWidth: .infinity)
    }.frame(maxWidth: 400).buttonStyle(.plain)
  }
}

struct FramePlaybackControls: View {
  let frame: Int
  let count: Int
  let time: (Int) -> Double
  let playing: Bool
  let toggle: () -> Void
  let seek: (Int) -> Void
  let step: (Int) -> Void
  let jump: (Int) -> Void
  var shot: Int?
  var shotCount = 0

  var body: some View {
    VStack(spacing: 0) {
      Slider(value: Binding(get: { Double(frame) }, set: { seek(Int($0.rounded())) }),
        in: 0...Double(max(1, count - 1)), step: 1)
        .accessibilityLabel("Playback position").accessibilityValue("Frame \(frame), " + timecode(time(frame)))
      ViewThatFits(in: .horizontal) {
        HStack {
          Text(timecode(time(frame))).foregroundStyle(Color.accent)
          Spacer()
          Text("F \(frame)")
          Spacer()
          Text(timecode(time(max(0, count - 1))))
        }.fixedSize(horizontal: false, vertical: true).lineLimit(1).minimumScaleFactor(0.75)
        Text("F \(frame) · " + timecode(time(frame)))
      }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      TransportRow(playing: playing, toggle: toggle, frames: FrameNavigation(
        step: step, jump: jump, shots: shot != nil, first: shot == 0, last: shot == shotCount - 1))
    }
  }
}

struct VoiceStrip: View {
  let labels: [String]
  let focus: Int
  let playing: Bool
  let status: (Int) -> CastingVote
  var heard: (Int) -> Bool = { _ in false }
  var previous: (Int) -> String? = { _ in nil }
  let play: (Int) -> Void
  @ScaledMetric(relativeTo: .body) private var width = 44.0

  var body: some View {
    let tile = max(44, width)
    LazyVGrid(columns: [GridItem(.adaptive(minimum: tile), spacing: 5)], spacing: 6) {
      ForEach(labels.indices, id: \.self) { i in
        let vote = status(i)
        let active = focus == i
        Button { play(i) } label: {
          VStack(spacing: 1) {
            Text(labels[i]).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
            if let prior = previous(i) {
              Text("was " + prior).font(.caption2).multilineTextAlignment(.center)
            }
          }
            .frame(maxWidth: .infinity, minHeight: max(46, width))
            .foregroundStyle(active ? Color.ink : Color.primary)
            .background(active ? Color.accent : Color.ink, in: RoundedRectangle(cornerRadius: 11))
            .overlay(alignment: .topTrailing) {
              if vote != .unrated || heard(i) {
                Image(systemName: vote == .unrated ? "circle.fill" : vote.icon)
                  .font(.system(size: vote == .unrated ? 6 : 12, weight: .bold)).padding(3)
                  .foregroundStyle(active ? Color.ink : vote == .shortlist ? .yellow : vote == .select ? .mint : .secondary)
              }
            }
        }.buttonStyle(.plain).accessibilityLabel((active && playing ? "Pause voice " : "Play voice ") + labels[i])
          .accessibilityValue([previous(i).map { "Kept from the previous round as " + $0 } ?? "", vote == .unrated ? "" : vote.title, heard(i) ? "Played in full" : ""]
            .filter { !$0.isEmpty }.joined(separator: ", "))
          .accessibilityAddTraits(active ? .isSelected : [])
      }
    }
    .frame(maxWidth: CGFloat(min(6, labels.count)) * (tile + 5))
    .frame(maxWidth: .infinity)
  }
}

/// Scrub previews are local. Only releasing a drag commits the position, so
/// a drag never earns listening credit or triggers a queue of decoder seeks.
private struct PlaybackTrack: View {
  let url: URL
  let offset: Double
  let duration: Double
  let position: Double
  let markers: [Double]
  let compact: Bool
  let seek: (Double) -> Void
  @Binding var scrub: Double?
  @State private var peaks = [Float]()
  private struct Source: Equatable {
    let url: URL
    let offset, duration: Double
  }
  var body: some View {
    Canvas { context, size in
      let x = size.width * min(1, max(0, (scrub ?? position) / max(0.001, duration)))
      if peaks.isEmpty {
        let y = size.height / 2 - 2
        context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 4)), with: .color(.secondary))
        context.fill(Path(CGRect(x: 0, y: y, width: x, height: 4)), with: .color(.accent))
        context.fill(Path(ellipseIn: CGRect(x: x - 6, y: y - 4, width: 12, height: 12)), with: .color(.primary))
      } else {
        let step = size.width / CGFloat(peaks.count)
        for (i, peak) in peaks.enumerated() {
          let h = max(2, CGFloat(peak) * size.height)
          let left = CGFloat(i) * step
          context.fill(Path(CGRect(x: left, y: (size.height - h) / 2, width: step * 0.76, height: h)),
                       with: .color(left < x ? .accent : .secondary))
        }
        context.fill(Path(CGRect(x: min(x, size.width - 2), y: 0, width: 2, height: size.height)), with: .color(.primary))
      }
      for mark in markers where duration > 0 {
        let left = max(0, min(size.width - 3, size.width * mark / duration - 1.5))
        context.fill(Path(CGRect(x: left, y: 0, width: 3, height: size.height)), with: .color(.yellow))
      }
    }.frame(height: compact ? 32 : 48).frame(minHeight: 44)
      .overlay {
        GeometryReader { g in
          let scale = duration / max(1, g.size.width)
          Color.clear.contentShape(Rectangle())
            .onTapGesture { seek(min(duration, max(0, $0.x * scale))) }
            .simultaneousGesture(DragGesture(minimumDistance: 5)
              .onChanged { p in
                if abs(p.translation.width) > abs(p.translation.height) || scrub != nil {
                  scrub = min(duration, max(0, p.location.x * scale))
                }
              }
              .onEnded { _ in
                if let target = scrub { scrub = nil; seek(target) }
              })
        }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Playback position").accessibilityValue(timecode(scrub ?? position))
      .accessibilityAdjustableAction { direction in
        let delta = duration > 30 ? 10.0 : 0.25
        seek(min(duration, max(0, position + (direction == .increment ? delta : -delta))))
      }
      .task(id: Source(url: url, offset: offset, duration: duration)) {
        scrub = nil
        peaks = []
        guard duration > 0 else { return }
        let samples = await ReviewWaveform.peaks(url, bins: compact ? 72 : 112, through: offset + duration, from: offset)
        if !Task.isCancelled { peaks = samples }
      }
  }
}

struct ReviewTimelineControls: View {
  let url: URL
  let position: Double
  let duration: Double
  let playing: Bool
  let markers: [Double]
  let toggle: () -> Void
  let seek: (Double) -> Void
  var voices: VoiceNavigation?
  var offset = 0.0
  @State private var scrub: Double?

  var body: some View {
    let current = min(duration, max(0, scrub ?? position))
    let marks = markers.filter { $0.isFinite && $0 >= 0 && $0 <= duration }.sorted()
    VStack(spacing: 4) {
      if duration > 0 {
        PlaybackTrack(url: url, offset: offset, duration: duration, position: position,
                      markers: marks, compact: false, seek: seek, scrub: $scrub)
        HStack {
          Text(timecode(current)).foregroundStyle(Color.accent)
          Spacer()
          if !marks.isEmpty {
            Label("\(marks.count)", systemImage: "bookmark.fill").foregroundStyle(.yellow)
              .accessibilityLabel("\(marks.count) markers")
            Spacer()
          }
          Text(timecode(duration))
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
      TransportRow(playing: playing, toggle: toggle, voices: voices, seek: { seek(min(duration, max(0, $0))) },
                   position: current, markers: marks)
    }
  }
}

/// One local preview per review. A note never participates in ballot
/// completion, background transport, or the episode's time accounting.
@MainActor
final class RecordingPlayback: ObservableObject {
  private var player: AVAudioPlayer?
  private var monitor: Task<Void, Never>?
  @Published private(set) var url: URL?
  @Published private(set) var position = 0.0
  @Published private(set) var playing = false
  @Published private(set) var issue: String?

  func stop() {
    monitor?.cancel()
    player?.stop()
    player = nil
    url = nil
    playing = false
    position = 0
    issue = nil
  }

  func seek(_ target: Double, in file: URL) {
    if url != file { stop(); url = file }
    position = max(0, target)
    player?.currentTime = position
  }

  func toggle(_ file: URL, beforePlay: () -> Void) {
    if url == file, playing {
      monitor?.cancel()
      player?.pause()
      position = player?.currentTime ?? position
      playing = false
      return
    }
    if url != file { stop() }
    let start = position
    beforePlay()
    issue = nil
    url = file
    do {
      let audio = try AVAudioPlayer(contentsOf: file)
      audio.currentTime = start < audio.duration - 0.01 ? start : 0
      try AVAudioSession.sharedInstance().setCategory(.playback)
      guard audio.play() else { throw ReviewError("Unable to play this recording.") }
      player = audio
      playing = true
      monitor = Task { [weak self, weak audio] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(100))
          guard !Task.isCancelled, let self, let audio, self.player === audio else { return }
          if !audio.isPlaying { self.stop(); return }
          self.position = audio.currentTime
        }
      }
    } catch { issue = error.localizedDescription }
  }
}

struct RecordingRow: View {
  @ObservedObject var playback: RecordingPlayback
  let url: URL
  let subject: String
  var beforePlay: () -> Void = {}
  @State private var duration = 0.0
  @State private var scrub: Double?

  private func clock(_ seconds: Double) -> String {
    String(format: "%d:%02d", Int(seconds)/60, Int(seconds)%60)
  }

  var body: some View {
    let active = playback.url == url
    let position = active ? playback.position : 0
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 10) {
        PlaybackButton(playing: active && playback.playing, compact: true, subject: subject) {
          playback.toggle(url, beforePlay: beforePlay)
        }
        if duration > 0 {
          PlaybackTrack(url: url, offset: 0, duration: duration, position: position, markers: [], compact: true,
            seek: { playback.seek($0, in: url) }, scrub: $scrub)
          Text(clock(scrub ?? position) + " / " + clock(duration))
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else { Text("Play recording").font(.subheadline) }
      }
      if active, let issue = playback.issue { Text(issue).font(.caption).foregroundStyle(.orange) }
    }.task(id: url) {
      duration = 0
      if let d = try? await AVURLAsset(url: url).load(.duration).seconds, !Task.isCancelled,
         d.isFinite, d > 0, d < 8_640_000 { duration = d }
    }
  }
}
