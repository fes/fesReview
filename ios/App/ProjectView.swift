import AVFoundation
import Combine
import SwiftUI

private struct StillTile: View {
    let take: AuditionTake
    @State private var still: UIImage?
    var body: some View {
        ZStack {
            Color.black
            if let still { Image(uiImage: still).resizable().scaledToFit() }
            if take.voice != nil {
                Image(systemName: "waveform").padding(9).background(.black.opacity(0.7), in: Circle())
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: take.media.path + String(take.start)) {
            still = nil
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: take.media.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 320)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 8)
            if let image = try? await generator.image(at: CMTime(seconds: take.start, preferredTimescale: 600000)),
                !Task.isCancelled
            {
                still = UIImage(cgImage: image.image)
            }
        }
    }
}

struct ProjectView: View {
    @ObservedObject var p: TimelinePlayer
    @Binding var opening: Bool
    var connected = false
    let close: (EditTimeline?) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var wipe = 0.5
    @State private var picker = false
    @State private var asShot = false
    @State private var leave = false
    @State private var confirmFeedback = false
    @State private var remove = false
    @State private var expanded = false
    @State private var screening = false
    @State private var notebook = false
    @State private var choosingComparison = false
    @State private var shortTake: Int?
    private let timer = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()

    private var comparisonColor: Color { Color(red: 1, green: 0.76, blue: 0.32) }

    var body: some View {
        if let round = p.project.casting {
            CastingView(p: p, round: round, close: { finish() }, submit: connected ? { finish(.submit) } : nil).onAppear { opening = false }
        } else {
            timeline
        }
    }

