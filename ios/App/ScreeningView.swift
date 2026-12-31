import AVFoundation
import Combine
import SwiftUI

// Reuse the review player's clock and selected audio. No second asset or seek on entry.
struct MovieScreening: View {
    @ObservedObject var session: Session
    let exit: () -> Void

    var body: some View {
        ScreeningView(
            player: session.player, playing: session.playing, frame: session.frame, count: session.times.count,
            toggle: session.toggle, seek: { session.seek($0) }, exit: exit)
    }
}

struct TimelineScreening: View {
    @ObservedObject var p: TimelinePlayer
    let exit: () -> Void
    private let clock = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()
    var body: some View {
        ScreeningView(
            player: p.a, playing: p.playing, frame: p.frame, count: p.project.frameCount,
            toggle: p.toggle, seek: p.seek, exit: exit
        )
        .onReceive(clock) { _ in p.tick() }
    }
}

private struct ScreeningView: View {
    let player: AVPlayer
    let playing: Bool
    let frame: Int
    let count: Int
    let toggle: () -> Void
    let seek: (Int) -> Void
    let exit: () -> Void
    @State private var controls = UIAccessibility.isVoiceOverRunning
    @State private var scrubbing = false
    @State private var resume = false
    @State private var interaction = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MovieView(player: player)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    controls.toggle()
                    interaction += 1
                }
                .accessibilityLabel("Screening")
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Show or hide playback controls")
            if controls {
                VStack {
                    HStack {
                        Button("Done", action: exit).keyboardShortcut(.cancelAction)
                            .font(.headline).padding(.horizontal, 18).frame(minHeight: 44)
                            .background(.black.opacity(0.75), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                    HStack(spacing: 14) {
                        Button {
                            toggle()
                            interaction += 1
                        } label: {
                            Image(
                                systemName: playing
                                    ? "pause.fill" : (frame >= count - 1 ? "arrow.counterclockwise" : "play.fill")
                            )
                            .font(.title2).frame(width: 44, height: 44)
                        }.accessibilityLabel(playing ? "Pause" : (frame >= count - 1 ? "Restart" : "Play"))
                            .keyboardShortcut(.space, modifiers: [])
                        Slider(
                            value: Binding(get: { Double(frame) }, set: { seek(Int($0.rounded())) }),
                            in: 0...Double(max(1, count - 1)), step: 1
                        ) { dragging in
                            scrubbing = dragging
                            if dragging {
                                resume = playing
                                if playing { toggle() }
                            } else if resume && !playing && frame < count - 1 {
                                toggle()
                            }
                            interaction += 1
                        }.tint(.white).accessibilityLabel("Playback position")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 4)
                    .background(.black.opacity(0.75), in: Capsule())
                }.foregroundStyle(.white).padding(16)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .interactiveDismissDisabled()
        .accessibilityAction(.escape, exit)
        .onChange(of: playing) { _, value in
            if !value { controls = true }
            interaction += 1
        }
        .onChange(of: phase) { _, new in
            if new != .active && playing { toggle() }
        }
        #if REVIEW_SMOKE && targetEnvironment(simulator)
            .task {
                if ProcessInfo.processInfo.environment["REVIEW_SCREEN"] != nil {
                    try? await Task.sleep(for: .seconds(4))
                    controls = true
                    interaction += 1
                }
            }
        #endif
        .task(id: interaction) {
            guard controls, playing, !scrubbing, !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { controls = false }
        }
    }
}

struct ScreeningButton: View {
    let start: () -> Void
    var body: some View {
        Button(action: start) {
            Image(systemName: "play.rectangle.fill").font(.title3)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.6), in: Circle())
        }.accessibilityLabel("Screening").accessibilityHint("Play full screen without review tools")
            .foregroundStyle(.white)
    }
}
