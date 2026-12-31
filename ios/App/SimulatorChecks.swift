#if REVIEW_SMOKE && targetEnvironment(simulator)
    import AVFoundation
    import UIKit

    // Linked only by scripts/smoke-ios.sh, in a disposable simulator container.
    extension Session {
        private func checkPlayerControls() async throws {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 3)!
                buffer.frameLength = buffer.frameCapacity
                buffer.floatChannelData![0].update(repeating: 0, count: 44100)
                buffer.floatChannelData![0].advanced(by: 44100).update(repeating: 0.001, count: 88200)
                try file.write(from: buffer)
            }
            let neighbors = PlaybackMarkers.adjacent([1.0, 1.01, 1.02], at: 1.010001)
            precondition(neighbors.previous == 1 && neighbors.next == 1.02)
            seek(2)
            step(-1)
            precondition(frame == 1)
            step(1)
            precondition(frame == 2)
            seek(0)
            let quiet = await ReviewWaveform.peaks(url, bins: 10, through: 0.9)
            let cue = await ReviewWaveform.peaks(url, bins: 10, through: 2, from: 1.2)
            precondition(quiet.max() == 0 && (cue.min() ?? 0) > 0)
            toggle()
            preview.toggle(url, beforePlay: pause)
            precondition(!playing && preview.playing)
            preview.seek(1.3, in: url)
            preview.toggle(url, beforePlay: pause)
            precondition(!preview.playing && preview.position >= 1.2)
            preview.toggle(url, beforePlay: pause)
            toggle()
            precondition(playing && !preview.playing && preview.url == nil)
            seek(0)
            let m = ProjectMedia(path: "sample.wav", url: url, seconds: 3, rate: 0)
            var trimmed = AuditionTake(label: "Trim", media: m, voice: m, voiceStart: 0.25)
            trimmed.trimVoice(by: 3.5)
            precondition(trimmed.remainingVoice == 0 && trimmed.voiceStart == 3.75)
            trimmed.trimVoice(by: -3.5)
            precondition(trimmed.voiceStart == 0.25)
            let takes = ["A", "B"].map { AuditionTake(label: "Voice " + $0, media: m, voice: m, voiceStart: 0.25) }
            let round = CastingRound(role: "Guide", characters: [], characterShotID: nil, voices: 0, looks: nil,
                cues: [.init(id: "a", text: "Here."), .init(id: "b", text: "There.")],
                poses: [], starts: [[0, 1], [0, 1]], duration: 2)
            let project = EditTimeline(directory: url.deletingLastPathComponent(), name: "Voices", rate: 24,
                shots: [.init(name: "Samples", takes: takes, frames: 48)], casting: round)
            let cast = CastingAudio()
            defer { cast.stop() }
            cast.play([0, 1], in: project, round: round, cue: 1)
            try await Task.sleep(for: .milliseconds(180))
            cast.pause()
            precondition(!cast.playing && cast.focus == 0 && cast.position >= 1)
            cast.seek(1.5, in: project, round: round, cue: 1)
            precondition(!cast.playing && cast.position == 1.5)
            cast.resume(in: project, round: round, cue: 1)
            for _ in 0..<80 where cast.focus == 0 { try await Task.sleep(for: .milliseconds(25)) }
            precondition(cast.focus == 1 && cast.playing && cast.position >= 1)
            cast.seek(-1, in: project, round: round, cue: 1)
            precondition(cast.position == 1)
            cast.stop()
            let key = String(repeating: "f", count: 64)
            let row = DeskItem(id: key, subject: key, title: "Voices", kind: "direction",
                show: "Show", season: "", episode: "E01", details: "", revision: 1, refs: [],
                blocks: [.init(id: "checkpointV1", text: "cast"), .init(id: "guide", text: "Guide"),
                         .init(id: "pilot", text: "Pilot")],
                questions: nil, decisionMode: nil, media: ["guide-3", "guide-1", "pilot-3"].map {
                    DeskItem.Media(file: key + ".wav", label: $0)
                }, reviewAccess: nil)
            let form = DeskCheckpoint(row)!
            precondition(form.voices("guide").map(\.label) == ["A", "B"])
            let answer = DeskCheckpoint.Answer(outcome: "verify", picks: ["guide": form.voices("guide")[0].code, "pilot": "3"])
            precondition(form.response(answer, played: ["pilot-3", "guide-1"]) == nil)
            let valid = form.response(answer, played: ["pilot-3", "guide-3"])
            precondition(valid?.anchor["guide"] == "3" && valid?.anchor["pilot"] == "3")
        }

        func runSmokeTest() async {
            let docs = URL.documentsDirectory
            let passed = docs.appendingPathComponent("passed.txt")
            do {
                let fixture = cut.source.path == "variable.mov"
                if fixture {
                    precondition(times.map { Int(($0.seconds * 1000).rounded()) } == [0, 100, 300, 400, 800])
                    try await checkPlayerControls()
                    seek(-1)
                    precondition(frame == 0)
                    jump(1)
                    precondition(frame == 4)
                    jump(-1)
                    precondition(frame == 0)
                }
                for _ in 0..<100 where player.currentItem?.status != .readyToPlay {
                    try await Task.sleep(for: .milliseconds(50))
                }
                toggle()
                for _ in 0..<100 where frame == 0 {
                    try await Task.sleep(for: .milliseconds(50))
                }
                pause()
                precondition(frame > 0, "Playback did not advance")
                seek(fixture ? 2 : times.count / 3)
                let target = frame
                let empty = try await prepareMarkup()
                try await saveMarkup(empty, marks: [])
                precondition(review.notes.isEmpty, "Opening markup must not create an empty note")
                let id = addText()
                change(id) {
                    $0.transcript = "Check the cut here."
                    $0.edited = true
                }
                change(id) { $0.finish(.success("late recognition")) }
                let edit = try await prepareMarkup()
                let marks = try checkDrawing(edit.image.size)
                try await saveMarkup(edit, marks: marks)
                precondition(review.notes.count == 1 && review.notes[0].id == id)
                let reopened = try await prepareMarkup(for: id)
                precondition(reopened.note.markup == marks && reopened.original != nil)
                try await saveMarkup(reopened, marks: [])
                precondition(review.notes[0].screenshot == reopened.original && review.notes[0].markup == nil)
                let plain = try await prepareMarkup(for: id)
                try await saveMarkup(plain, marks: marks)
                precondition(review.notes[0].original_screenshot == reopened.original)
                let clean = try Data(contentsOf: cut.folder.appendingPathComponent(reopened.original!))
                let annotated = try Data(
                    contentsOf: cut.folder.appendingPathComponent(review.notes[0].screenshot!))
                precondition(clean != annotated && UIImage(data: clean)?.size == UIImage(data: annotated)?.size)
                if fixture {
                    seek(1)
                    screenshot()
                    while savingImage { try await Task.sleep(for: .milliseconds(50)) }
                    precondition(review.notes.last?.screenshot != nil && review.notes.last?.markup == nil)
                    seek(3)
                    let fresh = try await prepareMarkup()
                    try await saveMarkup(fresh, marks: marks)
                    precondition(review.notes.count == 3 && review.notes.last?.anchor.frame_index == 3)
                    precondition(
                        review.notes.last?.original_screenshot != nil && review.notes.last?.screenshot != nil)
                    seek(target)
                }
                while savingImage { try await Task.sleep(for: .milliseconds(50)) }
                guard let shot = review.notes.first?.screenshot,
                    let image = UIImage(contentsOfFile: cut.folder.appendingPathComponent(shot).path)
                else {
                    throw ReviewError(problem ?? "Screenshot missing")
                }
                if fixture { precondition(image.size == CGSize(width: 160, height: 90)) }
                let restored = try Review.load(cut.folder, matching: cut.source, times: times)
                precondition(restored.notes.first?.transcript == "Check the cut here.")
                precondition(restored.notes.first?.anchor.frame_index == target)
                if fixture {
                    try await checkResume(restored, in: docs)
                    try checkDeletion(restored)
                    try await checkVideoFolder(restored, in: docs)
                    try await checkZIPLink(restored, in: docs)
                    try await checkStableExport(restored)
                }
                try checkImport(restored, in: docs)
                let archive = try await Task.detached { [cut, review] in try cut.archive(review) }.value
                try FileManager.default.copyItem(at: archive, to: docs.appendingPathComponent("review.zip"))
                if fixture && ProcessInfo.processInfo.environment["REVIEW_KEEP_OPEN"] == nil {
                    let removed = lastDeleted!
                    precondition(close() && lastDeleted == nil)
                    precondition(
                        !FileManager.default.fileExists(
                            atPath: cut.folder.appendingPathComponent(removed.audio).path))
                    precondition(
                        FileManager.default.fileExists(atPath: cut.folder.appendingPathComponent(shot).path))
                }
                if fixture && ProcessInfo.processInfo.environment["REVIEW_KEEP_OPEN"] != nil {
                    checkOnOpen(imported: nil, chosen: nil)
                    while busy != nil { try await Task.sleep(for: .milliseconds(30)) }
                    guard let location else { throw ReviewError("Couldn’t reopen the folder link.") }
                    checkFolder(location, saving: true)
                    while busy != nil { try await Task.sleep(for: .milliseconds(30)) }
                    if let prompt = folderPrompt { throw ReviewError(prompt.detail) }
                }
                try
                    "PASS: \(times.count) frames, frame \(frame), \(Int(image.size.width))×\(Int(image.size.height))"
                    .write(to: passed, atomically: true, encoding: .utf8)
            } catch {
                try? error.localizedDescription.write(
                    to: docs.appendingPathComponent("failed.txt"), atomically: true, encoding: .utf8)
            }
        }

        private func checkStableExport(_ saved: Review) async throws {
            let original = try cut.prepareExport(saved)
            let before = try Data(contentsOf: original.url)
            precondition(original.url.pathExtension == "fesrev")
            let zip = try cut.prepareExport(saved, zipCopy: true)
            precondition(zip.url.lastPathComponent.hasSuffix(".fesreview.zip"))
            for url in [original.url, zip.url] {
                guard case .review(let incoming) = try IncomingDocument.read(url) else {
                    throw ReviewError("An ordinary review was mistaken for a project.")
                }
                precondition(incoming.review.notes == saved.notes)
                let candidate = try await incoming.match(cut.video, existing: cut)
                precondition(!candidate.needsConfirmation)
                let merged = try incoming.merge(candidate)
                precondition(merged.notes == saved.notes)
            }
            precondition(original.url.deletingLastPathComponent().path == Cut.exports.path)
            precondition(before.count == original.size)
            transfer(destination: .drive)
            while busy != nil { try await Task.sleep(for: .milliseconds(20)) }
            precondition(driveUpload?.url == original.url)
            driveUpload = nil
            var changed = saved
            changed.notes[0].transcript += " Edit after sharing."
            let next = try cut.prepareExport(changed)
            precondition(next.url != original.url)
            let incoming = try ReviewPackage(next.url)
            let different = try await incoming.match(cut.video, existing: cut)
            precondition(different.needsConfirmation && different.changes.pull.count == 1)
            let unchanged = try Review.load(cut.folder, matching: cut.source, times: times)
            precondition(unchanged.notes == saved.notes)
            do {
                _ = try await incoming.match(original.url)
                preconditionFailure("Accepted a non-movie")
            } catch is ReviewError {}
            let impostor = URL.documentsDirectory.appendingPathComponent("Wrong/variable.mov")
            do {
                _ = try await incoming.match(impostor)
                preconditionFailure("Accepted a different cut")
            } catch is ReviewError {}
            let after = try Data(contentsOf: original.url)
            precondition(before == after)
            try Data("incomplete".utf8).write(to: next.url)
            let repaired = try cut.prepareExport(changed)
            precondition(repaired.url != next.url && repaired.size > 100)
            let untouched = try Data(contentsOf: next.url)
            precondition(untouched == Data("incomplete".utf8))
            checkExport(original, at: nil)
            precondition(folderNotice?.contains("cancelled") == true)
            checkExport(original, at: original.url)
            for _ in 0..<150 where folderNotice?.hasPrefix("Checking") == true {
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(folderNotice?.contains("matches") == true)
            checkExport(original, at: next.url)
            for _ in 0..<150 where problem == nil { try await Task.sleep(for: .milliseconds(20)) }
            precondition(problem?.contains("differs") == true)
            problem = nil
            folderNotice = nil
            try FileManager.default.removeItem(at: next.url)
        }

        private func checkZIPLink(_ saved: Review, in docs: URL) async throws {
            let fm = FileManager.default
            let scratch = docs.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: scratch) }
            let peer = Cut(root: scratch, source: cut.source, count: 0, modified: Date())
            for sub in ["audio", "frames"] {
                try fm.createDirectory(
                    at: peer.folder.appendingPathComponent(sub), withIntermediateDirectories: true)
            }
            let blank = Review(source: cut.source)
            try blank.save(to: peer.folder)
            var remote = saved
            var voice = Note(anchor, voice: true)
            voice.finish(.success("Voice test"))
            let wav = cut.folder.appendingPathComponent(voice.audio)
            try Data("Test recording".utf8).write(to: wav)
            defer { try? fm.removeItem(at: wav) }
            remote.notes.append(voice)
            let external = ReviewZIP(url: docs.appendingPathComponent("Drive.zip"))
            func put(_ review: Review) throws {
                let file = try cut.archive(review)
                defer { try? fm.removeItem(at: file.deletingLastPathComponent()) }
                try Data(contentsOf: file).write(to: external.url, options: .atomic)
            }
            try put(remote)
            let session = Session(peer, blank, times)
            session.checkZIP(external, importingCopy: true)
            try await waitForZIP(session)
            let actual = try session.review.signatures(in: peer.folder)
            let expected = try remote.signatures(in: cut.folder)
            precondition(actual == expected && peer.zipLink == nil && session.reviewZIP == nil)
            session.checkZIP(external)
            try await waitForZIP(session)
            precondition(session.reviewZIP != nil && peer.zipLink != nil)
            session.change(saved.notes[0].id) { $0.transcript = "Local change" }
            remote.notes[1].transcript = "Remote change"
            try put(remote)
            session.checkZIP(external, saving: true)
            try await waitForZIP(session)
            precondition(session.review.notes[1].transcript == "Remote change" && session.close())
            let restored = try Review.load(peer.folder, matching: peer.source, times: times)
            let resumed = Session(peer, restored, times)
            resumed.checkOnOpen(imported: nil, chosen: nil)
            try await waitForZIP(resumed)
            precondition(resumed.reviewZIP != nil && resumed.review.notes[0].transcript == "Local change")
            let verify = try external.sync(peer, local: blank, times: times, importingCopy: true)
            precondition(
                verify.review.notes[0].transcript == "Local change"
                    && verify.review.notes[1].transcript == "Remote change")
            resumed.change(saved.notes[0].id) { $0.transcript = "Local conflict" }
            remote.notes[0].transcript = "Remote conflict"
            try put(remote)
            let before = try Data(contentsOf: external.url)
            resumed.checkZIP(external, saving: true)
            while resumed.busy != nil { try await Task.sleep(for: .milliseconds(20)) }
            precondition(resumed.folderPrompt?.zipConflict != nil)
            let unchanged = try Data(contentsOf: external.url)
            precondition(before == unchanged)
            resumed.folderPrompt = nil
            resumed.checkZIP(external, saving: true, keepBoth: true)
            try await waitForZIP(resumed)
            precondition(resumed.review.notes.count == 5 && resumed.close())
            var wrong = remote
            wrong.source = Source(
                path: remote.source.path, sha256: "different", size_bytes: remote.source.size_bytes)
            try put(wrong)
            do {
                _ = try external.sync(peer, local: restored, times: times, saving: true)
                preconditionFailure("Linked a ZIP for another cut")
            } catch is ReviewError {}
        }

        private func waitForZIP(_ session: Session, line: Int = #line) async throws {
            while session.busy != nil { try await Task.sleep(for: .milliseconds(20)) }
            if let prompt = session.folderPrompt {
                throw ReviewError("ZIP check at line \(line): \(prompt.detail)")
            }
        }

        private func checkResume(_ saved: Review, in docs: URL) async throws {
            let movie = docs.appendingPathComponent("variable.mov")
            let fm = FileManager.default
            let listed = Cut.recent().first { $0.source.sha256 == cut.source.sha256 }!
            let alternate = URL(fileURLWithPath: listed.root.path, isDirectory: false)
            precondition(alternate.path == listed.root.path && alternate != listed.root)
            let same = Cut(
                root: alternate, source: listed.source, count: listed.count, modified: listed.modified,
                workingURL: listed.folder)
            background(true)
            background(false)
            let (reopened, review, times) = try await Cut.open(same.video, existing: same)
            let session = Session(reopened, review, times)
            precondition(session.frame == frame && review.notes == saved.notes && session.close())
            let (imported, again, _) = try await Cut.open(movie)
            precondition(imported.folder.path == listed.folder.path && again.notes == saved.notes)
            try fm.removeItem(at: listed.video)
            for missing in [true, false] {
                if !missing { try Data("changed".utf8).write(to: listed.video) }
                do {
                    _ = try await Cut.open(listed.video, existing: listed)
                    preconditionFailure("Accepted invalid movie")
                } catch is OfflineVideoError {}
                let exported = try listed.exportWithoutPlayback()
                precondition(fm.fileExists(atPath: exported.url.path))
                do {
                    try listed.relink(exported.url)
                    preconditionFailure("Accepted different file")
                } catch is ReviewError {}
                try listed.relink(movie)
                let (_, restored, _) = try await Cut.open(listed.video, existing: listed)
                precondition(restored.notes == saved.notes)
            }
        }

        private func checkVideoFolder(_ saved: Review, in docs: URL) async throws {
            let fm = FileManager.default
            let movie = cut.source.path
            let location = VideoFolder(directory: docs, movie: movie)
            let folder = docs.appendingPathComponent(location.reviewName)
            let choices = try VideoFolder.movies(in: docs)
            precondition(choices == [movie])
            let initial = try location.sync(cut, local: saved, times: times, saving: false)
            precondition(initial.remembered && !fm.fileExists(atPath: folder.path))
            let first = try location.sync(cut, local: saved, times: times, saving: true)
            precondition(first.review.notes == saved.notes && first.remembered)
            let external = try Review.load(folder, matching: cut.source, times: times)
            precondition(external.notes.count == saved.notes.count)
            let before = try external.signatures(in: folder)
            let local = try saved.signatures(in: cut.folder)
            precondition(before == local)

            // Simulate a second device with no local notes or folder grant.
            let root = docs.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: root) }
            let copy = Cut(root: root, source: cut.source, count: 0, modified: Date())
            for dir in ["audio", "frames"] {
                try fm.createDirectory(
                    at: copy.folder.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try fm.copyItem(at: cut.video, to: copy.video)
            let blank = Review(source: cut.source)
            try blank.save(to: copy.folder)
            let opened = Session(copy, blank, times)
            opened.checkOnOpen(imported: location.video, chosen: location)
            while opened.busy != nil { try await Task.sleep(for: .milliseconds(30)) }
            if let prompt = opened.folderPrompt { throw ReviewError(prompt.detail) }
            let imported = try opened.review.signatures(in: copy.folder)
            precondition(imported == before && opened.location != nil)
            let linked = try copy.folderLink!.resolve()
            precondition(linked.sameLocation(as: location))
            precondition(opened.close())

            var remote = external
            remote.notes[0].transcript = "Edited by the desktop"
            try remote.save(to: folder)
            var mine = opened.review
            mine.notes[1].transcript = "Edited on the phone"
            try mine.save(to: copy.folder)
            let next = Session(copy, mine, times)
            next.checkOnOpen(imported: nil, chosen: nil)
            while next.busy != nil { try await Task.sleep(for: .milliseconds(30)) }
            if let prompt = next.folderPrompt { throw ReviewError(prompt.detail) }
            precondition(next.review.notes[0].transcript == remote.notes[0].transcript)
            precondition(next.review.notes[1].transcript == mine.notes[1].transcript)
            next.deleteNote(next.review.notes[2].id)
            next.checkFolder(linked, saving: true)
            while next.busy != nil { try await Task.sleep(for: .milliseconds(30)) }
            if let prompt = next.folderPrompt { throw ReviewError(prompt.detail) }
            let reduced = try Review.load(folder, matching: cut.source, times: times)
            precondition(reduced.notes.count == 2 && reduced.notes[1].transcript == mine.notes[1].transcript)
            precondition(reduced.notes[1].screenshot == external.notes[1].screenshot)
            next.undoDelete()
            precondition(next.review.notes.count == 3)
            precondition(next.close())

            var changed = reduced
            changed.notes[0].transcript = "New desktop edit"
            try changed.save(to: folder)
            var conflict = next.review
            conflict.notes[0].transcript = "New mobile edit"
            do {
                _ = try linked.sync(copy, local: conflict, times: times, saving: true)
                preconditionFailure("Conflicting edits were silently overwritten")
            } catch is VideoFolder.Conflict {}
            let untouched = try Review.load(folder, matching: cut.source, times: times)
            precondition(untouched.notes == changed.notes)
            let both = try linked.sync(copy, local: conflict, times: times, saving: true, keepBoth: true)
            precondition(both.review.notes.count == 4)
            precondition(
                Set(both.review.notes.map(\.transcript)).isSuperset(of: ["New desktop edit", "New mobile edit"]))

            // Leave a Mac-compatible sidecar with the same notes as the independent ZIP export.
            var original = both.review
            original.notes = saved.notes.map { initial in
                var current = both.review.notes.first { $0.id == initial.id }!
                current.transcript = initial.transcript
                return current
            }
            let restored = try linked.sync(copy, local: original, times: times, saving: true)
            let confirmed = try restored.review.signatures(in: copy.folder)
            precondition(confirmed == before)
            var voice = Note(anchor, voice: true)
            voice.finish(.success("Retain the voice recording"))
            let audio = Data("Voice attachment".utf8)
            try audio.write(to: copy.folder.appendingPathComponent(voice.audio))
            var spoken = restored.review
            spoken.notes.append(voice)
            _ = try linked.sync(copy, local: spoken, times: times, saving: true)
            let withAudio = try Review.load(folder, matching: cut.source, times: times)
            let externalWAV = folder.appendingPathComponent(withAudio.notes.last!.audio)
            let actual = try Data(contentsOf: externalWAV)
            precondition(actual == audio)
            _ = try linked.sync(copy, local: restored.review, times: times, saving: true)
            precondition(!fm.fileExists(atPath: externalWAV.path))
            let lockFile = folder.appendingPathComponent(".lock")
            try Data().write(to: lockFile)
            let lock = try FileHandle(forWritingTo: lockFile)
            precondition(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            do {
                _ = try linked.sync(copy, local: blank, times: times, saving: true)
                preconditionFailure("Saved while the desktop had the review locked")
            } catch is ReviewError {}
            try lock.close()
            let wrong = docs.appendingPathComponent("Wrong")
            try fm.createDirectory(at: wrong, withIntermediateDirectories: false)
            try Data("wrong cut".utf8).write(to: wrong.appendingPathComponent(movie))
            do {
                _ = try VideoFolder(directory: wrong, movie: movie).sync(
                    copy, local: blank, times: times, saving: true)
                preconditionFailure("A same-name video with different bytes was accepted")
            } catch is ReviewError {}
            precondition(!fm.fileExists(atPath: wrong.appendingPathComponent(location.reviewName).path))
        }

        private func checkDeletion(_ saved: Review) throws {
            func persisted() throws -> [Note] {
                try Review.load(cut.folder, matching: cut.source, times: times).notes
            }
            let marked = saved.notes[0]
            for note in saved.notes { deleteNote(note.id) }
            let empty = try persisted()
            precondition(empty.isEmpty && review.notes.isEmpty && currentNote == nil)
            for _ in saved.notes { undoDelete() }
            let restored = try persisted()
            precondition(restored == saved.notes && lastDeleted == nil)

            // Two notes share a frame and an attachment. Only the requested ID should disappear.
            let id = addText()
            let audio = "audio/\(id.uuidString.lowercased()).wav"
            let url = cut.folder.appendingPathComponent(audio)
            let bytes = Data("voice fixture".utf8)
            try bytes.write(to: url)
            change(id) {
                $0.state = .transcribing
                $0.audio = audio
                $0.screenshot = marked.screenshot
            }
            precondition(currentNote?.id == id)
            deleteNote(id)
            deleteNote(id)
            finishTranscription(id, .success("Finished after deletion"))
            precondition(currentNote == marked && review.notes == saved.notes)
            let withoutVoice = try persisted()
            precondition(withoutVoice == saved.notes)
            undoDelete()
            let withVoice = try persisted()
            precondition(withVoice.last?.id == id && withVoice.last?.transcript == "Finished after deletion")
            precondition(withVoice.last?.state == .ready && lastDeleted == nil && currentNote?.id == id)
            let retained = try Data(contentsOf: url)
            precondition(retained == bytes)
            deleteNote(id)
            let final = try persisted()
            precondition(final == saved.notes && lastDeleted?.id == id)
        }

        private func checkDrawing(_ size: CGSize) throws -> [Mark] {
            var draft = MarkupDraft([])
            let oval = Mark(
                kind: .oval, ink: .yellow, size: .medium,
                points: [
                    CGPoint(x: 0.52, y: 0.18), CGPoint(x: 0.74, y: 0.86),
                ])
            draft.commit(oval)
            precondition(draft.hit(CGPoint(x: 0.63, y: 0.53), in: size) == oval)
            let moved = oval.moved(by: CGSize(width: 0.04, height: 0.02))
            draft.commit(moved)
            precondition(draft.marks.count == 1 && draft.selected == moved)
            draft.delete()
            precondition(draft.marks.isEmpty)
            draft.undo()
            precondition(draft.marks == [moved])
            draft.redo()
            precondition(draft.marks.isEmpty)
            draft.undo()
            let label = Mark(
                kind: .text, ink: .yellow, size: .medium, points: [CGPoint(x: 0.31, y: 0.33)],
                text: "Hold on this detail")
            draft.commit(label)
            let arrow = Mark(
                kind: .arrow, ink: .yellow, size: .medium,
                points: [
                    CGPoint(x: 0.41, y: 0.39), CGPoint(x: 0.57, y: 0.50),
                ])
            draft.commit(arrow)
            var pen = Mark(
                kind: .pen, ink: .cyan, size: .small,
                points: [
                    CGPoint(x: 0.16, y: 0.72), CGPoint(x: 0.26, y: 0.65), CGPoint(x: 0.39, y: 0.68),
                ])
            draft.commit(pen)
            pen.ink = .pink
            draft.commit(pen)
            precondition(draft.marks.count == 4 && draft.hit(pen.points[1], in: size) == pen)
            draft.delete()
            try Mark.validate(draft.marks)
            return draft.marks
        }

        private func checkImport(_ saved: Review, in directory: URL) throws {
            let fm = FileManager.default
            let scratch = directory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: scratch) }
            for dir in ["audio", "frames"] {
                try fm.createDirectory(at: scratch.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            let empty = Review(source: saved.source)
            let imported = try empty.merging(saved, from: cut.folder, into: scratch)
            precondition(imported.notes.count == saved.notes.count)
            precondition(imported.notes[0].markup == saved.notes[0].markup)
            precondition(imported.notes[0].original_screenshot != saved.notes[0].original_screenshot)
            let again = try imported.merging(saved, from: cut.folder, into: scratch)
            precondition(again.notes == imported.notes)
            var changed = saved
            changed.notes[0].transcript = "Conflicting edit"
            do {
                _ = try imported.merging(changed, from: cut.folder, into: scratch)
                preconditionFailure("A conflicting edit was accepted")
            } catch is ReviewError {}
            let unchanged = try Review.load(scratch, matching: saved.source, times: times)
            precondition(unchanged.notes == imported.notes)
            let intent = FeedbackLink.WriteIntent(before: Data(repeating: 1, count: 100),
                                                   after: Data(repeating: 2, count: 200))
            for length in 0...200 {
                let partial = intent.after.prefix(length) + intent.before.dropFirst(length)
                precondition(intent.matches(partial))
                precondition(!intent.matches(partial + Data([3])))
            }
            precondition(!intent.matches(intent.after.prefix(99)))
            let remoteSignatures = try changed.signatures(in: cut.folder)
            let conflict = try Reconciliation(local: imported, remote: changed,
                here: imported.signatures(in: scratch), there: remoteSignatures, base: [:], keepBoth: true)
            precondition(conflict.pull.count == 1)
            let both = try imported.applying(conflict.localNotes, taking: conflict.pull, from: cut.folder, into: scratch)
            let replay = try Reconciliation(local: both, remote: changed,
                here: both.signatures(in: scratch), there: remoteSignatures, base: [:], keepBoth: true)
            precondition(replay.pull.isEmpty && replay.localNotes == both.notes)
            func reject(_ bad: Review) throws {
                try bad.save(to: scratch)
                do {
                    _ = try Review.load(scratch, matching: saved.source, times: times)
                    preconditionFailure("Invalid review accepted")
                } catch is ReviewError {}
            }
            var bad = saved
            bad.schema_version = 2
            try reject(bad)
            bad = saved
            bad.source = Source(path: "changed.mov", sha256: "different", size_bytes: saved.source.size_bytes)
            try reject(bad)
            bad = saved
            bad.notes[0].screenshot = "frames/../hidden.png"
            try reject(bad)
            bad = saved
            bad.notes[0].original_screenshot = "frames/../../private.png"
            try reject(bad)
            bad = saved
            bad.notes[0].markup?[0].points = [CGPoint(x: -1, y: 0)]
            try reject(bad)
            var interrupted = Note(anchor, voice: true)
            interrupted.state = .transcribing
            let audio = scratch.appendingPathComponent(interrupted.audio)
            try Data("retained audio".utf8).write(to: audio)
            try Review(source: saved.source, notes: [interrupted]).save(to: scratch)
            let recovered = try Review.load(scratch, matching: saved.source, times: times)
            precondition(recovered.notes[0].state == .interrupted && recovered.notes[0].audio == interrupted.audio)
        }
    }
#endif