    private var timeline: some View {
        GeometryReader { g in
            let wide = g.size.width > g.size.height && g.size.width > 620
            VStack(spacing: 0) {
                if !expanded { header }
                if wide && !expanded {
                    HStack(spacing: 0) {
                        playerPane
                        inspector.frame(width: min(380, g.size.width * 0.38))
                    }
                } else {
                    let paired = p.comparing && p.layout == .side
                    let pictureHeight =
                        paired && g.size.width >= 700
                        ? g.size.width * 0.31 : g.size.width * (paired ? 1.12 : 0.5625)
                    playerPane.frame(
                        height: expanded
                            ? max(0, g.size.height - 6)
                            : min(g.size.height * 0.57, pictureHeight + (p.comparing ? 136 : 94) + (p.project.comparisons.isEmpty ? 0 : 46)))
                    if !expanded { inspector }
                }
            }
        }
        .background(Color.ink)
        .disabled(p.working)
        .overlay {
            if p.working {
                ProgressView().padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .overlay(alignment: .top) {
            if let text = p.notice {
                Text(text).font(.subheadline).padding(12).background(.regularMaterial, in: Capsule()).padding(
                    .top, 52
                )
                .allowsHitTesting(false).task(id: text) {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { p.notice = nil }
                }
            }
        }
        .fullScreenCover(isPresented: $screening) {
            TimelineScreening(p: p) {
                p.tick()
                p.pause()
                screening = false
            }
        }
        .onReceive(timer) { _ in if !screening { p.tick() } }
        #if REVIEW_SMOKE && targetEnvironment(simulator)
            .task {
                let env = ProcessInfo.processInfo.environment
                guard env["REVIEW_NOTEBOOK"] != nil || env["REVIEW_CHOOSE"] != nil else { return }
                for _ in 0..<600 {
                    if FileManager.default.fileExists(atPath: URL.documentsDirectory.appendingPathComponent("passed.txt").path) {
                        if env["REVIEW_CHOOSE"] != nil {
                            p.loop = false
                            p.toggle()
                            try? await Task.sleep(for: .milliseconds(650))
                            openComparisons()
                        } else {
                            notebook = true
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            .onChange(of: p.ready) { _, ready in
                if ready && ProcessInfo.processInfo.environment["REVIEW_SCREEN"] != nil {
                    p.go(9)
                    screening = true
                    p.toggle()
                }
            }
        #endif
        .onChange(of: phase) { _, value in if value != .active { p.pause() } }
        .onChange(of: p.ready || p.problem != nil, initial: true) { _, finished in
            if finished && opening { opening = false }
        }
        .task { if !p.ready { p.rebuild(at: p.frame) } }
        .fullScreenCover(isPresented: $notebook) {
            ProjectNotesView(p: p).interactiveDismissDisabled()
        }
        .sheet(isPresented: $picker) {
            MediaChooser(folder: p.project.directory, asShot: asShot) { file in
                picker = false
                p.add(file, asShot: asShot)
            }
        }
        .alert("Project", isPresented: Binding(get: { p.problem != nil }, set: { if !$0 { p.problem = nil } })) {
            Button("OK") { p.problem = nil }
        } message: {
            Text(p.problem ?? "")
        }
        .confirmationDialog(
            "Leave without saving these timeline changes?", isPresented: $leave, titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive) { finish(.discard) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Save updates the current timeline. Your notes are already saved separately.")
        }
        .confirmationDialog("Remove this shot from the timeline?", isPresented: $remove, titleVisibility: .visible)
        {
            Button("Remove Shot", role: .destructive) { p.change { $0.remove(at: p.index) } }
        }
        .alert(
            "Shorter take", isPresented: Binding(get: { shortTake != nil }, set: { if !$0 { shortTake = nil } }),
            presenting: shortTake
        ) { n in
            Button("Use and Shorten") { p.promote(n) }
            Button("Cancel", role: .cancel) {}
        } message: { n in
            Text("This will shorten the shot to \(p.capacity(p.shot.takes[n])) frames.")
        }
    }

    func finish(_ reason: TimelinePlayer.Exit = .back) {
        guard !p.working else { return }
        let feedback = p.feedbackOnExit(reason)
        if reason == .submit && feedback == nil { return }
        if feedback == nil { p.close() } else { p.pause() }
        close(feedback)
    }
    func choose(_ insert: Bool) {
        p.pause()
        asShot = insert
        picker = true
    }
    func label(_ i: Int) -> String { p.blind ? "Take \(i+1)" : p.shot.takes[i].label }
    func button(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(minWidth: 40, minHeight: 42).contentShape(Rectangle())
        }.accessibilityLabel(title)
    }
    var header: some View {
        HStack(spacing: 3) {
            button("chevron.left", "Back to library") {
                p.pause()
                if p.dirty { leave = true } else { finish() }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(p.blind ? "Blind audition" : p.project.name).font(.headline)
                Text(p.project.locationLabel)
                    .font(.caption2).foregroundStyle(.secondary)
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            FeedbackButton(p: p)
            Button(p.dirty ? "Save •" : "Save") { p.save() }.font(.subheadline.bold()).frame(minHeight: 44)
                .padding(.horizontal, 4)
            if connected {
                Button(p.dirty ? "Save first" : "Queue") { confirmFeedback = true }
                    .font(.subheadline.bold()).frame(minHeight: 44)
                    .disabled(p.dirty || p.working)
                    .confirmationDialog("Return saved feedback?", isPresented: $confirmFeedback, titleVisibility: .visible) {
                        Button("Queue saved feedback and close") { finish(.submit) }
                            .disabled(p.dirty || p.working)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Includes saved timeline choices and notes. Auto-Send may deliver immediately.")
                    }
            }
            Menu {
                Button("Save New Revision", systemImage: "doc.badge.plus") { p.save(newRevision: true) }
                Divider()
                Button("Undo", systemImage: "arrow.uturn.backward") { p.undo() }.disabled(p.history.isEmpty)
                Button("Redo", systemImage: "arrow.uturn.forward") { p.undo(true) }.disabled(p.future.isEmpty)
                Divider()
                Text("\(p.project.shots.count) shots · \(String(format: "%.2f",p.project.rate)) fps")
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 40, height: 44)
            }.accessibilityLabel("Timeline options")
        }.padding(.horizontal, 6)
    }
    var playerPane: some View {
        VStack(spacing: 2) {
            ZStack {
                Color.black
                if p.comparing {
                    switch p.layout {
                    case .side:
                        GeometryReader { g in
                            let stacked = g.size.height > g.size.width * 0.65
                            let row =
                                stacked ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
                            row {
                                picture(false)
                                picture(true)
                            }
                        }
                    case .wipe:
                        GeometryReader { g in
                            picture(false)
                            picture(true).mask(alignment: .trailing) {
                                Rectangle().frame(width: g.size.width * (1 - wipe))
                            }
                            Rectangle().fill(.white).frame(width: 2).offset(x: g.size.width * wipe)
                            Color.clear.contentShape(Rectangle()).gesture(
                                DragGesture(minimumDistance: 0).onChanged { v in
                                    wipe = min(1, max(0, v.location.x / max(1, g.size.width)))
                                })
                        }
                    case .solo:
                        picture(false).opacity(p.hearB ? 0 : 1)
                        picture(true).opacity(p.hearB ? 1 : 0)
                    }
                } else {
                    MovieView(player: p.a).contentShape(Rectangle()).onTapGesture { p.toggle() }
                }
                if !opening && !p.ready && p.problem == nil { ProgressView() }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 0) {
                    if !p.comparing {
                        ScreeningButton {
                            screening = true
                            if !p.playing { p.toggle() }
                        }.disabled(!p.ready)
                    }
                    button(
                        expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                        "Expand or restore"
                    ) { expanded.toggle() }
                    .foregroundStyle(.white).background(.black.opacity(0.58), in: Circle()).padding(4)
                }
            }
            if p.comparing {
                HStack(spacing: 5) {
                    Menu {
                        Picker("View", selection: $p.layout) {
                            ForEach(TimelinePlayer.Layout.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(p.layout.rawValue, systemImage: "rectangle.split.2x1").fixedSize()
                            Text(p.layout.rawValue).fixedSize()
                            Image(systemName: "rectangle.split.2x1")
                        }
                        .frame(minHeight: 44)
                    }.accessibilityLabel("Comparison layout, " + p.layout.rawValue)
                    Spacer(minLength: 0)
                    Text("Listen").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach([false, true], id: \.self) { second in
                        Button {
                            p.hearB = second
                        } label: {
                            Label(
                                second ? "B" : "A",
                                systemImage: p.hearB == second ? "speaker.wave.2.fill" : "speaker.slash"
                            )
                            .frame(minWidth: 46, minHeight: 34)
                            .foregroundStyle(p.hearB == second ? Color.ink : Color.secondary)
                            .background(p.hearB == second ? Color.accent : Color.clear, in: Capsule())
                        }.accessibilityLabel(second ? "Listen to B" : "Listen to A")
                            .accessibilityAddTraits(p.hearB == second ? .isSelected : [])
                    }
                    Button {
                        p.loop.toggle()
                        p.notice = p.loop ? "Repeat this comparison at the end" : "Stop at the end of this comparison"
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "repeat")
                            Text(p.loop ? "Loop On" : "Loop Off")
                        }
                        .font(.caption.weight(.semibold)).fixedSize()
                        .padding(.horizontal, 9).frame(height: 34)
                        .foregroundStyle(p.loop ? Color.ink : Color.primary)
                        .background(p.loop ? Color.accent : Color.secondary.opacity(0.2), in: Capsule())
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Loop comparison")
                    .accessibilityValue(p.loop ? "On" : "Off")
                    .accessibilityHint("Repeat the current pair when playback reaches the end")
                }.font(.subheadline.weight(.medium)).padding(.horizontal, 12)
            }
            HStack {
                Text(timecode(Double(p.frame) / p.project.rate))
                Slider(
                    value: Binding(get: { Double(p.frame) }, set: { p.seek(Int($0.rounded())) }),
                    in: 0...Double(max(1, p.span - 1))
                )
                .accessibilityLabel("Playhead")
                Text("F \(p.frame)")
            }.font(.caption.monospacedDigit()).padding(.horizontal, 12)
            HStack(spacing: 4) {
                button("backward.end.fill", "Previous shot") { p.go(max(0, p.index - 1)) }.disabled(p.index == 0)
                button("backward.frame.fill", "Previous frame") { p.seek(p.frame - 1) }
                button(p.playing ? "pause.fill" : "play.fill", "Play or pause") { p.toggle() }
                    .foregroundStyle(Color.ink).background(Color.accent, in: Circle())
                button("forward.frame.fill", "Next frame") { p.seek(p.frame + 1) }
                button("forward.end.fill", "Next shot") { p.go(p.index + 1) }.disabled(
                    p.index + 1 == p.project.shots.count)
                Spacer()
                Button {
                    p.pause()
                    notebook = true
                } label: {
                    Label("Notes", systemImage: "text.bubble").font(.subheadline.weight(.medium))
                }.frame(minHeight: 44)
            }.padding(.horizontal, 10)
            let points = p.project.comparisons
            if !points.isEmpty { comparisonNavigation(points) }
        }.padding(.bottom, 4).background(Color.ink)
    }

    private func openComparisons() {
        p.pause()
        choosingComparison = true
    }

    func comparisonNavigation(_ points: [EditTimeline.Comparison]) -> some View {
        let previous = points.last { $0.index < p.index }
        let next = points.first { $0.index > p.index }
        let position = points.firstIndex { $0.index == p.index }
        let title = position.map { "Compare \($0 + 1) of \(points.count)" }
            ?? (points.count == 1 ? "1 comparison" : "\(points.count) comparisons")
        return HStack(spacing: 0) {
            comparisonArrow(back: true, destination: previous)
            Button(action: openComparisons) {
                HStack(spacing: 5) {
                    Image(systemName: "diamond.fill").font(.caption2)
                    Text(title).lineLimit(1).minimumScaleFactor(0.8)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }.font(.subheadline.weight(.semibold)).frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(title + ". Choose comparison")
            .popover(isPresented: $choosingComparison) {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(points.enumerated()), id: \.element.id) { order, point in
                                let selected = point.index == p.index
                                let name = p.blind ? "Shot \(point.index + 1)" : p.project.shots[point.index].name
                                Button {
                                    choosingComparison = false
                                    p.compare(at: point.index)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: selected ? "checkmark" : "diamond.fill")
                                            .font(.caption.bold()).foregroundStyle(comparisonColor).frame(width: 18)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text("\(order + 1). \(name)").font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary).multilineTextAlignment(.leading)
                                            Text(timecode(Double(point.start) / p.project.rate))
                                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 14).frame(minHeight: 54)
                                    .background(selected ? comparisonColor.opacity(0.12) : .clear)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).id(point.id)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                    }
                    .onAppear { reader.scrollTo(p.index, anchor: .center) }
                }
                .frame(width: 286, height: min(CGFloat(points.count) * 54, 320))
                .foregroundStyle(Color.primary)
                .presentationCompactAdaptation(.popover)
            }
            ComparisonTrack(points: points, frames: p.project.frameCount,
                            playhead: p.comparing ? p.startFrame + p.frame : p.frame,
                            selected: p.index, jump: p.compare(at:))
                .padding(.horizontal, 12)
            comparisonArrow(back: false, destination: next)
        }
        .foregroundStyle(comparisonColor)
        .background(comparisonColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 10)
    }

