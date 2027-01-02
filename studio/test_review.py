import copy
import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest
import zlib

import review as r


def mesh():
    vertices = struct.pack("<9f", -1, -1, 0, 1, -1, 0, 0, 1, 0)
    data = r.encode(
        dict(
            asset={"version": "2.0"},
            scene=0,
            scenes=[dict(nodes=[0])],
            nodes=[dict(name="Triangle", mesh=0)],
            meshes=[dict(primitives=[dict(attributes={"POSITION": 0})])],
            accessors=[
                dict(
                    bufferView=0,
                    count=3,
                    componentType=5126,
                    type="VEC3",
                    min=[-1, -1, 0],
                    max=[1, 1, 0],
                )
            ],
            bufferViews=[dict(buffer=0, byteLength=36)],
            buffers=[dict(byteLength=36)],
        )
    )
    data += b" " * (-len(data) % 4)
    return (
        struct.pack(
            "<4sIIII", b"glTF", 2, 28 + len(data) + len(vertices), len(data), 0x4E4F534A
        )
        + data
        + struct.pack("<II", 36, 0x004E4942)
        + vertices
    )


def bitmap(color):
    def chunk(kind, data):
        return (
            struct.pack(">I", len(data))
            + kind
            + data
            + struct.pack(">I", zlib.crc32(kind + data))
        )

    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", 160, 100, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress((b"\0" + color * 160) * 100))
        + chunk(b"IEND", b"")
    )


def fixture(folder):
    r.demo(folder)
    src = folder / "example.json"
    spec = r.read(src)
    (folder / "shape.glb").write_bytes(mesh())
    (folder / "first.png").write_bytes(bitmap(bytes([23, 160, 190])))
    (folder / "second.png").write_bytes(bitmap(bytes([222, 151, 91])))
    spec["items"].extend(
        [
            dict(
                id="colors",
                title="Palette",
                reviewAccess=dict(
                    asset="palette", access="unclassified", previous="v1", fixed=False
                ),
                kind="asset",
                show="Exhibit",
                media=[
                    dict(label="Dawn", path="first.png"),
                    dict(label="Sunset", path="second.png"),
                ],
            ),
            dict(
                id="place",
                title="Pier",
                kind="catalog",
                show="Exhibit",
                season="Studies",
                episode="1910",
                refs=["colors"],
                details="Study · approximate reconstruction",
                media=[dict(label="Reference", path="first.png")],
            ),
            dict(
                id="shape",
                title="Sail",
                kind="model",
                show="Exhibit",
                refs=["place"],
                media=[dict(label="Mesh", path="shape.glb")],
            ),
        ]
    )
    if (folder / "a.mov").exists():
        spec["items"].append(
            dict(
                id="layers",
                title="Two surfaces",
                kind="projection",
                show="Exhibit",
                media=[
                    dict(label="Back", path="a.mov"),
                    dict(label="Front", path="b.mov"),
                ],
            )
        )
    src.write_bytes(r.encode(spec))
    return r.publish(folder / "Exchange", src)


class ReviewTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.root = self.folder / "Exchange"
        self.inbox = self.folder / "Inbox"
        self.doc = fixture(self.folder)
        self.event = dict(
            version=1,
            id="id1",
            library="example",
            author="one",
            action="note",
            item="words-1",
            revision=1,
            anchor={"block": "L1"},
            created=123,
            text="Try again",
            attachments=[],
        )

    def test_editor_clips_are_bound_to_one_direction_edition(self):
        parent = next(i for i in self.doc["items"] if i["kind"] == "direction")
        form = dict(parent, id="clips", subject="clips", kind="audio", refs=[parent["id"]],
                    questions=[], blocks=[dict(id=k, text="Check this cue") for k in ("soundNotesV1","b","c")],
                    media=[dict(file=c*64+".wav", label="Bell") for c in "abc"])
        form.pop("decisionMode", None)
        self.doc["items"].append(form)
        self.doc["work"] = [dict(item=form["id"], state="action", label="Review")]
        with self.assertRaises(ValueError):
            r.validate(self.doc)
        self.doc["work"].append(dict(item=parent["id"], state="waiting", label="Editor"))
        r.validate(self.doc)
        for field, value in (("revision", parent["revision"]+1), ("refs", []), ("blocks", []),
                             ("media", form["media"][:1]*3), ("media", form["media"][:2])):
            self.doc["items"][-1] = dict(form, **{field:value})
            with self.assertRaises(ValueError):
                r.validate(self.doc)

    def test_application_requires_exact_transport_receipt(self):
        result = dict(state="applied", sha256="a"*64)
        doc = dict(self.doc, applications={"evt": result})
        with self.assertRaises(ValueError):
            r.validate(doc)
        doc["acknowledgments"] = {"evt": "a"*64}
        r.validate(doc)
        for state in ("held", "pending", "rejected", "superseded"):
            r.validate(dict(doc, applications={"evt": dict(result, state=state)}))
        for bad in [dict(state="verified"), dict(sha256="b"*64), dict(note="private")]:
            with self.assertRaises(ValueError):
                r.validate(dict(doc, applications={"evt": dict(result, **bad)}))

    def test_producer_stage_requires_current_form_and_active_owner(self):
        spec = self.folder / "example.json"
        raw = r.read(spec)
        raw["items"].append(dict(id="stage", title="Timing", kind="direction",
             questions=[dict(id="point", text="Reviewed?")], blocks=[dict(id="line", text="Timing")],
             decisionMode="stage-v1"))
        spec.write_bytes(r.encode(raw))
        doc = r.publish(self.root, spec)
        doc.update(work=[dict(item="stage", state="action", label="Review")],
                   administration=dict(admins=["device"], members=[dict(id="device", enabled=True, owner=True)]),
                   processingDevices=["device"], producerStages={"stage":["device"]})
        r.validate(doc)
        certified = r.stage_offers(doc)
        self.assertEqual(set(certified), {"stage"})
        self.assertNotEqual(certified, r.stage_offers(dict(doc, id="other")))
        pair = copy.deepcopy(doc)
        pair["administration"]["admins"].append("second")
        pair["administration"]["members"].append(dict(id="second", enabled=True, owner=True))
        pair["processingDevices"].append("second")
        self.assertEqual(certified, r.stage_offers(pair))
        pair["producerStages"]["stage"].append("second")
        both = r.stage_offers(pair)
        self.assertNotEqual(certified, both)
        pair["producerStages"]["stage"].reverse()
        self.assertEqual(both, r.stage_offers(pair))
        self.assertEqual(r.stage_offers(dict(doc, producerStages={"stage": []})), {})
        multi = copy.deepcopy(doc)
        other = dict(next(i for i in multi["items"] if i["id"] == "stage"), id="another", subject="another", title="Other")
        multi["items"].append(other)
        multi["work"].append(dict(item="another", state="action", label="Decide"))
        multi["producerStages"]["another"] = ["device"]
        snapshot = r.stage_offers(multi)
        self.assertEqual(set(snapshot), {"stage","another"})
        self.assertEqual(snapshot["stage"], certified["stage"])
        other["title"] = "Changed"
        updated = r.stage_offers(multi)
        self.assertNotEqual(updated["another"], snapshot["another"])
        self.assertEqual(updated["stage"], snapshot["stage"])
        changed = copy.deepcopy(doc)
        stage = next(i for i in changed["items"] if i["id"] == "stage")
        stage["questions"][0]["text"] = "Different scope?"
        self.assertNotEqual(r.stage_offers(changed), certified)
        stage["blocks"] = []
        with self.assertRaises(ValueError):
            r.stage_offers(changed)
        with self.assertRaises(ValueError):
            r.stage_offers(dict(doc, processingDevices=[]))
        for devices in (["other"], ["device","device"], "device"):
            with self.assertRaises(ValueError):
                r.validate(dict(doc, producerStages={"stage":devices}))
        for field, value in (("enabled",False), ("owner",False)):
            member = doc["administration"]["members"][0]
            member[field] = value
            with self.assertRaises(ValueError):
                r.validate(doc)
            member[field] = True
        doc["items"][-1]["blocks"][0]["id"] = "claim"
        with self.assertRaises(ValueError):
            r.validate(doc)

    def test_scoped_decisions_and_legacy_forms(self):
        spec = self.folder / "example.json"
        raw = r.read(spec)
        item = dict(
            id="draft",
            title="Draft",
            kind="direction",
            questions=[dict(id="story", text="Story and direction")],
            blocks=[dict(id="A", text="A door opens.")],
            decisionMode="draft-v1",
        )
        raw["items"].append(item)
        spec.write_bytes(r.encode(raw))
        doc = r.publish(self.root, spec)
        row = doc["items"][-1]
        self.assertEqual(row["decisionMode"], "draft-v1")
        r.put(self.root / "production.json", r.encode(dict(doc, acknowledgments={"event":"a"*64})), replace=True)
        self.assertEqual({"event":"a"*64}, r.publish(self.root, spec)["acknowledgments"])
        managed = dict(doc, acknowledgments={"event":"a"*64},
                       applications={"event":dict(state="held",sha256="a"*64)})
        r.put(self.root / "production.json", r.encode(managed), replace=True)
        with self.assertRaisesRegex(ValueError, "original receiver"):
            r.publish(self.root, spec)
        self.assertEqual(doc["items"], r.publish(self.root, spec, stage_only=True)["items"])
        self.assertEqual(managed, r.load(self.root))
        event = dict(self.event, action="decision", item="draft", text="Check pacing")
        anchor = event["anchor"] = dict(decision="pass", reviewed="draft-v1")
        with self.assertRaises(ValueError):
            r.event_check(event, doc)
        r.event_check(dict(event, text="Approve for draft"), doc)
        with self.assertRaises(ValueError):
            r.event_check(dict(event, text="Approve for draft", anchor=dict(anchor,block="A",quote="A door opens.")), doc)
        for choice in ("notes", "check", "uncertain", "rework"):
            anchor.update(decision=choice)
            anchor.pop("note", None)
            with self.assertRaises(ValueError):
                r.event_check(event, doc)
            with self.assertRaises(ValueError):
                r.event_check(dict(event, text="  ", anchor=dict(anchor, note="  ")), doc)
            anchor.update(note=event["text"], block="A", quote="A door opens.")
            r.event_check(event, doc)
        for bad in (
            dict(quote="A door closes."),
            dict(reviewed=""),
            dict(decision="release"),
        ):
            with self.assertRaises(ValueError):
                r.event_check(dict(event, anchor=dict(anchor, **bad)), doc)
        with self.assertRaises(ValueError):
            r.event_check(
                dict(event, text="Café", anchor=dict(anchor, note="Cafe\u0301")), doc
            )
        row["decisionMode"] = "stage-v1"
        stage = dict(
            event,
            text="Approve this stage",
            anchor=dict(decision="pass", reviewed="stage-v1"),
        )
        r.event_check(stage, doc)
        with self.assertRaises(ValueError):
            r.event_check(dict(stage, text="Approve for draft"), doc)
        with self.assertRaises(ValueError):
            r.event_check(
                dict(stage, anchor=dict(stage["anchor"], note=stage["text"])), doc
            )
        anchor.update(decision="check", reviewed="stage-v1")
        with self.assertRaises(ValueError):
            r.event_check(event, doc)
        anchor["decision"] = "notes"
        r.put(self.root / "production.json", r.encode(doc), replace=True)
        r.put(self.root / "event-id1.json", r.encode(event))
        self.assertEqual(r.ingest(self.root, self.inbox), 1)
        report = self.inbox / "example"
        self.assertEqual(
            r.read(report / "queue.json")["events"][0]["decision"], "notes"
        )
        self.assertIn("decision · notes", (report / "index.html").read_text())
        row["decisionMode"] = None
        with self.assertRaises(ValueError):
            r.validate(doc)
        row["decisionMode"] = "unrecognized"
        with self.assertRaises(ValueError):
            r.validate(doc)
        row["decisionMode"], row["kind"] = "draft-v1", "story"
        with self.assertRaises(ValueError):
            r.validate(doc)
        del row["decisionMode"]
        anchor.update(decision="pass")
        with self.assertRaises(ValueError):
            r.event_check(event, doc)

    def test_permission_snapshot_and_proposal(self):
        spec = self.folder / "example.json"
        doc = r.read(spec)
        access = dict(
            asset="object1", access="unclassified", previous="v1", fixed=False
        )
        doc["items"].append(
            dict(
                id="permission",
                kind="classification",
                title="Sample",
                reviewAccess=access,
            )
        )
        spec.write_bytes(r.encode(doc))
        published = r.publish(self.root, spec)
        self.assertEqual(published["items"][-1]["reviewAccess"], access)
        proposal = dict(
            self.event,
            item="permission",
            anchor=dict(
                proposedAccess="remote-cleared",
                accessAsset="object1",
                accessPrevious="v1",
            ),
        )
        r.event_check(proposal, published)
        for key, value in (
            ("proposedAccess", "public"),
            ("accessAsset", "other"),
            ("accessPrevious", "v2"),
        ):
            with self.assertRaises(ValueError):
                r.event_check(
                    dict(proposal, anchor={**proposal["anchor"], key: value}), published
                )
        published["items"][-1]["reviewAccess"].update(fixed=True, access="local-only")
        with self.assertRaises(ValueError):
            r.event_check(proposal, published)
        published["items"][0]["reviewAccess"] = access
        with self.assertRaises(ValueError):
            r.validate(published)

    def test_bad_graph(self):
        for refs in (["colors"], ["unknown"], ["place"]):
            doc = copy.deepcopy(self.doc)
            doc["items"][3]["refs"] = refs
            with self.assertRaises(ValueError):
                r.validate(doc)

    def test_immutable(self):
        spec = self.folder / "example.json"
        self.assertEqual(self.doc, r.publish(self.root, spec))
        x = r.read(spec)
        x["items"][1]["title"] = "Modified"
        spec.write_bytes(r.encode(x))
        with self.assertRaises(ValueError):
            r.publish(self.root, spec)
        self.assertEqual(r.load(self.root), self.doc)

    def test_current_episode_phase_hints_only(self):
        spec = self.folder / "example.json"
        raw = r.read(spec)
        raw["items"].append(dict(id="script", title="Script", kind="direction", episode="E01",
                                 blocks=[dict(id="line", text="Morning")]))
        raw["work"] = [dict(item="script", state="waiting", label="In progress")]
        raw["episodePhasesV1"] = {"script":dict(revision="1", script="complete", casting="selected",
                                                 internal="private", audio="bogus")}
        spec.write_bytes(r.encode(raw))
        doc = r.publish(self.root, spec)
        self.assertEqual(doc["episodePhasesV1"], {"script":dict(revision="1", script="complete", casting="selected")})
        raw["episodePhasesV1"]["script"]["revision"] = "2"
        spec.write_bytes(r.encode(raw))
        self.assertNotIn("episodePhasesV1", r.publish(self.root, spec))

    def test_episode_change_queue(self):
        edition = hashlib.sha256(b"place:1").hexdigest()
        cases = [("cast", "Recast characters", ["Guide", "Pilot"], ""),
                 ("scene", "Re-render a scene", ["Dock"], "Evening"),
                 ("script", "Adjust script", [], "Remove the last line")]
        for kind, label, targets, note in cases:
            anchor = dict(episodeRedo=kind, edition=edition, targets=json.dumps(targets), direction=note)
            event = dict(self.event, id=kind, item="place", action="reopen", anchor=anchor,
                         text="\n".join(filter(None, [label, *targets, note])))
            r.put(self.root / f"event-{kind}.json", r.encode(event))
            self.assertIsNone(r.episode_change(event, "superseded"))
            self.assertIsNone(r.episode_change(dict(event, anchor=dict(anchor, targets="bad")), edition))
            self.assertIsNone(r.episode_change(dict(event, anchor=dict(anchor, generationV1="1")), edition))
        for _ in range(2):
            self.assertEqual(r.ingest(self.root, self.inbox), 3)
            folder = self.inbox / self.doc["id"]
            rows = r.read(folder / "queue.json")["events"]
            self.assertEqual({e["changeRequest"]["phase"] for e in rows}, {"cast", "script", "scene"})
            self.assertTrue(all(e["status"] == "reopen" and not e["recheck"] for e in rows))
        updated = copy.deepcopy(self.doc)
        other = next(i for i in updated["items"] if i["id"] == "place")
        updated["items"].append(dict(other, id="more", subject="more"))
        r.report(folder, updated, ["cast"])
        row, = r.read(folder / "queue.json")["events"]
        self.assertTrue(row["recheck"])
        self.assertNotIn("changeRequest", row)

    def test_replay_and_followup(self):
        r.put(self.root / "event-id1.json", r.encode(self.event))
        r.put(
            self.root / "event-id2.json",
            r.encode(dict(self.event, id="id2", author="two", text="Another")),
        )
        for _ in range(2):
            self.assertEqual(r.ingest(self.root, self.inbox), 2)
        r.reply(self.root, "id1", "words-2", "ready", "Check the new wording", "editor")
        self.assertEqual(r.ingest(self.root, self.inbox), 3)
        with self.assertRaises(ValueError):
            r.reply(self.root, "id1", "colors", "ready", "Unrelated", "editor")

    def test_conflicting_return(self):
        f = self.root / "event-id1.json"
        r.put(f, r.encode(self.event))
        r.ingest(self.root, self.inbox)
        f.write_bytes(r.encode(dict(self.event, text="changed")))
        with self.assertRaises(ValueError):
            r.ingest(self.root, self.inbox)
        self.assertEqual(r.read(self.inbox / "example" / f.name), self.event)

    def test_bad_anchor_or_link(self):
        for delta in (
            dict(item="unknown"),
            dict(revision=99),
            dict(attachments=["../outside"]),
            dict(anchor={"block": "bad"}),
            dict(parent="../no"),
        ):
            with self.assertRaises(ValueError):
                r.event_check(dict(self.event, **delta), self.doc)
        doc = copy.deepcopy(self.doc)
        doc["items"][0]["details"] = "A direction"
        with self.assertRaises(ValueError):
            r.validate(doc)

    def test_interrupted_attachment(self):
        x = self.folder / "first.png"
        name = r.media(x)
        f = self.root / name
        f.write_bytes(b"short")
        r.put(
            self.root / "event-id1.json", r.encode(dict(self.event, attachments=[name]))
        )
        with self.assertRaises(ValueError):
            r.ingest(self.root, self.inbox)
        self.assertFalse((self.root / "receipt-id1.json").exists())
        f.write_bytes(x.read_bytes())
        self.assertEqual(r.ingest(self.root, self.inbox), 1)
        self.assertTrue((self.root / "receipt-id1.json").exists())

    def test_symlink(self):
        f = self.root / "event-id1.json"
        f.symlink_to(self.folder / "example.json")
        with self.assertRaises(ValueError):
            r.ingest(self.root, self.inbox)


