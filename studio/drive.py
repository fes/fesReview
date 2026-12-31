"""Optional Drive transport. One owner, private folder, no link-sharing changes."""

import argparse
import os
from pathlib import Path
import re
import tempfile
import time

import review as r

SCOPE = "https://www.googleapis.com/auth/drive.file"
FOLDER = "application/vnd.google-apps.folder"
ACCESS = "id,name,mimeType,parents,trashed,ownedByMe,owners(permissionId),shared"


class DestinationError(ValueError):
    """Safe to display. Do not include remote metadata or account identifiers."""


def account(service):
    user = service.about().get(fields="user(permissionId)").execute().get("user", {})
    owner = user.get("permissionId")
    if not r.code(owner):
        raise DestinationError("Cannot verify the signed-in Drive account.")
    return owner


def private_object(info, owner):
    if not (
        info.get("ownedByMe") is True
        and info.get("shared") is False
        and info.get("trashed") is False
        and info.get("owners") == [{"permissionId": owner}]
    ):
        raise DestinationError("Check private ownership and sharing of the folder and files.")


def verify_destination(service, folder, owner):
    if not r.code(folder) or account(service) != owner:
        raise DestinationError("Check the original folder and sign in with its owner account.")
    info = service.files().get(fileId=folder, fields=ACCESS).execute()
    if info.get("id") != folder or info.get("mimeType") != FOLDER:
        raise DestinationError("Cannot verify the original exchange folder.")
    private_object(info, owner)


def bind(service, link, doc, check=False):
    if link.exists() or link.is_symlink():
        binding = r.read(link)
        r.need(isinstance(binding, dict) and binding.get("library") == doc["id"],
               "Wrong production binding")
        # Older private bindings named just the folder and library. Only the
        # verified owner of that same folder can upgrade them.
        owner = binding["owner"] if "owner" in binding else account(service)
        verify_destination(service, binding.get("folder"), owner)
        if "owner" not in binding:
            binding["owner"] = owner
            if not check:
                r.put(link, r.encode(binding), replace=True)
        return binding
    if check:
        raise DestinationError("No binding yet. Start a normal sync to create a private folder.")
    owner = account(service)
    folder = service.files().create(
        body=dict(name=doc["title"], mimeType=FOLDER),
        ignoreDefaultVisibility=True,
        fields="id",
    ).execute()["id"]
    r.need(r.code(folder), "Invalid folder")
    binding = dict(library=doc["id"], folder=folder, owner=owner)
    # Keep the folder ID even if verification is interrupted. Resume in place.
    r.put(link, r.encode(binding))
    verify_destination(service, folder, owner)
    return binding


def connect(client, home):
    from google.auth.transport.requests import Request
    from google.oauth2.credentials import Credentials
    from google_auth_oauthlib.flow import InstalledAppFlow
    from googleapiclient.discovery import build

    home.mkdir(mode=0o700, parents=True, exist_ok=True)
    auth = home / "authorization.json"
    if auth.exists():
        r.need(
            not auth.is_symlink() and auth.stat().st_mode & 0o077 == 0,
            "Require private authorization file",
        )
        credentials = Credentials.from_authorized_user_file(str(auth), [SCOPE])
        if credentials.expired:
            credentials.refresh(Request())
    else:
        flow = InstalledAppFlow.from_client_secrets_file(
            str(client), [SCOPE], autogenerate_code_verifier=True
        )
        credentials = flow.run_local_server(
            host="127.0.0.1", port=0, authorization_prompt_message=None
        )
    r.put(auth, credentials.to_json().encode(), replace=True)
    return build("drive", "v3", credentials=credentials, cache_discovery=False)


