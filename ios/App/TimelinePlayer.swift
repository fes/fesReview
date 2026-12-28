import AVFoundation
import SwiftUI

private func clockTime(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600000) }

// Build just the preview. The project keeps original, unrendered media and trim decisions.
@MainActor enum PreviewBuilder {
    static func build(_ parts: [(AuditionTake, Int)], rate: Double) async throws -> AVPlayerItem {
        let sequence = AVMutableComposition()
        guard
            let video = sequence.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
            let sound = sequence.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ReviewError("Unable to create the preview.") }
        var loaded = [URL: AVURLAsset]()
        func asset(_ url: URL) -> AVURLAsset {
            if let current = loaded[url] { return current }
            let new = AVURLAsset(url: url)
            loaded[url] = new
            return new
        }
        var common: CGAffineTransform?
        var frames = 0
        for (take, count) in parts {
            try Task.checkCancellation()
            let movie = asset(take.media.url)
            guard let picture = try await movie.loadTracks(withMediaType: .video).first else {
                throw ReviewError("Missing picture track.")
            }
            let at = clockTime(Double(frames) / rate)
            frames += count
            let duration = clockTime(Double(frames) / rate) - at
            let source = CMTimeRange(start: clockTime(take.start), duration: duration)
            try video.insertTimeRange(source, of: picture, at: at)
            let voice = take.voice.map { asset($0.url) } ?? movie
            if let audio = try await voice.loadTracks(withMediaType: .audio).first {
                let start = take.voice == nil ? source.start : clockTime(take.voiceStart)
                let available = try await audio.load(.timeRange)
                let clipped = CMTimeRangeGetIntersection(
                    CMTimeRange(start: start, duration: duration), otherRange: available)
                if clipped.duration.seconds > 0 {
                    try sound.insertTimeRange(clipped, of: audio, at: at + (clipped.start - start))
                }
            }
            let transform = try await picture.load(.preferredTransform)
            if let common {
                guard
                    common.a == transform.a && common.b == transform.b && common.c == transform.c
                        && common.d == transform.d
                else {
                    throw ReviewError(
                        "This cut mixes camera orientations. Use matching orientations for the continuous preview, or compare the videos as separate takes."
                    )
                }
            } else {
                common = transform
                video.preferredTransform = transform
            }
        }
        let item = AVPlayerItem(asset: sequence)
        return item
    }
}

@MainActor
final class TimelinePlayer: ObservableObject {
    enum Mode: String, CaseIterable {
        case review = "Review"
        case compare = "Compare"
        case edit = "Edit"
    }
    enum Layout: String, CaseIterable {
        case side = "Side by side"
        case wipe = "Wipe"
        case solo = "A / B"
    }
    struct Snapshot {
        let shots: [TimelineShot]
        let index: Int
    }
    let a = AVPlayer()
    let b = AVPlayer()
    @Published var project: EditTimeline
    private(set) var committed: EditTimeline
    enum Exit { case back, discard, submit }
    func feedbackOnExit(_ reason: Exit) -> EditTimeline? {
        guard !working else { return nil }
        if reason == .discard {
            project = committed
            dirty = false
            history.removeAll()
            future.removeAll()
            index = min(index, max(0, project.shots.count - 1))
        }
        return reason == .submit && !dirty ? committed : nil
    }
    @Published var index = 0
    @Published var mode: Mode = .review
    @Published var layout: Layout = .side
    @Published var left = 0
    @Published var right = 0
    @Published var hearB = false {
        didSet {
            a.isMuted = hearB && comparing
            b.isMuted = !hearB
        }
    }
    @Published var blind = false
    @Published var loop = true
    @Published var frame = 0
    @Published var playing = false
    @Published var ready = false
    @Published var working = false
    @Published var notice: String?
    @Published var problem: String?
    @Published var dirty = false
    @Published var session: Session?
    @Published var history = [Snapshot]()
    @Published var future = [Snapshot]()
    private var preparing: Task<Void, Never>?
    private var startRequested: Double = 0
    var shot: TimelineShot { project.shots[index] }
    var comparing: Bool { mode == .compare && shot.takes.count > 1 }
    var startFrame: Int { project.shots.prefix(index).reduce(0) { $0 + $1.frames } }
    var relative: Int { comparing ? frame : max(0, frame - startFrame) }
    var span: Int {
        if !comparing { return project.frameCount }
        return min(shot.frames, capacity(shot.takes[left]), capacity(shot.takes[right]))
    }
    var current: Snapshot { Snapshot(shots: project.shots, index: index) }
    var selectedTake: Int { comparing ? (hearB ? right : left) : shot.selected }
    var take: AuditionTake { shot.takes[selectedTake] }
    func capacity(_ take: AuditionTake) -> Int {
        max(1, Int((take.remaining * project.rate + 0.0001).rounded(.down)))
    }
    init(_ timeline: EditTimeline) {
        project = timeline
        committed = timeline
        for player in [a, b] { player.automaticallyWaitsToMinimizeStalling = false }
        b.isMuted = true
        if !timeline.shots.isEmpty { resetPair() }
    }
    func resetPair() {
        left = shot.selected
        right = shot.takes.indices.first(where: { $0 != left }) ?? left
        hearB = false
    }
    func compare(at target: Int) {
        guard project.shots.indices.contains(target), project.shots[target].takes.count > 1 else { return }
        pause()
        index = target
        mode = .compare
        resetPair()
        rebuild(at: 0)
    }