if __name__ == "__main__":
    unittest.main()


class WorkListTests(unittest.TestCase):
    def test_estimates_only_cover_unrecorded_lines(self):
        plan = dict(token="e"*64, state="ready", credits=18, reserved=0, limit=0, numbers=[2], preserved=[3])
        audio = dict(lines=[dict(number=1,take="a"*64), dict(number=2), dict(number=3)])
        r.validate_generation(dict(generation=plan,mobile=audio))
        for change in (dict(credits=-1), dict(credits=True), dict(numbers=[1,2]), dict(preserved=[]),
                       dict(state="paid"), dict(numbers=[2,2]), dict(token="invalid")):
            with self.assertRaises(ValueError):
                r.validate_generation(dict(generation=dict(plan, **change),mobile=audio))

    def test_rights_checklist_is_bounded_and_cannot_authorize_a_recording(self):
        row = dict(id="S001", kind="voice", reason="study", shots=[])
        report = dict(state="blocked", token="f"*64, count=0, last="none", sources=[row])
        plan = dict(token="e"*64, state="requested", credits=5, reserved=0, limit=0,
                    numbers=[1], preserved=[], rights=report)
        job = dict(generation=plan, mobile=dict(lines=[dict(number=1)]))
        r.validate_generation(job)
        detail = dict(title="Room", origin="Museum", preview="Interior", basis="Catalog",
                      need="Verify", credit="Example", lane="check")
        def check(card):
            r.validate_generation(dict(job, generation=dict(plan, rights=dict(report, sources=[dict(row, detail=card)]))))
        check(detail)
        check(dict(detail, territory="Local", fileCheck="matched"))
        for extra in [dict(territory="Local"),dict(territory="Local",fileCheck="missing"),
                      dict(fileCheck="approved"),dict(fileCheck="matched",territory="/private")]:
            with self.assertRaises(ValueError):
                check(dict(detail, **extra))
        check(dict(detail, credits=75, estimate="New still", until="2099-12-24"))
        for change in [dict(credit="{code}"),dict(credit="x"*73),dict(origin="/secret"),
                       dict(proof="hidden"),dict(credits=True),dict(lane="cleared"),dict(outcome="\n")]:
            with self.assertRaises(ValueError):
                check(dict(detail, **change))
        for changes in [dict(sources=[]), dict(sources=[row, row]), dict(sources=[dict(row, locator="hidden")]),
                        dict(sources=[dict(row, shots=[True])]), dict(last="approve"), dict(state="ready")]:
            with self.assertRaises(ValueError):
                r.validate_generation(dict(job, generation=dict(plan, rights=dict(report, **changes))))
        with self.assertRaises(ValueError):
            r.validate_generation(dict(job, generation=dict(plan, state="ready")))

    def test_mobile_assignments_are_bounded(self):
        audio = dict(token="c"*64, sha256="a"*64, frames=200, fps=24, lines=[], questions={})
        job = dict(state="ready", cues=[], mobile=audio)
        r.validate_mobile(job)
        for bad in [dict(audio, file="../audio"), dict(audio, sha256=""), dict(audio, frames=0),
                    dict(audio, questions={"../x":"test"}), dict(audio, fps=0), dict(audio, outcome="pass")]:
            with self.assertRaises(ValueError):
                r.validate_mobile(dict(job, mobile=bad))
        line = dict(number=1, role="Voice", text="Hello", flags=1, take="b"*64)
        voices = dict(job, cues=[dict(number=1, state="fits")],
                      mobile=dict(audio, fps=0, frames=0, lines=[line]))
        r.validate_mobile(voices)
        for bad in [dict(line, take="../x"), dict(line, number=3), dict(line, flags=-1)]:
            with self.assertRaises(ValueError):
                r.validate_mobile(dict(voices, mobile=dict(voices["mobile"], lines=[bad])))

    def test_handoff_accepts_only_published_claim_lines(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            r.demo(root)
            doc = r.load(root / "Exchange")
            item = next(i for i in doc["items"] if i["id"] == "words-2")
            item["kind"] = "direction"
            doc["work"] = [dict(state="waiting", item="words-2", label="Review")]
            doc["activity"] = {"words-2": dict(state="stalled", since=1, checked=2)}
            step = dict(kind="research", claims={"C001": [item["blocks"][0]["id"]]}, key="a"*64)
            doc["steps"] = {"words-2": step}
            r.validate(doc)
            for invalid in (dict(step, kind="inspect"), dict(step, claims={"C001": ["private"]}),
                            dict(step, ok=True), dict(step, key="unknown"),
                            dict(step, extra="secret")):
                with self.assertRaises(ValueError):
                    r.validate(dict(doc, steps={"words-2": invalid}))
            job = dict(token="b"*64, state="available", cues=[])
            handoff = dict(kind="listen", key="a"*64, assignment=job)
            r.validate(dict(doc, steps={"words-2": handoff}))
            ready = dict(job, state="ready", code="B"*12,
                         cues=[dict(number=1, state="timing", overMS=41)])
            r.validate(dict(doc, steps={"words-2": dict(handoff, kind="recordings", assignment=ready)}))
            mix = dict(token="c"*64, lines=[], questions={}, sha256="a"*64, fps=24, frames=48)
            quick = dict(job, state="ready", code="B"*12, mobile=mix, episodeReview="episode-v1")
            r.validate(dict(doc, steps={"words-2": dict(handoff, assignment=quick)}))
            for bad in (dict(quick, episodeReview="unexpected"), dict(job, episodeReview="episode-v1"),
                        dict(quick, mobile=dict(mix, outcome="held"))):
                with self.assertRaises(ValueError):
                    r.validate(dict(doc, steps={"words-2": dict(handoff, assignment=bad)}))
            remote = dict(job, state="ready", code="B"*12, remoteRequested=True)
            r.validate(dict(doc, steps={"words-2": dict(handoff, assignment=remote)}))
            release = dict(remote, remoteStatus="clearance", deliveryKey="d"*64)
            r.validate(dict(doc, steps={"words-2": dict(handoff, assignment=release)}))
            r.validate(dict(doc, steps={"words-2": dict(handoff, assignment=dict(job, scriptHold=True))}))
            for invalid in [dict(job, remoteStatus="clearance"), dict(job, scriptHold=1),
                            dict(release, deliveryKey="invalid"), dict(release, remoteStatus="transfer"),
                            dict(remote, remoteStatus="invented"), dict(job, remoteRequested=True), dict(remote, remoteRequested=1),
                            dict(remote, mobile={}), dict(remote, generation={}),
                            dict(job, state="ready"), dict(job, path="secret"), dict(job, token="bad"),
                            dict(job, code="B"*12), ready]:
                with self.assertRaises(ValueError):
                    r.validate(dict(doc, steps={"words-2": dict(handoff, assignment=invalid)}))
            doc["activity"]["words-2"]["state"] = "running"
            with self.assertRaises(ValueError):
                r.validate(doc)

    def test_picture_dispatch_only_for_a_waiting_direction(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            r.demo(root)
            doc = r.load(root / "Exchange")
            row = next(i for i in doc["items"] if i["id"] == "words-2")
            row["kind"] = "direction"
            doc["work"] = [dict(item=row["id"], state="waiting", label="Dispatch")]
            progress = dict(revision=row["revision"], phase="retry", next="Check the saved output.", since=1, due=120)
            r.validate(dict(doc, executionV1={row["id"]:progress}))
            for change in (dict(revision=999), dict(phase="approved"), dict(next=""),
                           dict(due=1), dict(since=True), dict(grant=True)):
                with self.assertRaises(ValueError):
                    r.validate(dict(doc, executionV1={row["id"]:dict(progress, **change)}))
            job = dict(key="f"*64, state="ready", shots=7)
            doc["pictureDispatch"] = {row["id"]:job}
            r.validate(doc)
            for field, value in [("key","bad"), ("shots",True), ("state","approved"), ("path","local")]:
                doc["pictureDispatch"][row["id"]] = dict(job, **{field:value})
                with self.assertRaises(ValueError):
                    r.validate(doc)
            doc["pictureDispatch"][row["id"]] = job
            doc["work"][0]["state"] = "history"
            with self.assertRaises(ValueError):
                r.validate(doc)

    def test_work_is_bounded_and_preview_must_match(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            r.demo(root)
            doc = r.load(root / "Exchange")
            row = next(i for i in doc["items"] if i["id"] == "words-2")
            row["kind"] = "direction"
            doc["work"] = [dict(item=row["id"], state="waiting", label="Check")]
            job = dict(kind="mix", state="open", due=5000, key="a"*64)
            doc["productionWork"] = {row["id"]:job}
            r.validate(doc)
            for state in ("claimed", "overdue"):
                doc["productionWork"][row["id"]] = dict(job, state=state, openedAt=10, requestedAt=11, acceptedAt=12)
                r.validate(doc)
            for fields in [dict(raised=10,state="claimed"),dict(openedAt=10,requestedAt=12,acceptedAt=11,state="claimed"),dict(openedAt=True),dict(acceptedAt=11),dict(openedAt=11,raised=10),
                           dict(openedAt=10,acceptedAt=11),dict(openedAt=10,acceptedAt=9,state="claimed"),
                           dict(openedAt=10,acceptedAt=11,raised=12,state="overdue")]:
                doc["productionWork"][row["id"]] = dict(job, **fields)
                with self.assertRaises(ValueError):
                    r.validate(doc)
            for field, value in [("key","bad"), ("due",False), ("state","approved"),
                                 ("path","local"), ("found",-1), ("preview",row["id"])]:
                doc["productionWork"][row["id"]] = dict(job, **{field:value})
                with self.assertRaises(ValueError):
                    r.validate(doc)

            for kind in ("archive","casting"):
                for found,missing in ((0,7),(3,4),(7,0)):
                    result = dict(kind=kind, state="prepared", due=5000, found=found, unmatched=missing)
                    doc["productionWork"][row["id"]] = result
                    r.validate(doc)
                for bad in (dict(unmatched=-1), dict(unmatched=True), dict(unmatched=5000),
                            dict(state="open"), dict(kind="mix"), dict(found=0,unmatched=0)):
                    doc["productionWork"][row["id"]] = dict(result,**bad)
                    with self.assertRaises(ValueError):
                        r.validate(doc)

    def test_verified_preview_must_reference_current_waiting_edition(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            r.demo(root)
            doc = r.load(root / "Exchange")
            row = next(i for i in doc["items"] if i["id"] == "words-2")
            row["kind"] = "direction"
            parent=row["id"]
            cut = dict(row,id="board",subject="board",kind="cut",refs=[parent],blocks=[],
                       media=[dict(file="c"*64+".mp4",label="Watch")])
            doc["items"].append(cut)
            doc["work"] = [dict(item=parent,state="waiting",label="Check"),
                           dict(item="board",state="library",label="Watch")]
            doc["pictureDispatch"] = {parent:dict(key="a"*64,state="complete",shots=3)}
            task=dict(kind="scenes",state="open",due=4000,preview="board")
            doc["productionWork"] = {parent:task}
            r.validate(doc)
            for decision in ("pass","rework","uncertain","conflict"):
                task.update(boardReview=decision)
                r.validate(doc)
            mix = dict(kind="mix", state="failed", due=4000, overrunCue="C-E01-S02-003",
                       timingCheck="picture", affectedLines=8)
            doc["productionWork"][parent] = mix
            r.validate(doc)
            for field, bad in (("overrunCue","private log"), ("timingCheck","approved"), ("affectedLines",True), ("state","open"), ("state","queued")):
                doc["productionWork"][parent] = dict(mix, **{field:bad})
                with self.assertRaises(ValueError):
                    r.validate(doc)
            doc["productionWork"][parent] = task
            task.update(sceneCount=2, boardReview="pass", motion=dict(shots=3,briefs=2,references=1,prompts=0,clips=0))
            r.validate(doc)
            for field,bad in (("shots",None),("shots",4),("briefs",3),("references",True),("clips",-1),("prompts",4)):
                original=task["motion"][field]
                task["motion"][field]=bad
                with self.assertRaises(ValueError):
                    r.validate(doc)
                task["motion"][field]=original
            for stage in ("references","changes","verify"):
                task.update(state="prepared",shotStage=stage)
                r.validate(doc)
            for bad in (dict(shotStage="unknown"),dict(shotStage="review"),
                        dict(shotCard="board"),dict(shotStage="review",shotCard="board"),dict(state="open")):
                doc["productionWork"][parent] = dict(task,**bad)
                with self.assertRaises(ValueError):
                    r.validate(doc)
            doc["productionWork"][parent] = task
            stage = dict(row,id="shots",subject="shots",decisionMode="stage-v1",
                         questions=[dict(id="shots",text="Checked?")])
            preview = dict(doc,items=doc["items"]+[stage],
                work=doc["work"]+[dict(item="shots",state="action",label="Review")],
                administration=dict(admins=["device"],members=[dict(id="device",enabled=True,owner=True)]),
                processingDevices=["device"],producerStages={"shots":["device"]},
                productionWork={parent:dict(task,shotStage="review",shotCard="shots")})
            r.validate(preview)
            stage["questions"][0]["id"]="timing"
            with self.assertRaises(ValueError):
                r.validate(preview)
            for plan in ("references", "editorial"):
                stage["questions"][0]["id"] = plan
                job = dict(task,shotStage="references") if plan == "references" else dict(kind="inspect",state="prepared",due=1)
                job.pop("key",None)
                job.update(dispatchStage=plan,dispatchCard="shots")
                preview["productionWork"][parent]=job
                r.validate(preview)
                for field, value in (("episode","E88"),("revision",row["revision"]+1),("decisionMode","draft-v1")):
                    before=stage[field]
                    stage[field]=value
                    with self.assertRaises(ValueError):
                        r.validate(preview)
                    stage[field]=before
                if plan == "editorial":
                    twin=dict(row,id="twin",subject="twin")
                    duplicate=dict(preview,items=preview["items"]+[twin],
                        work=preview["work"]+[dict(item="twin",state="waiting",label="Check")],
                        productionWork={parent:job,"twin":job})
                    with self.assertRaises(ValueError):
                        r.validate(duplicate)
                for outcome in ("access","verify","feedback","briefs" if plan=="references" else "revision"):
                    projected=dict(job,dispatchStage=outcome)
                    del projected["dispatchCard"]
                    preview["productionWork"][parent]=projected
                    r.validate(preview)
                for bad in (dict(dispatchCard="missing"),dict(key="a"*64),dict(dispatchStage="feedback")):
                    preview["productionWork"][parent]=dict(job,**bad)
                    with self.assertRaises(ValueError):
                        r.validate(preview)
            del task["shotStage"]
            del task["motion"]
            task.update(sceneCount=8)
            r.validate(doc)
            for bad in (0, True, 5001, "8"):
                task.update(sceneCount=bad)
                with self.assertRaises(ValueError):
                    r.validate(doc)
            del task["sceneCount"]
            task.update(boardReview="approved-animation")
            with self.assertRaises(ValueError):
                r.validate(doc)
            task.update(boardReview="pass")
            del task["preview"]
            with self.assertRaises(ValueError):
                r.validate(doc)
            for value in ([],{},parent,"missing"):
                task.update(preview=value)
                with self.assertRaises(ValueError):
                    r.validate(doc)
            task.update(preview="board")
            for key,value in (("episode","other"),("revision",100),("refs",[])):
                doc["items"][-1]=dict(cut,**{key:value})
                with self.assertRaises(ValueError):
                    r.validate(doc)

    def test_activity_is_optional_and_waiting_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            r.demo(root)
            path, lib = root / "example.json", root / "Exchange"
            spec = r.read(path)
            spec["items"] = []
            spec["work"] = [dict(item="words-2", state="waiting", label="Check")]
            for state in ("queued", "running", "checking", "stalled"):
                update = dict(state=state, since=10, checked=20)
                spec["activity"] = {"words-2": update}
                r.put(path, r.encode(spec), replace=True)
                doc = r.publish(lib, path)
                self.assertEqual(doc["activity"], spec["activity"])
            for invalid in (
                {"words-1": update}, {"words-2": dict(update, since=21)},
                {"words-2": dict(update, state="approved")},
                {"words-2": dict(update, since=True)},
                {"words-2": dict(update, path="private")},
            ):
                with self.assertRaises(ValueError):
                    r.validate(dict(doc, activity=invalid))
            with self.assertRaises(ValueError):
                r.validate(dict(doc, work=[dict(spec["work"][0], state="action")]))
            del spec["activity"]
            r.put(path, r.encode(spec), replace=True)
            self.assertNotIn("activity", r.publish(lib, path))

    def test_assignment_refresh_preserves_editions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            r.demo(root)
            path, lib = root / "example.json", root / "Exchange"
            spec = r.read(path)
            old = r.load(lib)["items"]
            spec["items"] = []
            spec["work"] = [dict(item="words-2", state="action", label="Read")]
            r.put(path, r.encode(spec), replace=True)
            current = r.publish(lib, path)
            self.assertEqual(current["items"], old)
            for item, state in [
                ("words-1", "action"),
                ("missing", "history"),
                ("words-2", "other"),
            ]:
                spec["work"] = [dict(item=item, state=state, label="Read")]
                r.put(path, r.encode(spec), replace=True)
                with self.assertRaises(ValueError):
                    r.publish(lib, path)
                self.assertEqual(r.load(lib), current)
            spec["work"] = []
            r.put(path, r.encode(spec), replace=True)
            self.assertEqual(r.publish(lib, path)["work"], [])


class ArtworkChecks(unittest.TestCase):
    def test_artwork_gallery_scope(self):
        device = "a"*64
        image = "c"*64 + ".jpg"
        parent = dict(show="Demo",season="",episode="E1",revision=2)
        gallery = dict(parent,kind="direction",refs=["base","movie"],media=[dict(file=image,label="Shot")])
        items = dict(base=parent, gallery=gallery)
        panel = dict(shot="S1",scene="1",file=image,gallery="gallery",suggestion="check")
        doc = dict(artworkReviews=dict(base=dict(key="b"*64,owners=[device],rows=[panel])),
                   processingDevices=[device],work=[dict(item="gallery",state="library")],
                   administration=dict(admins=[device],members=[dict(id=device,enabled=True,owner=True)]),
                   productionWork=dict(base=dict(dispatchStage="briefs",boardReview="pass",
                       preview="movie",sceneCount=1,motion=dict(shots=1))))
        r.validate_artwork(doc, items, {"base"})
        original = "e"*64+".jpg"
        items["old"] = dict(gallery,media=[dict(file=original,label="Shot")])
        doc["work"].append(dict(item="old",state="library"))
        panel["previous"] = [dict(gallery="old",file=original,shot="S1",scene="1",number=0,total=1)]
        r.validate_artwork(doc,items,{"base"})
        for target,key,value in [(items["old"],"revision",1),(panel["previous"][0],"shot","S2"),
                                 (panel["previous"][0],"number",1),(panel["previous"][0],"total",2),
                                 (panel["previous"][0],"scene","2"),(panel["previous"][0],"file",image),
                                 (items["old"]["media"][0],"label","Other"),(panel,"previous",[]),
                                 (panel,"previous",panel["previous"]*2),(doc["work"][1],"state","waiting")]:
            old = target[key]
            target[key] = value
            with self.assertRaises(ValueError):
                r.validate_artwork(doc,items,{"base"})
            target[key] = old
        for target,key,value in [(gallery,"revision",1),(panel,"file","d"*64+".jpg"),
                                  (panel,"suggestion","generate"),(doc,"processingDevices",[])]:
            old = target[key]
            target[key] = value
            with self.assertRaises(ValueError):
                r.validate_artwork(doc,items,{"base"})
            target[key] = old
