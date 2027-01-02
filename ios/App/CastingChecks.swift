#if REVIEW_SMOKE && targetEnvironment(simulator)
import AVFoundation
import UIKit

extension TimelinePlayer {
    func runCastingChecks(_ round: CastingRound) async {
        let docs = URL.documentsDirectory
        let audio = CastingAudio()
        defer { audio.stop() }
        do {
            guard let name = project.fileName else { throw ReviewError("Missing timeline.") }
            let url = project.directory.appendingPathComponent(name)
            let before = try Data(contentsOf: url)
            let original = try CastingBallot.read(project)
            var count = 0
            if let v = round.voices {
                var draft = original
                if let row = draft.choice(project.shots[v].takes[0]) {
                    draft.decideVoice(row.id, group: row.shot_id, recast: 6, keep: true)
                    guard draft.newVoices == 5 else { throw ReviewError("Recast capacity failed.") }
                    draft.decideVoice(row.id, group: row.shot_id, recast: 5, keep: false)
                    guard draft.newVoices == 6 else { throw ReviewError("Restore full round.") }
                    draft.decideVoice(row.id, group: row.shot_id)
                    guard draft.cloneIfLocal == false else { throw ReviewError("Unexpected clone request.") }
                    draft.decideVoice(row.id, group: row.shot_id, clone: true)
                    guard draft.newVoices == nil, draft.cloneIfLocal == true,
                          draft.choice(project.shots[v].takes[0])?.status == .select
                    else { throw ReviewError("Final selection failed.") }
                }
                for i in project.shots[v].takes.indices {
                    audio.play([i], in: project, round: round, cue: round.timed ? 1 : nil)
                    for _ in 0..<60 {
                        try await Task.sleep(for: .milliseconds(40))
                        if audio.error != nil || (audio.playing && audio.position > round.range(i, 1).lowerBound + 0.12) { break }
                    }
                    guard audio.focus == i, audio.playing, audio.position > round.range(i, 1).lowerBound
                    else { throw ReviewError(audio.error ?? "Audition failed \(i) focus=\(audio.focus) playing=\(audio.playing) time=\(audio.position).") }
                    count += 1
                }
                audio.stop()
                if round.cues.count >= 3 && round.timed {
                    audio.loop = true
                    audio.play([0, 1], in: project, round: round, cue: 1)
                    for next in [1, 0] {
                        for _ in 0..<200 where audio.focus != next {
                            try await Task.sleep(for: .milliseconds(40))
                        }
                        guard audio.focus == next && audio.playing else { throw ReviewError("Line playlist failed.") }
                    }
                    audio.stop()
                }
            }
            if let l = round.looks {
                for look in project.shots[l].takes {
                    let full = try await CastingRound.art(look, pose: nil)
                    if !round.poses.isEmpty {
                        let left = try await CastingRound.art(look, pose: 0)
                        let right = try await CastingRound.art(look, pose: 1)
                        guard left.size.width * 2 == full.size.width, left.pngData() != right.pngData()
                        else { throw ReviewError("Wrong pose.") }
                    }
                }
            }
            guard try CastingBallot.read(project) == original else { throw ReviewError("Preview changed ballot.") }
            var revised = original
                if let first = round.characters.first,
                    let field = CharacterProfile.keys.first(where: { first.fields[$0] != nil })
                {
                    for candidate in round.characters { revised.update(candidate.id, vote: .select) }
                    revised.update(first.id, vote: .select, reason: "Character round trip")
                    revised.annotate(first.id, field: field, text: "Keep the opening contrast.")
                    guard
                        revised.choices.filter({ $0.shot_id == round.characterShotID && $0.status == .select }).count
                            == 1
                    else { throw ReviewError("Duplicate character") }
                }
            for (j, group) in project.shots.enumerated() {
                for (i, take) in group.takes.enumerated() {
                    revised.update(take.id, vote: [.select, .select, .shortlist, .pass, .retake, .unrated][min(i,5)])
                }
                revised.update(group.takes[0].id, vote: .select, reason: "Simulator round trip")
                guard revised.choice(group.takes[1])?.status == .unrated else { throw ReviewError("Duplicate selections.") }
                reviewTake(0, at: j, seconds: j == round.voices ? round.range(0,1).lowerBound : 0)
                for _ in 0..<600 where working { try await Task.sleep(for: .milliseconds(40)) }
                guard let editor = session else { throw ReviewError(problem ?? "Missing editor.") }
                if j == round.looks && !editor.player.isMuted { throw ReviewError("Look was audible.") }
                let id = editor.addText()
                editor.change(id) { $0.transcript = "Candidate note" }
                if j == round.looks {
                    let edit = try await editor.prepareMarkup(for: id)
                    let mark = Mark(kind: .oval, ink: .yellow, size: .medium,
                                    points: [CGPoint(x: 0.12, y: 0.25), CGPoint(x: 0.5, y: 0.7)])
                    try await editor.saveMarkup(edit, marks: [mark])
                }
                guard editor.close() else { throw ReviewError("Note save failed.") }
                session = nil
            }
            try revised.save(project, replacing: original)
            guard try CastingBallot.read(project) == revised else { throw ReviewError("Lost ballot.") }
            if revised != original {
                do {
                    try original.save(project, replacing: original)
                    throw ReviewError("Stale ballot overwrote changes.")
                } catch where error.localizedDescription.contains("changed elsewhere") {}
            }
            let reopened = try await EditTimeline.read(name, in: project.directory)
            guard reopened.casting != nil, try CastingBallot.read(reopened) == revised else {
                throw ReviewError("Reopened project lost casting decisions.")
            }
            let snapshot = project
            _ = try await Task.detached { try snapshot.exportFeedback() }.value
            guard try Data(contentsOf: url) == before else { throw ReviewError("Timeline changed.") }
                let report =
                    "PASS casting voices=\(count) looks=\(round.looks.map { project.shots[$0].takes.count } ?? 0) timed=\(round.timed) characters=\(round.characters.count) choices=\(revised.choices.count)"
            try report.write(to: docs.appendingPathComponent("passed.txt"), atomically: true, encoding: .utf8)
        } catch {
            try? error.localizedDescription.write(to: docs.appendingPathComponent("failed.txt"), atomically: true, encoding: .utf8)
        }
    }
}
#endif
