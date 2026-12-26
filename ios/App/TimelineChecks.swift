#if REVIEW_SMOKE && targetEnvironment(simulator)
    import AVFoundation
    import UIKit

    extension TimelinePlayer {
        // Run against either a picked project folder or its ZIP in a disposable simulator.
        func runArchiveChecks() async {
            let docs = URL.documentsDirectory
            do {
                for _ in 0..<500 where !ready && problem == nil {
                    try await Task.sleep(for: .milliseconds(50))
                }
                if let problem { throw ReviewError(problem) }
                guard ready else { throw ReviewError("Timeline preview timed out.") }
                let before = project.shots[0].frames
                project.shots[0].frames = max(1, before - 1)
                dirty = true
                guard feedbackOnExit(.submit) == nil, feedbackOnExit(.discard) == nil,
                      project.shots[0].frames == before, feedbackOnExit(.back) == nil,
                      feedbackOnExit(.submit)?.shots[0].frames == before
                else { throw ReviewError("A discarded edit entered the export.") }
                toggle()
                try await Task.sleep(for: .milliseconds(1100))
                tick()
                pause()
                guard frame > 0 else { throw ReviewError("Project playback stalled.") }
                var count = 0, reviews = 0, audio = 0
                var sources: [URL: (Source, [CMTime])] = [:]
                for shot in project.shots {
                    for take in shot.takes {
                        let folder = project.directory.appendingPathComponent(project.notesDirectory)
                            .appendingPathComponent(shot.id).appendingPathComponent(take.id).appendingPathComponent("review")
                        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("review.json").path) else { continue }
                        let url = take.media.url
                        if sources[url] == nil {
                            let asset = AVURLAsset(url: url)
                            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                                throw ReviewError("No picture track.")
                            }
                            let duration = try await asset.load(.duration)
                            sources[url] = (try Source.identify(url, name: url.lastPathComponent),
                                try presentationTimes(asset, track: track, duration: duration))
                        }
                        guard let (source, times) = sources[url] else { throw ReviewError("Missing source.") }
                        let review = try Review.load(folder, matching: source, times: times)
                        reviews += 1
                        count += review.notes.count
                        for item in review.notes.flatMap(\.attachments) {
                            let file = try Review.regularFile(folder.appendingPathComponent(item))
                            if file.pathExtension == "wav" {
                                guard try AVAudioPlayer(contentsOf: file).duration > 0 else { throw ReviewError("Empty recording.") }
                                audio += 1
                            }
                        }
                    }
                }
                let alternatives = project.shots.filter { $0.takes.count > 1 }.count
                if ProcessInfo.processInfo.environment["REVIEW_NAVIGATION"] != nil {
                    try await checkNavigation()
                }
                if ProcessInfo.processInfo.environment["REVIEW_FEEDBACK"] != nil {
                    try await checkFeedback(original: count)
                }
                let report = "PASS frames=\(project.frameCount) shots=\(project.shots.count) comparisons=\(alternatives) reviews=\(reviews) notes=\(count) recordings=\(audio)"
                try report.write(to: docs.appendingPathComponent("passed.txt"), atomically: true, encoding: .utf8)
            } catch {
                try? error.localizedDescription.write(to: docs.appendingPathComponent("failed.txt"), atomically: true, encoding: .utf8)
            }
        }

        private func checkFeedback(original: Int) async throws {
            func wait() async throws {
                for _ in 0..<800 {
                    if let problem { throw ReviewError(problem) }
                    if !working && ready { return }
                    try await Task.sleep(for: .milliseconds(40))
                }
                throw ReviewError("Feedback check timed out.")
            }
            let fm = FileManager.default
            guard let file = project.fileName, let first = project.comparisons.first,
                try project.feedback().count == original
            else { throw ReviewError("Incomplete project notes.") }
            let url = project.directory.appendingPathComponent(file)
            let before = try Data(contentsOf: url)
            compare(at: first.index)
            try await wait()
            seek(5)
            for (n, shared, text) in [(left, true, "Shared feedback"), (left, false, "Feedback A"),
                                      (right, false, "Feedback B")] {
                reviewTake(n, all: shared)
                try await wait()
                guard let editor = session else { throw ReviewError("Missing editor.") }
                let id = editor.addText()
                editor.change(id) { $0.transcript = text }
                if shared {
                    let edit = try await editor.prepareMarkup(for: id)
                    let mark = Mark(kind: .oval, ink: .yellow, size: .medium,
                                    points: [CGPoint(x: 0.12, y: 0.25), CGPoint(x: 0.5, y: 0.7)])
                    try await editor.saveMarkup(edit, marks: [mark])
                }
                guard editor.close() else { throw ReviewError("Failed to save note.") }
                session = nil
            }
            hearB = true
            guard a.isMuted, !b.isMuted, selectedTake == right else { throw ReviewError("Wrong B audio routing.") }
            hearB = false
            guard !a.isMuted, b.isMuted, selectedTake == left else { throw ReviewError("Wrong A audio routing.") }
            let rows = try project.feedback()
            let added = rows.filter { ["Shared feedback", "Feedback A", "Feedback B"].contains($0.note.transcript) }
            guard rows.count == original + 3, added.count == 3, added.filter(\.all).count == 1,
                added.allSatisfy({ abs(($0.timelineTime ?? -1) - Double(first.start + 5) / project.rate) < 0.05 }),
                let bNote = added.first(where: { $0.note.transcript == "Feedback B" }), bNote.take == right,
                let shared = added.first(where: \.all), shared.note.markup?.count == 1
            else { throw ReviewError("Incorrect scope or timeline time.") }
            assign(right, toB: false)
            try await wait()
            guard bNote.take == left else { throw ReviewError("Note lost its take after swapping sides.") }
            reviewTake(bNote.take, at: bNote.shot, noteID: bNote.note.id)
            try await wait()
            guard session?.currentNote?.id == bNote.note.id, session?.close() == true else {
                throw ReviewError("Wrong note after reopening.")
            }
            session = nil
            save()
            guard !working, try Data(contentsOf: url) == before else { throw ReviewError("Note changed OTIO.") }
            let old = project
            for rating in [4, 5] {
                change({ $0[index].takes[left].rating = rating }, reload: false)
                save()
                try await wait()
                guard project.fileName == file, !dirty else { throw ReviewError("Save changed revision.") }
            }
            let reloaded = try await EditTimeline.read(file, in: project.directory)
            guard reloaded.shots[index].takes[left].rating == 5, try reloaded.feedback().count == rows.count,
                try fm.contentsOfDirectory(atPath: project.directory.path).filter({ $0.hasSuffix(".otio") }).count == 1
            else { throw ReviewError("Repeated save failed.") }
            do {
                _ = try old.saved(newRevision: false)
                throw CocoaError(.fileWriteUnknown)
            } catch is ReviewError {}
            let revision = try reloaded.saved(newRevision: true)
            guard revision.fileName != file else { throw ReviewError("New revision failed.") }
            let exported = try await BackgroundTransfer.run("Test feedback ZIP") { try reloaded.exportFeedback() }
            do {
                _ = try IncomingDocument.read(exported.url)
                throw CocoaError(.fileReadCorruptFile)
            } catch let error as ReviewError where error.localizedDescription.contains("feedback export") {}
            try "PASS notes=\(rows.count) export=\(exported.size)".write(to: URL.documentsDirectory.appendingPathComponent("feedback.txt"),
                                                                      atomically: true, encoding: .utf8)
        }

        private func checkNavigation() async throws {
            func waitForPreview() async throws {
                for _ in 0..<500 {
                    if let problem { throw ReviewError(problem) }
                    if ready { return }
                    try await Task.sleep(for: .milliseconds(40))
                }
                throw ReviewError("Comparison preview timed out.")
            }
            func checkPicture() async throws {
                func layers(_ view: UIView) -> [AVPlayerLayer] {
                    [view.layer as? AVPlayerLayer].compactMap { $0 } + view.subviews.flatMap(layers)
                }
                for _ in 0..<75 {
                    let visible = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                        .flatMap { $0.windows }.flatMap(layers).filter { $0.isReadyForDisplay }
                    if visible.contains(where: { $0.player === a }),
                       !comparing || visible.contains(where: { $0.player === b }) { return }
                    try await Task.sleep(for: .milliseconds(40))
                }
                throw ReviewError("No picture at shot \(index + 1) in \(mode.rawValue) at frame \(frame).")
            }
            let points = project.comparisons
            let choices = project.shots.map(\.selected)
            guard !points.isEmpty else { throw ReviewError("Expected alternate takes.") }
            var frameOffset = 0
            for (i, clip) in project.shots.enumerated() {
                let marker = points.first { $0.index == i }
                guard marker?.start == (clip.takes.count > 1 ? frameOffset : nil) else {
                    throw ReviewError("Marker does not match shot timing.")
                }
                frameOffset += clip.frames
            }
            go(0)
            switchMode(.compare)
            try await waitForPreview()
            try await checkPicture()
            guard index == points[0].index else { throw ReviewError("Compare did not find the first pair.") }
            for forward in [true, false] {
                for point in forward ? Array(points.dropFirst()) : Array(points.dropLast().reversed()) {
                    let target = forward ? points.first { $0.index > index } : points.last { $0.index < index }
                    guard target == point else { throw ReviewError("Incorrect comparison order.") }
                    compare(at: point.index)
                    try await waitForPreview()
                    try await checkPicture()
                    guard comparing, index == point.index, startFrame == point.start, frame == 0,
                        left != right, a.currentItem != nil, b.currentItem != nil, !playing
                    else { throw ReviewError("Comparison did not open at the start of both takes.") }
                }
            }
            seek(min(6, span - 1))
            let expected = startFrame + frame
            switchMode(.review)
            try await waitForPreview()
            try await checkPicture()
            guard frame == expected, !dirty, project.shots.map(\.selected) == choices else {
                throw ReviewError("Navigation changed the cut or lost the playhead.")
            }
            if ProcessInfo.processInfo.environment["REVIEW_PLAYING_JUMP"] != nil {
                guard points.count >= 2 else { throw ReviewError("Need a second comparison.") }
                func assertStopped(_ expected: Int) async throws {
                    try await waitForPreview()
                    try await Task.sleep(for: .milliseconds(450))
                    tick()
                    guard index == expected, frame == 0, !playing,
                        a.rate == 0, b.rate == 0, a.timeControlStatus == .paused, b.timeControlStatus == .paused,
                        abs(a.currentTime().seconds) < 0.001, abs(b.currentTime().seconds) < 0.001
                    else { throw ReviewError("Unexpected playback after jumping to shot \(expected + 1).") }
                }
                for style in Layout.allCases {
                    layout = style
                    toggle()
                    try await Task.sleep(for: .milliseconds(500))
                    tick()
                    guard playing, frame > 0 else { throw ReviewError("Expected active playback.") }
                    let target = index == points[0].index ? points[1].index : points[0].index
                    compare(at: target)
                    try await assertStopped(target)
                    // Switch again while a synchronized start is scheduled.
                    toggle()
                    compare(at: points.last!.index)
                    try await assertStopped(points.last!.index)
                    compare(at: points[0].index)
                    try await waitForPreview()
                }
                layout = .side
                for repeatPair in [false, true] {
                    loop = repeatPair
                    seek(span - 12)
                    toggle()
                    for _ in 0..<60 {
                        try await Task.sleep(for: .milliseconds(40))
                        tick()
                        if !playing || (frame > 0 && frame < span / 2) { break }
                    }
                    if repeatPair {
                        guard playing, frame > 0, frame < span / 2, a.rate > 0, b.rate > 0 else {
                            throw ReviewError("Loop did not restart the pair.")
                        }
                    } else {
                        guard !playing, frame == span - 1, a.rate == 0, b.rate == 0 else {
                            throw ReviewError("Loop Off failed to stop.")
                        }
                    }
                }
                assign(right, toB: false)
                try await assertStopped(points[0].index)
                guard !dirty, project.shots.map(\.selected) == choices else {
                    throw ReviewError("Playback changed edit decisions.")
                }
                try "PASS stopped at zero in all layouts, scheduled starts, assignment and loop on/off\n"
                    .write(to: URL.documentsDirectory.appendingPathComponent("playback.txt"), atomically: true, encoding: .utf8)
            }
            if ProcessInfo.processInfo.environment["REVIEW_PAIR"] != nil {
                compare(at: points[0].index)
                try await waitForPreview()
                try await checkPicture()
            }
            let timings = points.map { "\($0.index):\($0.start)" }.joined(separator: ",")
            try "PASS navigation \(timings)".write(to: URL.documentsDirectory.appendingPathComponent("navigation.txt"),
                                                  atomically: true, encoding: .utf8)
        }

        func runProjectChecks() async {
            let docs = URL.documentsDirectory
            func require(_ test: Bool, _ message: String) throws {
                if !test { throw ReviewError(message) }
            }
            func waitReady() async throws {
                for _ in 0..<500 {
                    if let problem { throw ReviewError(problem) }
                    if ready && !working {
                        try await Task.sleep(for: .milliseconds(250))
                        return
                    }
                    try await Task.sleep(for: .milliseconds(40))
                }
                throw ReviewError("Preview timed out")
            }
            func check(_ message: String) {
                try? message.write(to: docs.appendingPathComponent("stage.txt"), atomically: true, encoding: .utf8)
            }
            do {
                check("timeline")
                try await waitReady()
                try require(project.frameCount == 5665 && project.shots.count == 37, "Wrong episode length")
                go(9)
                try require(startFrame == 1430 && shot.frames == 114, "Wrong clip bounds")
                seek(1430 + 12)
                switchMode(.compare)
                check("compare")
                try await waitReady()
                try require(comparing && frame == 12 && span == 114, "Bad comparison position")
                toggle()
                try await Task.sleep(for: .milliseconds(950))
                tick()
                let diagnostics =
                    "F \(frame) A \(a.currentTime().seconds) B \(b.currentTime().seconds) rate \(a.rate) \(b.rate) / \(String(describing:a.currentItem?.error)) \(String(describing:b.currentItem?.error))"
                pause()
                try require(
                    frame > 15 && abs(a.currentTime().seconds - b.currentTime().seconds) < 0.1,
                    "Comparison drift or stalled playback \(diagnostics)")
                check("rating and selection")
                change(
                    {
                        $0[9].takes[1].rating = 5
                        $0[9].takes[1].verdict = "favorite"
                    }, reload: false)
                promote(1)
                try await waitReady()
                try require(shot.selected == 1, "Selection failed")
                seek(12)
                check("review")
                reviewTake(1)
                try await waitReady()
                guard let notes = session else { throw ReviewError("Take review did not open") }
                let noteID = notes.addText()
                notes.change(noteID) { $0.transcript = "Check this frame" }
                let edit = try await notes.prepareMarkup(for: noteID)
                let mark = Mark(
                    kind: .oval, ink: .yellow, size: .medium,
                    points: [CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.4, y: 0.4)])
                try await notes.saveMarkup(edit, marks: [mark])
                let anchor = notes.review.notes[0].anchor
                try require(notes.close(), "Review could not close")
                session = nil
                switchMode(.edit)
                try await waitReady()
                trim(head: true, delta: 3)
                try require(shot.frames == 111, "Trim failed")
                change({ $0.swapAt(9, 10) }, focus: 10)
                undo()
                try require(index == 9, "Undo failed")
                undo(true)
                try await waitReady()
                check("save")
                let file = try project.saveRevision()
                let reloaded = try await EditTimeline.read(file, in: docs)
                try require(
                    reloaded.frameCount == 5662 && reloaded.shots[10].active.rating == 5
                        && reloaded.shots[10].active.id == shot.active.id, "OTIO round trip failed")
                project = reloaded
                reviewTake(1)
                try await waitReady()
                try require(
                    session?.review.notes.first?.anchor == anchor && session?.review.notes.first?.markup == [mark],
                    "Notes moved after trim")
                _ = session?.close()
                session = nil
                check("safety")
                do {
                    _ = try ProjectMedia.resolve("../Episode04.otio", in: docs)
                    throw CocoaError(.fileReadUnknown)
                } catch is ReviewError {}
                let quick = try await EditTimeline.make(
                    docs, paths: ["Media/fruit.mp4", "Media/tram.mp4"], compare: true)
                try require(quick.shots.count == 1 && quick.shots[0].takes.count == 2, "Quick audition failed")
                let fresh = try await EditTimeline.make(
                    docs, paths: ["Media/fruit.mp4", "Media/tram.mp4"], compare: false)
                _ = try fresh.saveRevision()
                switchMode(.compare)
                try await waitReady()
                seek(40)
                dirty = false
                try "PASS \(file)".write(
                    to: docs.appendingPathComponent("passed.txt"), atomically: true, encoding: .utf8)
            } catch {
                try? error.localizedDescription.write(
                    to: docs.appendingPathComponent("failed.txt"), atomically: true, encoding: .utf8)
            }
        }
    }
#endif