class Drive:
    def __init__(self, service, binding):
        self.service, self.api = service, service.files()
        self.folder, self.owner = binding["folder"], binding["owner"]
        verify_destination(service, self.folder, self.owner)
        self.files = {}
        token = None
        while True:
            page = self.api.list(
                q=f"'{self.folder}' in parents and trashed = false",
                pageToken=token,
                pageSize=1000,
                fields=f"nextPageToken,files({ACCESS},size,sha256Checksum)",
            ).execute()
            for f in page.get("files", []):
                name = f["name"]
                if (
                    name == "production.json"
                    or re.fullmatch(r.BLOB, name)
                    or re.fullmatch(r"(event|receipt)-" + r.CODE + r"\.json", name)
                ):
                    private_object(f, self.owner)
                    r.need(
                        name not in self.files,
                        "Duplicate Drive filenames. Resolve manually.",
                    )
                    self.files[name] = f
            token = page.get("nextPageToken")
            if not token:
                break

    def download(self, root, name):
        from googleapiclient.http import MediaIoBaseDownload

        f = self.files[name]
        target = root / name
        expected = f["sha256Checksum"]
        if target.exists():
            r.need(r.digest(target) == expected, "Changed remote event")
            return
        limit = 16_000_000 if name.endswith(".json") else 2_000_000_000
        r.need(int(f["size"]) <= limit, "Attachment exceeds transfer limit")
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            file = Path(tmp) / "part"
            with file.open("wb") as out:
                task = MediaIoBaseDownload(
                    out, self.api.get_media(fileId=f["id"]), chunksize=4 * 1024 * 1024
                )
                done = False
                while not done:
                    _, done = task.next_chunk(num_retries=3)
                    r.need(out.tell() <= limit, "Oversized transfer")
            r.need(r.digest(file) == expected, "Incomplete Drive download")
            r.put(target, file)

    def send(self, path):
        name, digest = path.name, r.digest(path)
        old = self.files.get(name)
        if old and old["sha256Checksum"] == digest:
            return
        r.need(not old or name == "production.json", "Conflicting Drive object")
        verify_destination(self.service, self.folder, self.owner)
        if old:
            meta = self.api.get(fileId=old["id"], fields=ACCESS+",sha256Checksum")
            headers = {}
            meta.add_response_callback(lambda response: headers.update(response))
            current = meta.execute()
            private_object(current, self.owner)
            if (current.get("id") != old["id"] or current.get("name") != name
                    or current.get("parents") != [self.folder]):
                raise DestinationError("The exchange index moved or changed. Check the original folder.")
            r.need(current.get("sha256Checksum") == old["sha256Checksum"] and headers.get("etag"),
                   "The Drive index changed or lacks a version. Reconcile before publishing.")
        from googleapiclient.http import MediaFileUpload

        params = dict(
            media_body=MediaFileUpload(
                str(path), chunksize=4 * 1024 * 1024, resumable=not old
            ),
            fields="id,name,size,sha256Checksum",
        )
        if old:
            job = self.api.update(fileId=old["id"], **params)
            job.headers["If-Match"] = headers["etag"]
            response = job.execute()
        else:
            job = self.api.create(
                body={"name": name, "parents": [self.folder]}, ignoreDefaultVisibility=True, **params
            )
            response = None
            while response is None:
                _, response = job.next_chunk(num_retries=3)
        r.need(response.get("sha256Checksum") == digest, "Unverified Drive upload")
        self.files[name] = response


