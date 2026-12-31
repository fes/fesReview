"""A damaged catalog asset must never suppress unrelated current work."""
import tempfile
import unittest
from pathlib import Path

import folder_sync as bridge
import review as r
from test_review import fixture


class TransientMedia(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        fixture(root)
        self.local, self.shared, self.inbox = root/"Exchange", root/"Shared", root/"Inbox"
        self.doc = r.load(self.local)
        self.items = {i["id"]:i for i in self.doc["items"]}
        self.name = self.items["colors"]["media"][0]["file"]
        self.path = self.local/self.name
        self.raw = self.path.read_bytes()

    def publish(self):
        r.put(self.local/"production.json", r.encode(self.doc), replace=True)
        bridge.run(self.local, self.shared, self.inbox, send=True)

    def test_withhold_repair_and_represent(self):
        self.doc["work"] = [dict(item="colors", state="action", label="Review")]
        self.publish()
        (self.shared/self.name).unlink()
        self.path.unlink()
        self.doc["work"][0].update(state="waiting", label="Restoring")
        self.doc["work"].append(dict(item="words-2", state="action", label="Read"))
        self.publish()
        self.assertEqual(r.load(self.shared), self.doc)
        self.assertFalse((self.shared/self.name).exists())
        self.assertIn(self.name, bridge.publication_media(self.local, self.doc))
        self.path.write_bytes(b"broken")
        self.publish()
        self.assertFalse((self.shared/self.name).exists())
        self.doc["work"][0].update(state="action")
        self.path.write_bytes(self.raw)
        self.publish()
        self.assertEqual((self.shared/self.name).read_bytes(), self.raw)
        self.assertEqual(r.load(self.shared), self.doc)

    def test_no_bypass_on_shared_asset_or_unmanaged_exchange(self):
        self.path.unlink()
        self.doc.pop("work", None)
        with self.assertRaises(ValueError):
            self.publish()
        self.doc["work"] = [dict(item="colors", state="waiting", label="Restoring"),
                            dict(item="place", state="action", label="Review")]
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse((self.shared/"production.json").exists())

    def test_links_and_conflicts_still_fail(self):
        self.doc["work"] = [dict(item="colors", state="waiting", label="Restoring")]
        self.path.unlink()
        self.path.symlink_to(self.local/"missing")
        with self.assertRaises(ValueError):
            self.publish()
        self.path.unlink()
        self.path.write_bytes(self.raw)
        (self.shared/self.name).write_bytes(b"different")
        with self.assertRaises(ValueError):
            self.publish()
