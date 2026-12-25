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