def cycle(remote, root, inbox):
    # Validate each transfer before immutable admission. Reuse folder
    # transport's subject, attachment and out-of-order dependency checks.
    import folder_sync
    doc, snapshot = folder_sync.index(root)
    items = folder_sync.publication_media(root, doc)
    excluded = r.withdrawal_history(root, doc, items)
    failed = set()
    with tempfile.TemporaryDirectory(dir=root.parent) as scratch:
        staged = Path(scratch).resolve()
        if "production.json" in remote.files:
            remote.download(staged, "production.json")
            folder_sync.compatible(r.load(staged), doc)
        r.put(staged/"production.json",snapshot,replace=True)
        for name in list(remote.files):
            if not re.fullmatch(r"event-"+r.CODE+r"\.json", name):
                continue
            try:
                remote.download(staged,name)
                event = r.read(staged/name)
                r.event_check(event,doc)
                r.need(not excluded.intersection(event["attachments"]), "Withdrawn attachment")
                for attachment in event["attachments"]:
                    r.need(re.fullmatch(r.BLOB,attachment) and attachment in remote.files,
                           "Incomplete remote feedback")
                    remote.download(staged,attachment)
            except DestinationError:
                raise
            except (ValueError,KeyError,TypeError,AttributeError,RecursionError):
                failed.add(name)
                (staged/name).unlink(missing_ok=True)
        report = folder_sync.returns(root.resolve(),staged,inbox.resolve())
        count = report["verified"]
        waiting = report["waiting_or_conflicting"]
        for name in sorted(items):
            r.need(r.digest(root / name) == Path(name).stem, "Source changed")
            remote.send(root / name)
        r.need(folder_sync.index(root)[1] == snapshot, "Catalog changed. Retry with the new snapshot.")
        remote.send(staged / "production.json")

    # Do not re-export a withdrawn object under a note, or an orphaned
    # reply whose predecessor was withheld. Keep the local originals.
    pending = {path.name: r.read(path) for path in root.glob("event-*.json")}
    sent = set()
    while pending:
        ready = [name for name,event in pending.items() if not event.get("parent") or event["parent"] in sent]
        if not ready:
            break
        for name in ready:
            event = pending.pop(name)
            if (name in failed or event["item"] in doc.get("retiredItemsV1", [])
                    or excluded.intersection(event["attachments"])):
                continue
            receipt = root / ("receipt-" + event["id"] + ".json")
            r.need(r.read(receipt) == dict(event=event["id"], sha256=r.digest(root/name)),
                   "Changed feedback after validation")
            for attachment in event["attachments"]:
                remote.send(root / attachment)
            remote.send(root / name)
            remote.send(receipt)
            sent.add(event["id"])
    # An incomplete dependency is distinct from a rejected transfer.
    # Keep both visible without failing an otherwise successful peer cycle.
    status = inbox/"drive-status.json"
    update = r.encode(dict(verified=count,rejected=sorted(failed),waiting_or_conflicting=waiting))
    r.need(not status.is_symlink(),"Linked status")
    if not status.is_file() or status.stat().st_size != len(update) or status.read_bytes() != update:
        r.put(status,update,replace=True)
        if waiting or failed:
            print("Drive feedback pending",waiting,"rejected",len(failed),flush=True)
    return count


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    for name in ("root", "inbox", "client", "state"):
        parser.add_argument(name, type=r.private)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--watch", action="store_true", help="Check and sync every 45 seconds")
    modes.add_argument("--check", action="store_true", help="Verify an existing exchange without transferring data")
    args = parser.parse_args()
    r.need(
        all(
            args.root != p and args.root not in p.parents
            for p in [args.inbox, args.client, args.state]
        ),
        "Keep credentials and inbox outside the exchange",
    )
    doc = r.load(args.root)
    service = connect(args.client, args.state)
    try:
        binding = bind(service, args.state / "binding.json", doc, args.check)
    except DestinationError as exc:
        raise SystemExit(str(exc)) from None
    except Exception:
        raise SystemExit("Cannot verify the binding. Check the account, library and original folder.") from None
    while True:
        try:
            remote = Drive(service, binding)
            if args.check:
                print("Verified the account and private exchange. No transfers made.")
                return
            print(
                cycle(remote, args.root, args.inbox),
                "events verified",
                flush=True,
            )
        except DestinationError as exc:
            raise SystemExit(str(exc)) from None
        except Exception as exc:
            print("Drive sync incomplete.", type(exc).__name__, flush=True)
            if not args.watch:
                raise SystemExit(1) from None
        if not args.watch:
            break
        time.sleep(45)


if __name__ == "__main__":
    main()
