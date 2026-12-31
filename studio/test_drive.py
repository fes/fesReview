from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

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
    def test_offline_withdrawal_then_retirement_protects_shared_attachments(self):
        for private in (True, False):
            with self.subTest(private=private), tempfile.TemporaryDirectory() as tmp:
                folder = Path(tmp).resolve()
                doc = fixture(folder)
                root, spec = folder/"Exchange", folder/"example.json"
                name = next(i for i in doc["items"] if i["id"]=="shape")["media"][0]["file"]
                doc["work"] = []
                if private:
                    r.put(root/".withdrawn-media.json",r.encode(dict(library=doc["id"],items={"shape": name})))
                else:
                    doc["withdrawnMediaV1"] = ["shape"]
                r.put(root/"production.json",r.encode(doc),replace=True)
                raw = r.read(spec)
                raw.update(work=[],retiredItemsV1=["shape"])
                raw["items"] = [i for i in raw["items"] if i["id"] != "shape"]
                r.put(spec,r.encode(raw),replace=True)
                r.publish(root,spec)
                event = dict(version=1,id="image",library="example",author="mobile",item="words-1",
                             revision=1,action="note",text="Note",created=1,anchor={},attachments=[name])
                r.put(root/"event-image.json",r.encode(event))
                (root/name).unlink()
                r.put(root/"event-response.json",r.encode(dict(event,id="response",parent="image",attachments=[])))
                remote = Remote(folder/"remote")
                drive.cycle(remote,root,folder/"inbox")
                self.assertIn("production.json", remote.files)
                self.assertTrue({name,"event-image.json","event-response.json"}.isdisjoint(remote.files))
                # A stale remote attachment must never be fetched, even to temporary staging.
                remote.send(root/"event-image.json")
                remote.files[name] = {}
                with patch.object(remote,"download",wraps=remote.download) as fetch:
                    drive.cycle(remote,root,folder/"inbox")
                    self.assertNotIn(name, [call.args[1] for call in fetch.call_args_list])

    def test_rebuild_withholds_retired_thread_and_withdrawn_attachment(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            fixture(folder)
            root = folder/"Exchange"
            doc = r.load(root)
            doc.update(retiredItemsV1=["obsolete"],withdrawnMediaV1=["shape"],work=[])
            name = next(i for i in doc["items"] if i["id"]=="shape")["media"][0]["file"]
            r.put(root/"production.json",r.encode(doc),replace=True)
            remote = Remote(folder/"remote")
            base = dict(library="example",author="mobile",version=1,item="words-1",
                        revision=1,action="note",text="Note",created=1,attachments=[],anchor={})
            for eid, extra in [("parent",dict(item="obsolete")), ("reply",dict(parent="parent")),
                               ("image",dict(attachments=[name])), ("ok",{})]:
                r.put(root/f"event-{eid}.json",r.encode(dict(base,id=eid,**extra)))
            drive.cycle(remote,root,folder/"inbox")
            self.assertIn("event-ok.json",remote.files)
            hidden = {name,"event-image.json","event-parent.json","event-reply.json"}
            self.assertTrue(hidden.isdisjoint(remote.files))
            doc["items"] = [i for i in doc["items"] if i["id"] != "shape"]
            doc["retiredItemsV1"].append("shape")
            del doc["withdrawnMediaV1"]
            r.put(root/"production.json",r.encode(doc),replace=True)
            restored = Remote(folder/"restored")
            drive.cycle(restored,root,folder/"inbox")
            self.assertIn("event-ok.json",restored.files)
            self.assertTrue(hidden.isdisjoint(restored.files))

    def test_changed_index_before_send_requires_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            fixture(folder)
            root = folder/"Exchange"
            remote = Remote(folder/"remote")
            send = remote.send
            def concurrent(path):
                doc = r.load(root)
                doc["title"] = "Updated"
                r.put(root/"production.json",r.encode(doc),replace=True)
                send(path)
            remote.send = concurrent
            with self.assertRaisesRegex(ValueError,"Catalog changed"):
                drive.cycle(remote,root,folder/"inbox")
            self.assertNotIn("production.json",remote.files)

    def test_stale_snapshot_cannot_replace_retired_index(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            fixture(folder)
            root = folder/"Exchange"
            doc = r.load(root)
            doc["retiredItemsV1"] = ["shape"]
            doc["items"] = [m for m in doc["items"] if m["id"]!="shape"]
            remote = Remote(folder/"remote")
            r.put(remote.folder/"production.json",r.encode(doc))
            remote.files["production.json"] = {}
            with self.assertRaisesRegex(ValueError,"rewritten history"):
                drive.cycle(remote,root,folder/"inbox")
            self.assertEqual(r.load(remote.folder),doc)

    def test_bad_revision_isolated_before_immutable_admission(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            fixture(folder)
            remote = Remote(folder/"remote")
            for uid,revision in (("bad",99),("good",1)):
                name = "event-"+uid+".json"
                event = dict(id=uid,library="example",author="mobile",version=1,item="words-1",
                             revision=revision,action="note",text="Note",created=1,attachments=[],anchor={})
                r.put(remote.folder/name,r.encode(event))
                remote.files[name]={}
            root = folder/"Exchange"
            writes = set()
            for _ in range(2):
                self.assertEqual(drive.cycle(remote,root,folder/"inbox"),1)
                writes.add((folder/"inbox/drive-status.json").stat().st_ino)
                self.assertEqual(r.read(folder/"inbox/drive-status.json")["rejected"],["event-bad.json"])
            self.assertEqual(len(writes),1)
            self.assertIn("receipt-good.json",remote.files)
            self.assertNotIn("receipt-bad.json",remote.files)
            self.assertFalse((root/"event-bad.json").exists())
            del remote.files["event-bad.json"]
            self.assertEqual(drive.cycle(remote, root, folder/"inbox"),1)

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


class DestinationTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.link = Path(tmp.name) / "binding.json"
        self.doc = dict(id="library", title="Trial")
        self.service = Mock()
        self.user = self.service.about().get().execute
        self.user.return_value = {"user": {"permissionId": "owner"}}
        self.api = self.service.files()
        self.info = dict(id="folder", mimeType=drive.FOLDER, shared=False,
                         ownedByMe=True, trashed=False, owners=[{"permissionId": "owner"}])
        self.index = dict(self.info, id="index", name="production.json", parents=["folder"],
                          mimeType="application/json", sha256Checksum="old")
        self.api.get.return_value.execute.side_effect = [self.info] * 10
        self.api.create.return_value.execute.return_value = {"id": "folder"}
        self.api.list.return_value.execute.return_value = {"files": []}
        self.binding = dict(library="library", folder="folder", owner="owner")

    def test_new_binding_pins_account_and_recovers_after_interruption(self):
        self.api.get.return_value.execute.side_effect = [ConnectionError, self.info]
        with self.assertRaises(ConnectionError):
            drive.bind(self.service, self.link, self.doc)
        self.assertEqual(r.read(self.link), self.binding)
        self.assertEqual(drive.bind(self.service, self.link, self.doc), self.binding)
        self.api.create.assert_called_once()
        self.assertTrue(self.api.create.call_args.kwargs["ignoreDefaultVisibility"])

    def test_private_legacy_binding_is_preserved_until_verified(self):
        legacy = dict(library="library", folder="folder")
        r.put(self.link, r.encode(legacy))
        self.api.get.return_value.execute.side_effect = [dict(self.info, shared=True), self.info, self.info]
        with self.assertRaises(drive.DestinationError):
            drive.bind(self.service, self.link, self.doc)
        self.assertEqual(r.read(self.link), legacy)
        self.assertEqual(drive.bind(self.service, self.link, self.doc, check=True), self.binding)
        self.assertEqual(r.read(self.link), legacy)
        self.assertEqual(drive.bind(self.service, self.link, self.doc), self.binding)
        self.assertEqual(r.read(self.link), self.binding)
        self.api.create.assert_not_called()

    def test_invalid_account_or_destination_prevents_transfers(self):
        with self.assertRaises(drive.DestinationError):
            drive.bind(self.service, self.link, self.doc, check=True)
        self.assertFalse(self.link.exists())
        for field, value in (("shared", True), ("shared", None), ("trashed", True),
                             ("owners", [{"permissionId": "other"}]), ("ownedByMe", False),
                             ("mimeType", "text/plain"), ("id", "other")):
            with self.subTest(field=field):
                self.api.get.return_value.execute.side_effect = [dict(self.info, **{field: value})]
                with self.assertRaises(drive.DestinationError):
                    drive.Drive(self.service, self.binding)
        for account in ({}, {"user": {"permissionId": "other"}}):
            self.user.return_value = account
            with self.assertRaises(drive.DestinationError):
                drive.Drive(self.service, self.binding)
        self.api.list.assert_not_called()
        self.api.create.assert_not_called()
        self.api.update.assert_not_called()

    def test_changed_access_between_listing_and_send(self):
        path = self.link.parent / "production.json"
        r.put(path, r.encode(self.doc))
        remote = drive.Drive(self.service, self.binding)
        self.user.return_value = {"user": {"permissionId": "other"}}
        with self.assertRaises(drive.DestinationError):
            remote.send(path)
        self.user.return_value = {"user": {"permissionId": "owner"}}
        self.api.get.return_value.execute.side_effect = [dict(self.info, shared=True)]
        with self.assertRaises(drive.DestinationError):
            remote.send(path)
        self.api.create.assert_not_called()
        self.api.update.assert_not_called()
        self.assertEqual(r.read(path), self.doc)

    def test_shared_or_moved_index_is_never_overwritten(self):
        path = self.link.parent / "production.json"
        r.put(path, r.encode(self.doc))
        self.api.list.return_value.execute.return_value = {"files": [dict(self.index, shared=True)]}
        with self.assertRaises(drive.DestinationError):
            drive.Drive(self.service, self.binding)
        self.api.list.return_value.execute.return_value = {"files": [self.index]}
        remote = drive.Drive(self.service, self.binding)
        for bad in (dict(self.index, shared=True), dict(self.index, parents=["other"])):
            self.api.get.return_value.execute.side_effect = [self.info, bad]
            with self.assertRaises(drive.DestinationError):
                remote.send(path)
        self.api.update.assert_not_called()
        self.api.create.assert_not_called()

    def test_private_index_update_and_replay(self):
        path = self.link.parent / "production.json"
        r.put(path, r.encode(self.doc))
        self.api.list.return_value.execute.return_value = {"files": [self.index]}
        self.api.get.return_value.execute.side_effect = [self.info, self.info, self.index]
        remote = drive.Drive(self.service, self.binding)
        updated = dict(self.index, sha256Checksum=r.digest(path))
        self.api.get.return_value.add_response_callback.side_effect = lambda callback: callback({"etag":"observed"})
        self.api.update.return_value.headers = {}
        self.api.update.return_value.execute.return_value = updated
        with patch.dict("sys.modules", {"googleapiclient.http": Mock()}):
            remote.send(path)
            remote.send(path)
        self.api.update.assert_called_once()
        self.assertEqual(self.api.update.return_value.headers["If-Match"], "observed")
        self.api.create.assert_not_called()
