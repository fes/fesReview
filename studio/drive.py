"""Optional Drive transport. One owner, private folder, no link-sharing changes."""

import argparse
import os
from pathlib import Path
import re
import tempfile
import time

import review as r

SCOPE = "https://www.googleapis.com/auth/drive.file"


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
    return build("drive", "v3", credentials=credentials, cache_discovery=False).files()


class Drive:
    def __init__(self, api, folder):
        r.need(r.code(folder), "Invalid folder")
        self.api, self.folder = api, folder
        self.files = {}
        token = None
        while True:
            page = api.list(
                q=f"'{folder}' in parents and trashed = false",
                pageToken=token,
                pageSize=1000,
                fields="nextPageToken,files(id,name,size,sha256Checksum)",
            ).execute()
            for f in page.get("files", []):
                name = f["name"]
                if (
                    name == "production.json"
                    or re.fullmatch(r.BLOB, name)
                    or re.fullmatch(r"(event|receipt)-" + r.CODE + r"\.json", name)
                ):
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
        from googleapiclient.http import MediaFileUpload

        name, digest = path.name, r.digest(path)
        old = self.files.get(name)
        if old and old["sha256Checksum"] == digest:
            return
        r.need(not old or name == "production.json", "Conflicting Drive object")
        params = dict(
            media_body=MediaFileUpload(
                str(path), chunksize=4 * 1024 * 1024, resumable=True
            ),
            fields="id,name,size,sha256Checksum",
        )
        if old:
            job = self.api.update(fileId=old["id"], **params)
        else:
            job = self.api.create(
                body={"name": name, "parents": [self.folder]}, **params
            )
        response = None
        while response is None:
            _, response = job.next_chunk(num_retries=3)
        r.need(response.get("sha256Checksum") == digest, "Unverified Drive upload")
        self.files[name] = response


def cycle(remote, root, inbox):
    doc = r.load(root)
    # A single producer owns the manifest. Pull reviewer feedback only.
    for name in list(remote.files):
        if not name.startswith("event-"):
            continue
        remote.download(root, name)
        e = r.read(root / name)
        r.event_check(e, doc)
        for attachment in e["attachments"]:
            r.need(attachment in remote.files, "Incomplete remote feedback")
            remote.download(root, attachment)
    count = r.ingest(root, inbox)
    items = {m["file"] for row in doc["items"] for m in row["media"]}
    for name in sorted(items):
        r.need(r.digest(root / name) == Path(name).stem, "Source changed")
        remote.send(root / name)
    remote.send(root / "production.json")
    for path in sorted(root.glob("event-*.json")):
        for name in r.read(path)["attachments"]:
            remote.send(root / name)
        remote.send(path)
    for path in sorted(root.glob("receipt-*.json")):
        if re.fullmatch(r"receipt-" + r.CODE + r"\.json", path.name):
            remote.send(path)
    return count


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    for name in ("root", "inbox", "client", "state"):
        parser.add_argument(name, type=r.private)
    parser.add_argument("--watch", action="store_true")
    args = parser.parse_args()
    r.need(
        all(
            args.root != p and args.root not in p.parents
            for p in [args.inbox, args.client, args.state]
        ),
        "Keep credentials and inbox outside the exchange",
    )
    doc = r.load(args.root)
    api = connect(args.client, args.state)
    link = args.state / "binding.json"
    if not link.exists():
        folder = api.create(
            body=dict(name=doc["title"], mimeType="application/vnd.google-apps.folder"),
            fields="id",
        ).execute()["id"]
        r.put(link, r.encode(dict(library=doc["id"], folder=folder)))
    binding = r.read(link)
    r.need(binding["library"] == doc["id"], "Wrong production binding")
    print("The private folder ID is in the local binding file.", flush=True)
    while True:
        try:
            print(
                cycle(Drive(api, binding["folder"]), args.root, args.inbox),
                "events verified",
                flush=True,
            )
        except Exception as exc:
            print("Drive sync incomplete.", type(exc).__name__, flush=True)
            if not args.watch:
                raise SystemExit(1) from None
        if not args.watch:
            break
        time.sleep(45)


if __name__ == "__main__":
    main()