    func switchMode(_ new: Mode) {
        if new == .compare && shot.takes.count == 1 {
            let points = project.comparisons
            if let point = points.first(where: { $0.index > index }) ?? points.last {
                compare(at: point.index)
                return
            }
        }
        let local = relative
        mode = new
        resetPair()
        rebuild(at: comparing ? local : startFrame + local)
    }
    func rebuild(at target: Int) {
        pause()
        preparing?.cancel()
        a.cancelPendingPrerolls()
        ready = false
        a.replaceCurrentItem(with: nil)
        b.replaceCurrentItem(with: nil)
        frame = min(max(0, target), span - 1)
        let fps = project.rate
        let pair = comparing
        let main = pair ? [(shot.takes[left], span)] : project.shots.map { ($0.active, $0.frames) }
        let other = pair ? [(shot.takes[right], span)] : []
        preparing = Task { [weak self] in
            do {
                let primary = try await PreviewBuilder.build(main, rate: fps)
                let secondary = pair ? try await PreviewBuilder.build(other, rate: fps) : nil
                try Task.checkCancellation()
                guard let self else { return }
                a.replaceCurrentItem(with: primary)
                b.replaceCurrentItem(with: secondary)
                for _ in 0..<400 {
                    if primary.status != .unknown && secondary?.status != .unknown { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try Task.checkCancellation()
                guard primary.status == .readyToPlay, secondary == nil || secondary?.status == .readyToPlay else {
                    throw primary.error ?? secondary?.error ?? ReviewError("Unable to prepare these clips.")
                }
                let time = clockTime(Double(frame) / fps)
                _ = await a.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                try Task.checkCancellation()
                if pair {
                    _ = await b.seek(to: clockTime(Double(frame) / fps), toleranceBefore: .zero, toleranceAfter: .zero)
                    try Task.checkCancellation()
                }
                // Decode the destination after seeking. A newly rebuilt, paused timeline
                // can otherwise keep showing its opening frame until playback starts.
                if !pair && frame > 0 {
                    _ = await a.preroll(atRate: 1)
                    try Task.checkCancellation()
                }
                // A replacement can follow a host-timed start or loop restart.
                // Keep both new items stopped until the next explicit Play.
                pause()
                ready = true
            } catch {
                if !Task.isCancelled { self?.problem = error.localizedDescription }
            }
        }
    }
    func pause() {
        a.pause()
        b.pause()
        playing = false
    }
    func close() {
        preparing?.cancel()
        a.cancelPendingPrerolls()
        pause()
        a.replaceCurrentItem(with: nil)
        b.replaceCurrentItem(with: nil)
    }
    func seek(_ n: Int) {
        pause()
        updateFrame(min(span - 1, max(0, n)))
        let time = clockTime(Double(frame) / project.rate)
        a.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        if comparing { b.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }
    }
    private func updateFrame(_ n: Int) {
        frame = n
        if !comparing {
            var cursor = 0
            for (i, clip) in project.shots.enumerated() {
                cursor += clip.frames
                if n < cursor {
                    if index != i {
                        index = i
                        resetPair()
                    }
                    break
                }
            }
        }
    }
    func toggle() {
        guard ready else { return }
        if playing {
            seek(frame)
            return
        }
        if frame >= span - 1 { seek(0) }
        play()
    }
    private func play() {
        let t = clockTime(Double(frame) / project.rate)
        startRequested = ProcessInfo.processInfo.systemUptime
        let host = CMClockGetTime(CMClockGetHostTimeClock()) + clockTime(0.12)
        a.setRate(1, time: t, atHostTime: host)
        if comparing { b.setRate(1, time: t, atHostTime: host) }
        playing = true
    }
    func tick() {
        guard ready, playing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - startRequested > 0.13 else { return }
        let seconds = a.currentTime().seconds
        guard seconds.isFinite else { return }
        let n = max(0, Int((seconds * project.rate).rounded(.down)))
        updateFrame(min(n, span - 1))
        if n >= span || (a.rate == 0 && n >= span - 2) {
            if comparing && loop {
                seek(0)
                play()
            } else {
                seek(span - 1)
            }
        } else if comparing && now - startRequested > 0.5
            && abs(b.currentTime().seconds - seconds) > 1.5 / project.rate
        {
            pause()
            play()
        } else if a.rate == 0 && now - startRequested > 1 {
            pause()
        }
    }
    func go(_ i: Int) {
        pause()
        let was = comparing
        // A single-take shot uses the full timeline clock, even if reached from a pair.
        if mode == .compare && project.shots[i].takes.count == 1 { mode = .review }
        index = i
        resetPair()
        if was || comparing { rebuild(at: comparing ? 0 : startFrame) } else { seek(startFrame) }
    }
    func assign(_ candidate: Int, toB: Bool) {
        let destination = playing ? 0 : frame
        pause()
        if candidate == (toB ? left : right) {
            let old = left
            left = right
            right = old
        } else if toB {
            right = candidate
        } else {
            left = candidate
        }
        rebuild(at: destination)
    }
    func change(_ operation: (inout [TimelineShot]) -> Void, focus: Int? = nil, reload: Bool = true) {
        guard !saving else { return }
        history.append(current)
        if history.count > 60 { history.removeFirst() }
        future.removeAll()
        dirty = true
        var shots = project.shots
        operation(&shots)
        project.shots = shots
        index = min(focus ?? index, shots.count - 1)
        if reload {
            resetPair()
            rebuild(at: comparing ? 0 : startFrame)
        }
    }
    func undo(_ redo: Bool = false) {
        guard !working else { return }
        if redo {
            guard let s = future.popLast() else { return }
            history.append(current)
            restore(s)
        } else {
            guard let s = history.popLast() else { return }
            future.append(current)
            restore(s)
        }
    }
    private func restore(_ saved: Snapshot) {
        project.shots = saved.shots
        index = saved.index
        dirty = true
        resetPair()
        rebuild(at: comparing ? 0 : startFrame)
    }
    func promote(_ n: Int) {
        guard n != shot.selected else { return }
        let count = min(shot.frames, capacity(shot.takes[n]))
        change {
            $0[index].selected = n
            $0[index].frames = count
        }
        notice = "Take selected · \(count) frames"
    }
    func trim(head: Bool, delta: Int) {
        var clip = shot
        let d = Double(delta) / project.rate
        if head {
            guard clip.frames > delta, clip.active.start + d >= -0.00001 else { return }
            for i in clip.takes.indices {
                clip.takes[i].start = min(
                    max(0, clip.takes[i].start + d), max(0, clip.takes[i].media.seconds - 1 / project.rate))
                if let voice = clip.takes[i].voice {
                    clip.takes[i].voiceStart = min(
                        max(0, clip.takes[i].voiceStart + d), max(0, voice.seconds - 1 / project.rate))
                }
            }
            clip.frames -= delta
        } else {
            guard clip.frames + delta > 0, clip.frames + delta <= capacity(clip.active) else { return }
            clip.frames += delta
        }
        change { $0[index] = clip }
    }
    func add(_ path: String, asShot: Bool) {
        pause()
        working = true
        Task {
            let transfer = BackgroundTransfer.hold("Import project media")
            defer { transfer.finish() }
            defer { working = false }
            do {
                let m = try await ProjectMedia.load(path, in: project.directory)
                var item = AuditionTake(label: m.url.deletingPathExtension().lastPathComponent, media: m)
                if m.isAudio {
                    guard !asShot else { throw ReviewError("Choose a movie to add a shot.") }
                    item.media = shot.active.media
                    item.start = shot.active.start
                    item.voice = m
                }
                if asShot {
                    let clip = TimelineShot(name: item.label, takes: [item], frames: capacity(item))
                    change({ $0.insert(clip, at: index + 1) }, focus: index + 1)
                } else {
                    change({ $0[index].takes.append(item) }, reload: false)
                    mode = .compare
                    left = shot.selected
                    right = shot.takes.count - 1
                    hearB = m.isAudio
                    rebuild(at: 0)
                }
            } catch { problem = error.localizedDescription }
        }
    }
    private var saving = false
    func save(newRevision: Bool = false) {
        guard !working else { return }
        pause()
        if !dirty && !newRevision {
            notice = "Already saved · " + project.locationLabel
            return
        }
        working = true
        saving = true
        Task {
            let transfer = BackgroundTransfer.hold("Save project revision")
            defer { transfer.finish() }
            defer { working = false; saving = false }
            do {
                project = try await Task.detached { [project] in try project.saved(newRevision: newRevision) }.value
                committed = project
                dirty = false
                notice = "Saved " + (project.fileName ?? project.name) + " · " + project.locationLabel
            } catch { problem = error.localizedDescription }
        }
    }
}

extension TimelinePlayer {
    func reviewTake(_ n: Int, at shotIndex: Int? = nil, all: Bool = false, noteID: UUID? = nil, seconds: Double? = nil) {
        let i = shotIndex ?? index
        guard !working, session == nil, project.shots.indices.contains(i), project.shots[i].takes.indices.contains(n) else { return }
        pause()
        working = true
        let clip = project.shots[i]
        let item = clip.takes[n]
        let title = all ? "All takes" : takeLabel(i, n)
        let start = item.start + (seconds ?? Double(relative) / project.rate)
        let clipID = clip.id
        Task {
            let transfer = BackgroundTransfer.hold("Open take for review")
            defer { transfer.finish() }
            defer { working = false }
            do {
                let (cut, review, times) = try await Task.detached { [project] in
                    let fm = FileManager.default
                    let source = try coordinatedRead(item.media.url) {
                        try Source.identify($0, name: item.media.url.lastPathComponent)
                    }
                    let asset = AVURLAsset(url: item.media.url)
                    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                        throw ReviewError("Missing video.")
                    }
                    let duration = try await asset.load(.duration)
                    let times = try presentationTimes(asset, track: track, duration: duration)
                    func directory(_ parent: URL, _ name: String) throws -> URL {
                        let url = parent.appendingPathComponent(name, isDirectory: true)
                        if !fm.fileExists(atPath: url.path) {
                            try fm.createDirectory(at: url, withIntermediateDirectories: false)
                        }
                        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        guard info.isDirectory == true, info.isSymbolicLink != true else {
                            throw ReviewError("Invalid project notes folder.")
                        }
                        return url
                    }
                    let group = try directory(project.directory, project.notesDirectory)
                    let reference = try directory(directory(group, clipID), item.id)
                    let root = all ? try directory(reference, "all") : reference
                    let folder = try directory(root, "review")
                    for path in ["audio", "frames"] { _ = try directory(folder, path) }
                    let cut = Cut(
                        root: root, source: source, count: 0, modified: Date(), projectVideo: item.media.url)
                    var review = Review(source: source)
                    if fm.fileExists(atPath: folder.appendingPathComponent("review.json").path) {
                        review = try Review.load(folder, matching: source, times: times)
                        for path in Set(review.notes.flatMap(\.attachments)) {
                            _ = try Review.regularFile(folder.appendingPathComponent(path))
                        }
                    }
                    return (cut, review, times)
                }.value
                var override: AVPlayerItem?
                if let voice = item.voice {
                    let sound = AVURLAsset(url: voice.url)
                    let picture = AVURLAsset(url: item.media.url)
                    let composition = AVMutableComposition()
                    guard let video = try await picture.loadTracks(withMediaType: .video).first,
                        let audio = try await sound.loadTracks(withMediaType: .audio).first,
                        let v = composition.addMutableTrack(
                            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                        let s = composition.addMutableTrack(
                            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    else { throw ReviewError("The voice take is missing audio.") }
                    try v.insertTimeRange(try await video.load(.timeRange), of: video, at: .zero)
                    v.preferredTransform = try await video.load(.preferredTransform)
                    let begin = clockTime(item.voiceStart)
                    let length = clockTime(min(item.remaining, voice.seconds - item.voiceStart))
                    let range = CMTimeRangeGetIntersection(
                        CMTimeRange(start: begin, duration: length), otherRange: try await audio.load(.timeRange))
                    if range.duration.seconds > 0 {
                        try s.insertTimeRange(range, of: audio, at: clockTime(item.start) + (range.start - begin))
                    }
                    override = AVPlayerItem(asset: composition)
                }
                let opened = Session(cut, review, times, previewItem: override)
                if project.casting?.looks == i { opened.player.isMuted = true }
                opened.takeTitle = project.casting == nil ? "Shot \(i + 1) · " + title : title
                if let noteID {
                    guard let note = review.notes.first(where: { $0.id == noteID }) else {
                        _ = opened.close()
                        throw ReviewError("The note changed. Reopen Notes to refresh.")
                    }
                    opened.seek(note.anchor.frame_index, noteID: noteID)
                } else {
                    opened.seek(presentationIndex(times, at: clockTime(start)))
                }
                session = opened
            } catch { problem = error.localizedDescription }
        }
    }
}
