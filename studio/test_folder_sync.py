"""Two simulated devices and a disconnected producer. No cloud or real material."""

import hashlib
import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import folder_sync as bridge
import review as r
from test_review import fixture


class FolderSync(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        base = Path(temp.name).resolve()
        fixture(base)
        self.base = base
        self.local = base / "Exchange"
        self.remote = base / "provider"
        self.inbox = base / "Inbox"

    def sync(self, **kwargs):
        return bridge.run(self.local, self.remote, self.inbox, **kwargs)

    def event(self, ident, **extra):
        event = dict(
            version=1,
            library="example",
            id=ident,
            author="device-" + ident,
            item="words-2",
            revision=2,
            action="note",
            text="Check the ending",
            created=1,
            anchor={"block": "L2"},
            attachments=[],
        )
        event.update(extra)
        r.put(self.remote / f"event-{ident}.json", r.encode(event))
        return event

    def test_withdrawal_preserves_history_and_other_files(self):
        self.sync(send=True)
        doc = r.load(self.local)
        keep = next(x for x in doc["items"] if x["id"] == "colors")["media"][0]["file"]
        content = b"test footage"
        name = hashlib.sha256(content).hexdigest() + ".mp4"
        row = dict(id="sample", subject="sample", kind="cut", revision=1, title="Test cut",
                   show="Example", episode="One", season="One", details="", refs=[], blocks=[],
                   media=[dict(file=name, label="Sample")])
        doc["items"].append(row)
        doc.setdefault("work", [])
        r.put(self.local / name, content)
        r.put(self.local / "production.json", r.encode(doc), replace=True)
        self.sync(send=True)
        marker = dict(library=doc["id"], items={row["id"]: name})
        r.put(self.local / ".withdrawn-media.json", r.encode(marker))
        (self.local / name).unlink()
        (self.remote / name).unlink()
        (self.remote / keep).unlink()
        self.sync(send=True)
        self.assertEqual(r.load(self.remote)["items"], doc["items"])
        self.assertTrue((self.remote / keep).is_file())
        self.assertFalse((self.remote / name).exists())
        self.assertFalse((self.remote / ".withdrawn-media.json").exists())
        with self.assertRaises(ValueError):
            bridge.publication_media(self.local, dict(doc, work=[dict(item=row["id"])]))
        with self.assertRaises(ValueError):
            bridge.publication_media(self.local, dict(doc, id="other"))
        duplicate = dict(row, id="another")
        with self.assertRaises(ValueError):
            bridge.publication_media(self.local, dict(doc, items=doc["items"]+[duplicate]))

    def test_signed_feedback_device_slots_and_tamper(self):
        import base64
        import json
        import subprocess

        self.sync(send=True)
        name = bridge.provision(self.inbox, self.remote, "example", "tablet")
        slot = r.read(self.remote / name)
        self.assertEqual(self.sync()["waiting_or_conflicting"], 0)
        event = self.event("saved")
        file = self.remote / "event-saved.json"
        file.unlink()
        media = b"synthetic recording"
        blob = hashlib.sha256(media).hexdigest() + ".m4a"
        event["attachments"] = [blob]
        data = r.encode(event)

        def b64(raw):
            return base64.b64encode(raw).decode()

        def ssl(*args, data=None):
            return subprocess.check_output(["/usr/bin/openssl", *args], input=data)

        key = str(self.base / "temporary")
        ssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key)
        pub = ssl("pkey", "-in", key, "-pubout", "-outform", "DER")
        ident = hashlib.sha256(pub).hexdigest()
        body = r.encode(dict(slot, events=[b64(data)], author=event["author"],
                             attachments={blob: b64(media)}))
        packet = dict(slot, key=b64(pub), body=b64(body),
                      signature=b64(ssl("dgst", "-sha256", "-sign", key, data=body)))
        for changed in (dict(packet, slot="other"), dict(packet, body=b64(body + b" ")),
                        dict(packet, key=b64(b"wrong")), dict(packet, signature="!")):
            (self.remote / name).write_text(json.dumps(changed))
            self.assertEqual(self.sync()["waiting_or_conflicting"], 1)
            self.assertFalse(file.exists())
        invalid = b64(r.encode(dict(event,id="obsolete",revision=100)))
        mixed = r.encode(dict(slot,events=[invalid,b64(data)],author=event["author"],
                              attachments={blob:b64(media)}))
        signed = dict(packet,body=b64(mixed),
                      signature=b64(ssl("dgst","-sha256","-sign",key,data=mixed)))
        (self.remote / name).write_text(json.dumps(signed))
        for _ in range(2):
            self.assertEqual(self.sync(),dict(verified=1,waiting_or_conflicting=0,invalid_signed_events=1))
            self.assertTrue((self.remote/"receipt-saved.json").is_file())
            self.assertFalse((self.remote/"receipt-obsolete.json").exists())
        (self.remote / name).write_text(json.dumps(packet))
        for _ in range(2):
            self.assertEqual(self.sync(), {"verified": 1, "waiting_or_conflicting": 0})
        self.assertEqual(file.read_bytes(), data)
        self.assertEqual((self.inbox / "example" / blob).read_bytes(), media)
        proof = r.read(self.inbox / "Signed" / ident / "saved.json")
        self.assertEqual(proof["sha256"], hashlib.sha256(data).hexdigest())
        self.assertEqual(proof["slot"], slot["slot"])
        self.assertFalse((self.remote / "Signed").exists())
        self.assertEqual(bridge.provision(self.inbox, self.remote, "example", "tablet"), name)
        self.assertEqual(r.read(self.remote / name), packet)
        with self.assertRaises(ValueError):
            bridge.provision(self.inbox, self.remote, "example", "../other")

    def test_resume_verified_stage_and_receipted_parent(self):
        self.remote.mkdir()
        leftover = self.remote/".stage-abcdefgh"
        leftover.write_bytes((self.local/"production.json").read_bytes())
        self.sync(send=True)
        self.event("parent")
        self.sync()
        (self.remote/"event-parent.json").unlink()
        self.event("child", parent="parent",action="reply")
        self.assertEqual(self.sync()["waiting_or_conflicting"],0)
        self.assertTrue((self.remote/"receipt-child.json").is_file())

    def test_offline_two_devices_and_reply(self):
        (self.local / "private.txt").write_text("not shared")
        self.sync(send=True)
        self.assertFalse((self.remote / "private.txt").exists())
        self.event("phone")
        self.event("tablet")
        self.assertFalse(list(self.remote.glob("receipt-*")))
        for _ in range(2):
            self.assertEqual(self.sync(), {"verified": 2, "waiting_or_conflicting": 0})
        self.assertEqual(len(list((self.inbox / "example").glob("event-*"))), 2)
        for ident in ("phone", "tablet"):
            self.assertEqual(
                r.read(self.remote / f"receipt-{ident}.json")["sha256"],
                r.digest(self.remote / f"event-{ident}.json"),
            )
        reply = r.reply(self.local, "phone", "words-2", "reply", "Checking", "operator")
        self.sync()
        self.assertFalse((self.remote / f"event-{reply}.json").exists())
        self.sync(reply=reply)
        self.assertTrue((self.remote / f"receipt-{reply}.json").exists())

    def test_interrupted_upload_and_out_of_order_return(self):
        with (
            patch.object(bridge, "shared_write", side_effect=OSError("unavailable")),
            self.assertRaises(OSError),
        ):
            self.sync(send=True)
        self.assertFalse((self.remote / "production.json").exists())
        self.sync(send=True)
        payload = b"synthetic attachment"
        name = hashlib.sha256(payload).hexdigest() + ".png"
        self.event("child", parent="parent")
        self.event("ok")
        self.event("parent", attachments=[name])
        self.assertEqual(self.sync(), {"verified": 1, "waiting_or_conflicting": 2})
        self.assertFalse((self.remote / "receipt-parent.json").exists())
        (self.remote / name).write_bytes(b"truncated")
        self.assertEqual(self.sync()["waiting_or_conflicting"], 2)
        (self.remote / name).write_bytes(payload)
        self.assertEqual(self.sync()["verified"], 3)
        self.assertEqual((self.inbox / "example" / name).read_bytes(), payload)

    def test_offline_note_does_not_poison_other_returns_across_retirement(self):
        self.sync(send=True)
        spec = self.base / "example.json"
        data = r.read(spec)
        data["items"] = [row for row in data["items"] if row["id"] != "shape"]
        data["retiredItemsV1"] = ["shape"]
        r.put(spec, r.encode(data), replace=True)
        r.publish(self.local, spec)
        self.event("old", item="shape", revision=1)
        self.event("good")
        self.assertEqual(self.sync(), {"verified":1, "waiting_or_conflicting":1})
        self.assertFalse((self.local/"event-old.json").exists())
        self.assertTrue((self.remote/"receipt-good.json").is_file())
        # Simulate a prior importer interrupted after admitting an old event.
        r.put(self.local/"event-old.json",self.remote/"event-old.json")
        self.event("second")
        self.assertEqual(self.sync(), {"verified":2, "waiting_or_conflicting":1})
        self.assertTrue((self.local/"event-old.json").is_file())
        self.assertFalse((self.local/"receipt-old.json").exists())
        self.assertTrue((self.remote/"receipt-second.json").is_file())

    def test_withdrawal_survives_rebuild_and_rejects_live_references(self):
        doc = dict(r.load(self.local),work=[],withdrawnMediaV1=["shape"])
        row = next(i for i in doc["items"] if i["id"]=="shape")
        blob = row["media"][0]["file"]
        self.assertNotIn(blob,bridge.publication_media(self.local,doc))
        other = next(i for i in doc["items"] if i["id"]=="colors")
        other["refs"] = ["shape"]
        with self.assertRaisesRegex(ValueError,"Referenced media"):
            r.validate(doc)

    def test_explicit_removal_keeps_survivors_and_never_reuses_the_id(self):
        self.sync(send=True)
        spec = self.base / "example.json"
        data = r.read(spec)
        data["items"] = [row for row in data["items"] if row["id"] != "shape"]
        data["retiredItemsV1"] = ["shape"]
        r.put(spec, r.encode(data), replace=True)
        prior = r.load(self.remote)
        current = r.publish(self.local, spec)
        self.sync(send=True)
        self.assertEqual(current, r.load(self.remote))
        self.assertEqual(current["items"], [row for row in prior["items"] if row["id"] != "shape"])
        self.assertEqual(r.publish(self.local, spec), current)
        with self.assertRaises(ValueError):
            bridge.compatible(current, prior)
        with self.assertRaises(ValueError):
            r.validate(dict(prior, retiredItemsV1=["shape"]))

    def test_no_revision_upload_until_selected_and_no_rollback(self):
        self.sync(send=True)
        current = r.load(self.local)
        new = dict(current["items"][0], id="words-3", revision=3)
        current["items"].append(new)
        r.put(self.local / "production.json", r.encode(current), replace=True)
        self.sync()
        self.assertNotIn(new, r.load(self.remote)["items"])
        self.sync(send=True)
        self.assertEqual(r.load(self.remote), current)
        current["items"].pop()
        r.put(self.local / "production.json", r.encode(current), replace=True)
        with self.assertRaisesRegex(ValueError, "history"):
            self.sync(send=True)
        self.assertIn(new, r.load(self.remote)["items"])

    def test_conflicts_cannot_replace_received_feedback(self):
        self.sync(send=True)
        self.event("one")
        self.sync()
        original = r.digest(self.local / "event-one.json")
        (self.remote / "event-one.json").unlink()
        self.event("one", text="Changed")
        self.event("two", library="wrong")
        self.event("three", revision=98)
        self.event("four")
        self.assertEqual(self.sync(), {"verified": 1, "waiting_or_conflicting": 3})
        self.assertEqual(r.digest(self.local / "event-one.json"), original)
        self.assertFalse((self.remote / "receipt-three.json").exists())

    def test_malformed_feedback_does_not_block_another_device(self):
        self.sync(send=True)
        self.event("invalid", attachments={})
        self.event("wrong-type", revision=2.0)
        self.event("valid")
        self.assertEqual(self.sync(), {"verified": 1, "waiting_or_conflicting": 2})
        self.assertEqual(
            [p.name for p in self.local.glob("event-*")], ["event-valid.json"]
        )
        self.assertFalse((self.remote / "receipt-invalid.json").exists())

    def test_user_agent_cannot_publish_new_work(self):
        self.sync(send=True)
        job = plistlib.loads(bridge.agent(self.local, self.remote, self.inbox))
        self.assertEqual(
            job["ProgramArguments"][-4:],
            ["receive", str(self.local), str(self.remote), str(self.inbox)],
        )
        self.assertNotIn("publish", job["ProgramArguments"])
        self.assertTrue(job["RunAtLoad"])
        self.assertGreaterEqual(job["StartInterval"], 60)

    def test_wrong_folder_links_and_provider_loss(self):
        with self.assertRaises(ValueError):
            bridge.run(self.local, self.local / "nested", self.inbox, send=True)
        self.remote.mkdir()
        (self.remote / "unrelated").write_text("private")
        with self.assertRaises(ValueError):
            self.sync(send=True)
        (self.remote / "unrelated").unlink()
        self.sync(send=True)
        (self.remote / "event-link.json").symlink_to(self.local / "production.json")
        self.assertEqual(self.sync()["waiting_or_conflicting"], 1)
        self.remote.rename(self.base / "disconnected")
        with self.assertRaises(ValueError):
            self.sync()
        self.assertFalse(self.remote.exists())
