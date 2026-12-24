from pathlib import Path
import tempfile
import unittest

import drive
import review as r
from test_review import fixture


class Remote:
    def __init__(self, folder):
        self.folder = folder
        self.files = {}
        self.stop = None

    def download(self, root, name):
        r.put(root / name, self.folder / name)

    def send(self, file):
        if file.name == self.stop:
            raise ConnectionError
        r.put(self.folder / file.name, file, replace=file.name == "production.json")
        self.files[file.name] = {}


class TransportTest(unittest.TestCase):
    def test_interruption_replay_and_receive(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            fixture(folder)
            remote = Remote(folder / "remote")
            root = folder / "Exchange"
            inbox = folder / "inbox"
            remote.stop = "production.json"
            with self.assertRaises(ConnectionError):
                drive.cycle(remote, root, inbox)
            self.assertNotIn("production.json", remote.files)
            remote.stop = None
            drive.cycle(remote, root, inbox)
            e = dict(
                id="a",
                library="example",
                author="mobile",
                version=1,
                item="words-1",
                revision=1,
                action="note",
                text="Review",
                created=1,
                attachments=[],
                anchor={},
            )
            r.put(remote.folder / "event-a.json", r.encode(e))
            remote.files["event-a.json"] = {}
            remote.stop = "receipt-a.json"
            with self.assertRaises(ConnectionError):
                drive.cycle(remote, root, inbox)
            self.assertNotIn("receipt-a.json", remote.files)
            remote.stop = None
            for _ in range(2):
                self.assertEqual(drive.cycle(remote, root, inbox), 1)
            self.assertEqual(
                r.read(remote.folder / "receipt-a.json")["sha256"],
                r.digest(root / "event-a.json"),
            )
            self.assertEqual(len(list(inbox.rglob("event-*"))), 1)