    func comparisonArrow(back: Bool, destination: EditTimeline.Comparison?) -> some View {
        Button {
            if let destination { p.compare(at: destination.index) }
        } label: {
            Image(systemName: back ? "chevron.left" : "chevron.right")
                .font(.body.bold()).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(back ? "Previous comparison" : "Next comparison")
        .disabled(destination == nil).opacity(destination == nil ? 0.25 : 1)
    }

    func picture(_ second: Bool) -> some View {
        let n = second ? p.right : p.left
        return MovieView(player: second ? p.b : p.a)
            .overlay(alignment: .bottomLeading) {
                Text((second ? "B   " : "A   ") + label(n)).font(.caption.bold()).lineLimit(1)
                    .padding(7).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6)).padding(5)
            }
            .contentShape(Rectangle()).onTapGesture { p.hearB = second }
    }
    var inspector: some View {
        VStack(spacing: 6) {
            Picker("Workspace", selection: Binding(get: { p.mode }, set: { p.switchMode($0) })) {
                ForEach(TimelinePlayer.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            HStack {
                Text(String(format: "%02d", p.index + 1)).foregroundStyle(Color.accent)
                Text(p.blind ? "Shot" : p.shot.name).lineLimit(1)
                Spacer()
                Text("\(p.shot.frames) fr").foregroundStyle(.secondary)
                if p.mode != .compare { button("plus.circle", "Add take or shot") { choose(p.mode == .edit) } }
            }.font(.subheadline.weight(.semibold))
            if p.mode == .compare {
                auditions
            } else {
                if p.mode == .edit { trims }
                shotList
            }
        }.padding(.horizontal, 12).padding(.top, 10).background(Color.panel)
    }
    var shotList: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(p.project.shots.enumerated()), id: \.element.id) { i, clip in
                        HStack(spacing: 8) {
                            Button {
                                p.go(i)
                            } label: {
                                HStack {
                                    StillTile(take: clip.active).frame(width: 86)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(i+1)  \(p.blind ? "Shot" : clip.name)").font(.subheadline.bold())
                                            .lineLimit(1)
                                        Text(
                                            String(
                                                format: "%.2fs  ·  %d %@", Double(clip.frames) / p.project.rate,
                                                clip.takes.count, clip.takes.count == 1 ? "take" : "takes")
                                        )
                                        .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }.foregroundStyle(i == p.index ? Color.accent : .white)
                            if clip.takes.count > 1 {
                                Button { p.compare(at: i) } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "diamond.fill").font(.system(size: 8))
                                        Text("A/B").font(.caption.bold())
                                    }
                                    .foregroundStyle(comparisonColor).padding(.horizontal, 7).padding(.vertical, 5)
                                    .background(comparisonColor.opacity(0.13), in: Capsule())
                                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                                }.accessibilityLabel("Compare \(clip.takes.count) takes for shot \(i + 1)")
                            }
                            if p.mode == .edit {
                                button("chevron.up", "Move earlier") {
                                    p.change({ $0.swapAt(i, i - 1) }, focus: i - 1)
                                }.disabled(i == 0)
                                button("chevron.down", "Move later") {
                                    p.change({ $0.swapAt(i, i + 1) }, focus: i + 1)
                                }.disabled(i + 1 == p.project.shots.count)
                            }
                        }.padding(6).background(
                            i == p.index ? Color.accent.opacity(0.12) : Color.ink,
                            in: RoundedRectangle(cornerRadius: 10)
                        ).id(i)
                    }
                }
            }.onChange(of: p.index, initial: true) { _, i in reader.scrollTo(i, anchor: .center) }
        }
    }
    var trims: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Set In") { p.trim(head: true, delta: p.relative) }.disabled(p.relative == 0)
                Spacer()
                Text("Frame \(p.relative+1) / \(p.shot.frames)").font(.caption.monospacedDigit())
                Spacer()
                Button("Set Out") { p.trim(head: false, delta: p.relative + 1 - p.shot.frames) }.disabled(
                    p.relative + 1 >= p.shot.frames)
            }.frame(minHeight: 38)
            HStack {
                Button("−1 In") { p.trim(head: true, delta: -1) }.disabled(
                    p.shot.active.start + 0.00001 < 1 / p.project.rate)
                Spacer()
                Button("+1 Out") { p.trim(head: false, delta: 1) }.disabled(
                    p.shot.frames >= p.capacity(p.shot.active))
                Spacer()
                button("trash", "Remove shot") {
                    p.pause()
                    remove = true
                }.foregroundStyle(.red).disabled(p.project.shots.count < 2)
            }
        }.font(.subheadline.weight(.medium))
    }
    var auditions: some View {
        VStack(spacing: 4) {
            HStack {
                Button {
                    choose(false)
                } label: {
                    Label("Add Take", systemImage: "plus")
                }
                Spacer()
                Toggle("Blind", isOn: $p.blind).fixedSize()
            }.font(.subheadline).padding(.bottom, 5)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 295), spacing: 8)], spacing: 8) {
                    ForEach(Array(p.shot.takes.enumerated()), id: \.element.id) { i, item in
                        card(i, item)
                    }
                }
            }
        }
    }
    func card(_ i: Int, _ item: AuditionTake) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            StillTile(take: item).overlay(alignment: .topTrailing) {
                if i == p.shot.selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accent).background(
                        .black, in: Circle()
                    ).padding(5)
                }
            }
            Text(label(i)).font(.subheadline.bold()).lineLimit(1)
            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { n in
                    Button {
                        p.change({ $0[p.index].takes[i].rating = item.rating == n ? 0 : n }, reload: false)
                    } label: {
                        Image(systemName: n <= item.rating ? "star.fill" : "star").frame(
                            maxWidth: .infinity, minHeight: 32
                        ).foregroundStyle(.yellow)
                    }.accessibilityLabel("\(n) stars")
                }
            }
            Text("Assign to").font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                ForEach(["A", "B"], id: \.self) { side in
                    Button(side) { p.assign(i, toB: side == "B") }.frame(maxWidth: .infinity, minHeight: 38)
                        .background(
                            p.comparing && (side == "A" ? p.left : p.right) == i
                                ? Color.accent.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 8)
                        )
                        .accessibilityLabel("Assign to " + side)
                        .disabled(!p.comparing)
                }
                ForEach(["favorite", "reject"], id: \.self) { vote in
                    Button {
                        p.change(
                            { $0[p.index].takes[i].verdict = item.verdict == vote ? "" : vote }, reload: false)
                    } label: {
                        Image(
                            systemName: (vote == "favorite" ? "heart" : "xmark.circle")
                                + (item.verdict == vote ? ".fill" : "")
                        )
                        .frame(maxWidth: .infinity, minHeight: 38).foregroundStyle(
                            item.verdict == vote ? .pink : .secondary)
                    }.accessibilityLabel(vote)
                }
            }
            Button(i == p.shot.selected ? "In cut" : "Use Take") {
                if p.capacity(item) < p.shot.frames {
                    p.pause()
                    shortTake = i
                } else {
                    p.promote(i)
                }
            }.font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 36)
                .background(Color.panel, in: Capsule()).disabled(i == p.shot.selected)
        }.padding(8).background(Color.ink, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct MediaChooser: View {
    let folder: URL
    let asShot: Bool
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var paths: [String]?
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Group {
                if let error {
                    Text(error).padding()
                } else if let paths {
                    if paths.isEmpty {
                        Text("Place media in the project folder and try again.").padding()
                    } else {
                        List(paths, id: \.self) { path in
                            Button {
                                choose(path)
                            } label: {
                                Label(path, systemImage: "plus.circle")
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(asShot ? "Add shot" : "Add video or voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .task {
                do {
                    paths = try await Task.detached { [folder, asShot] in
                        let extensions =
                            asShot
                            ? ["mov", "mp4", "m4v"] : ["mov", "mp4", "m4v", "wav", "m4a", "mp3", "aif", "aiff"]
                        var files = [String]()
                        func scan(_ folder: URL, _ prefix: String, _ depth: Int) throws {
                            let children = try FileManager.default.contentsOfDirectory(
                                at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                options: .skipsHiddenFiles)
                            for url in children {
                                guard
                                    let info = try? url.resourceValues(forKeys: [
                                        .isDirectoryKey, .isSymbolicLinkKey,
                                    ]), info.isSymbolicLink != true
                                else { continue }
                                if info.isDirectory == true {
                                    if depth < 4 && url.pathExtension != "fesreview" {
                                        try? scan(url, prefix + url.lastPathComponent + "/", depth + 1)
                                    }
                                } else if extensions.contains(url.pathExtension.lowercased()) {
                                    files.append(prefix + url.lastPathComponent)
                                }
                            }
                        }
                        try scan(folder, "", 0)
                        return files.sorted()
                    }.value
                } catch { self.error = error.localizedDescription }
            }
        }
    }
}

struct FolderBrowser: View {
    let movies: [String]
    let projects: [String]
    let open: (String?, [String], Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var selected = [String]()
    var body: some View {
        NavigationStack {
            List {
                if !creating && !projects.isEmpty {
                    Section("Timelines") {
                        ForEach(projects, id: \.self) { file in
                            Button {
                                open(file, [], false)
                            } label: {
                                Label(file, systemImage: "film.stack")
                            }
                        }
                    }
                }
                if !movies.isEmpty {
                    Section {
                        if creating {
                            Button {
                                open(nil, selected, true)
                            } label: {
                                Label("Compare Takes", systemImage: "rectangle.split.2x1")
                            }
                            .disabled(selected.count < 2)
                            Button {
                                open(nil, selected, false)
                            } label: {
                                Label("Create Timeline", systemImage: "film")
                            }
                            .disabled(selected.isEmpty)
                        } else {
                            Button {
                                creating = true
                            } label: {
                                Label("Compare or Create Timeline", systemImage: "plus.rectangle.on.rectangle")
                            }
                        }
                    } footer: {
                        if creating {
                            Text(
                                "Select movies in order. Compare them as alternate takes, or put them end to end.")
                        }
                    }
                    Section(creating ? "Select movies" : "Review a movie") {
                        ForEach(movies, id: \.self) { file in
                            Button {
                                if !creating {
                                    open(file, [], false)
                                } else if let i = selected.firstIndex(of: file) {
                                    selected.remove(at: i)
                                } else {
                                    selected.append(file)
                                }
                            } label: {
                                HStack {
                                    if let i = selected.firstIndex(of: file), creating {
                                        Text("\(i+1)").font(.caption.bold()).frame(width: 24, height: 24)
                                            .background(Color.accent, in: Circle()).foregroundStyle(Color.ink)
                                    } else {
                                        Image(systemName: creating ? "circle" : "play.rectangle")
                                    }
                                    Text(file).lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(creating ? "New project" : "Open from folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(creating ? "Back" : "Cancel") { if creating { creating = false } else { dismiss() } }
                }
            }
        }
    }
}

// This overview always spans the entire project. In Compare the main slider
// instead seeks within the selected pair. Lift adjacent diamonds apart so that
// even back-to-back comparisons remain distinguishable on a phone.
private struct ComparisonTrack: View {
    let points: [EditTimeline.Comparison]
    let frames: Int
    let playhead: Int
    let selected: Int
    let jump: (Int) -> Void

    var body: some View {
        GeometryReader { g in
            let width = max(0, g.size.width - 12)
            let scale = width / CGFloat(max(1, frames - 1))
            let locations = markers(scale)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.24)).frame(height: 2)
                Capsule().fill(.white).frame(width: 2, height: 24)
                    .offset(x: 5 + CGFloat(playhead) * scale)
                ForEach(points.indices, id: \.self) { n in
                    let current = points[n].index == selected
                    Image(systemName: "diamond.fill").font(.system(size: current ? 13 : 10))
                        .background(Color.ink, in: Circle())
                        .overlay {
                            if current { Image(systemName: "diamond.fill").font(.system(size: 5)).foregroundStyle(Color.ink) }
                        }
                        .position(locations[n])
                }
            }
            .frame(width: g.size.width, height: 44)
            .contentShape(Rectangle())
            .onTapGesture { location in
                func distance(_ i: Int) -> CGFloat {
                    hypot(locations[i].x - location.x, locations[i].y - location.y)
                }
                if let n = points.indices.min(by: { distance($0) < distance($1) }) {
                    jump(points[n].index)
                }
            }
        }.frame(height: 44).accessibilityHidden(true)
    }

    private func markers(_ scale: CGFloat) -> [CGPoint] {
        var result = [CGPoint]()
        for (i, point) in points.enumerated() {
            let x = 6 + CGFloat(point.start) * scale
            let nearPrevious = i > 0 && CGFloat(point.start - points[i - 1].start) * scale < 14
            let nearNext = i + 1 < points.count && CGFloat(points[i + 1].start - point.start) * scale < 14
            let y: CGFloat = nearPrevious ? (result[i - 1].y == 14 ? 30 : 14) : (nearNext ? 14 : 22)
            result.append(CGPoint(x: x, y: y))
        }
        return result
    }
}
