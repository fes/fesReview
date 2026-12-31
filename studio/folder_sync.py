"""Bridge one private exchange to a user-selected synchronized directory."""

import argparse
import fcntl
import hashlib
import json
import os
import plistlib
import re
import shutil
import sys
import tempfile
import time
from pathlib import Path

import review as r


def separate(*paths):
    for index, p in enumerate(paths):
        r.need(p.resolve() == p and not p.is_symlink(), "Use direct, unlinked paths")
        r.private(p)
        for other in paths[:index]:
            r.need(
                p != other and p not in other.parents and other not in p.parents,
                "Keep exchange, inbox and shared directory separate",
            )


def shared_write(target, source, *, previous=None, defer_media=False):
    """Cloud providers need same-directory rename instead of hard links."""
    if defer_media:
        r.need(isinstance(source, Path) and source.name == target.name
               and re.fullmatch(r.BLOB, target.name) and not source.is_symlink()
               and not target.is_symlink(), "Check deferred media")
        if not source.exists():
            return
    expected = (
        r.digest(source)
        if isinstance(source, Path)
        else hashlib.sha256(source).hexdigest()
    )
    if re.fullmatch(r.BLOB, target.name):
        if defer_media and expected != target.stem:
            return
        r.need(target.stem == expected, "Media digest changed")
    r.need(not target.is_symlink(), "Linked destination")
    if target.exists() and r.digest(target) == expected:
        return
    # Only the Mac writes the index, release media and verified receipts.
    with tempfile.NamedTemporaryFile(
        dir=target.parent, prefix=".stage-", delete=False
    ) as out:
        tmp = Path(out.name)
        try:
            if isinstance(source, Path):
                with source.open("rb") as stream:
                    shutil.copyfileobj(stream, out)
            else:
                out.write(source)
            out.flush()
            os.fsync(out.fileno())
            r.need(r.digest(tmp) == expected, "Source changed while staging")
            if target.exists():
                r.need(
                    previous and r.digest(target) == previous, "Shared file conflict"
                )
            else:
                r.need(not previous and not target.is_symlink(), "Destination changed")
            tmp.replace(target)
        finally:
            tmp.unlink(missing_ok=True)


def index(path):
    file = path / "production.json"
    r.need(
        file.is_file() and not file.is_symlink() and file.stat().st_size <= 16_000_000,
        "Missing, linked or oversized index",
    )
    raw = file.read_bytes()
    doc = json.loads(raw)
    r.validate(doc)
    return doc, raw


def compatible(older, newer):
    retired = set(newer.get("retiredItemsV1", []))
    surviving = [item for item in older["items"] if item["id"] not in retired]
    removed = {(item["subject"], item["revision"]) for item in older["items"] if item["id"] in retired}
    r.need(
        older["id"] == newer["id"] and set(older.get("retiredItemsV1", [])) <= retired
        and set(older.get("withdrawnMediaV1", [])) <= retired | set(newer.get("withdrawnMediaV1", []))
        and not any((row["subject"], row["revision"]) in removed for row in newer["items"])
        and surviving == newer["items"][: len(surviving)],
        "Different library or rewritten history",
    )


def publication_media(root, doc):
    """Keep the append-only index while honoring explicit local withdrawals."""
    removed = set(doc.get("withdrawnMediaV1", []))
    files = {m["file"] for row in doc["items"] if row["id"] not in removed for m in row["media"]}
    hidden = {m["file"] for row in doc["items"] if row["id"] in removed for m in row["media"]}
    r.need(files.isdisjoint(hidden), "Withdrawal conflicts with another edition or assignment")
    marker = root / ".withdrawn-media.json"
    if not marker.exists() and not marker.is_symlink():
        return files
    record = r.read(marker)
    r.need(isinstance(record, dict) and record.get("library") == doc["id"]
           and isinstance(record.get("items"), dict) and isinstance(doc.get("work"), list),
           "Check media withdrawal scope")
    active = {work["item"] for work in doc["work"]}
    for uid, name in record["items"].items():
        owners = [row["id"] for row in doc["items"]
                  if any(m["file"] == name for m in row["media"])]
        if not owners and uid in doc.get("retiredItemsV1", []):
            continue
        r.need(owners == [uid] and uid not in active
               and not any(uid in row.get("refs", []) for row in doc["items"]),
               "Withdrawal conflicts with another edition or assignment")
        files.discard(name)
    return files


def deferred_media(doc):
    """Only explicitly staged work can defer unneeded catalog copies."""
    if "work" not in doc:
        return set()
    required = {w["item"] for w in doc["work"] if w["state"] == "action"}
    required.update(t["preview"] for t in doc.get("productionWork", {}).values()
                    if "preview" in t and "boardReview" not in t)
    for review in doc.get("artworkReviews", {}).values():
        for row in review["rows"]:
            if "choice" not in row:
                required.add(row["gallery"])
                required.update(v["gallery"] for v in row.get("previous", []))
    all_names, needed = set(), set()
    for row in doc["items"]:
        names = {m["file"] for m in row["media"]}
        all_names.update(names)
        if row["id"] in required:
            needed.update(names)
    return all_names - needed


def publish(root, shared):
    """Explicit operator step. Never publish local events, notes, secrets or loose files."""
    separate(root, shared)
    doc, raw = index(root)
    previous = None
    files = publication_media(root, doc)
    if shared.exists():
        if (shared / "production.json").exists():
            prior, old = index(shared)
            compatible(prior, doc)
            previous = hashlib.sha256(old).hexdigest()
        else:
            # A failed first transfer can be resumed before the index becomes visible.
            r.need(
                all(p.name in files or p.name == ".DS_Store" or
                    (re.fullmatch(r"[.]stage-[a-z0-9_]{8}", p.name) and not p.is_symlink()
                     and p.is_file() and r.digest(p) in
                     ({Path(name).stem for name in files} | {hashlib.sha256(raw).hexdigest()}))
                    for p in shared.iterdir()),
                "Use a fresh review folder",
            )
    else:
        r.need(shared.parent.is_dir(), "Connect the provider before publishing")
        shared.mkdir(mode=0o700)
    deferred = deferred_media(doc)
    for name in sorted(files):
        # A temporary gap never enters the permanent withdrawal ledger.
        shared_write(shared / name, root / name, defer_media=name in deferred)
    shared_write(shared / "production.json", raw, previous=previous)
    return len(doc["items"])


def provision(inbox, shared, library, name):
    """One writable Files document per device, never the catalog."""
    import uuid

    separate(inbox, shared)
    r.need(r.code(library) and re.fullmatch(r"[A-Za-z0-9_-]{1,48}", name), "Bad slot")
    r.need(index(shared)[0]["id"] == library, "Wrong library")
    config = inbox / "auto-send.json"
    slots = r.read(config) if config.exists() else {}
    file = name + "-feedback.json"
    if file not in slots:
        r.need(not (shared / file).exists(), "Existing return document")
        slots[file] = dict(format="feedback-v1", library=library, slot=str(uuid.uuid4()))
        r.put(config, r.encode(slots), replace=True)
    r.need(slots[file]["library"] == library, "Wrong slot")
    if not (shared / file).exists():
        shared_write(shared / file, r.encode(slots[file]))
    return file


def signed_payload(envelope):
    """Verify the exact bytes using the system OpenSSL P-256 verifier."""
    import base64
    import subprocess

    key = base64.b64decode(envelope["key"], validate=True)
    body = base64.b64decode(envelope["body"], validate=True)
    sig = base64.b64decode(envelope["signature"], validate=True)
    prefix = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d03010703420004")
    r.need(len(key) == 91 and key.startswith(prefix) and 8 <= len(sig) <= 72, "Bad key")
    with tempfile.TemporaryDirectory() as tmp:
        pub, proof = Path(tmp) / "public", Path(tmp) / "signature"
        pub.write_bytes(b"-----BEGIN PUBLIC KEY-----\n" + base64.encodebytes(key)
                        + b"-----END PUBLIC KEY-----\n")
        proof.write_bytes(sig)
        result = subprocess.run(
            ["/usr/bin/openssl", "dgst", "-sha256", "-verify", str(pub),
             "-signature", str(proof)],
            input=body, capture_output=True, timeout=10,
        )
        r.need(result.returncode == 0, "Invalid device signature")
    return hashlib.sha256(key).hexdigest(), json.loads(body)


def import_auto(shared, inbox, doc, *, invalid=None):
    """Only process explicitly provisioned documents. Preserve exact event bytes."""
    import base64
    import subprocess

    config = inbox / "auto-send.json"
    if not config.exists():
        return []
    failed = []
    for name, slot in r.read(config).items():
        try:
            r.need(re.fullmatch(r"[A-Za-z0-9_-]{1,48}-feedback\.json", name), "Bad filename")
            file = shared / name
            r.need(file.resolve() == file and file.is_file() and
                   file.stat().st_size <= 64000000, "Unavailable feedback")
            raw = file.read_bytes()
            packet = json.loads(raw)
            if packet == slot:
                continue
            r.need(slot["library"] == doc["id"] and slot["format"] == "feedback-v1"
                   and all(packet[k] == v for k, v in slot.items()), "Different slot")
            fingerprint, body = signed_payload(packet)
            r.need(all(body[k] == v for k, v in slot.items()) and r.code(body["author"]),
                   "Different signed slot")
            r.need(isinstance(body["events"], list) and len(body["events"]) <= 512
                   and isinstance(body["attachments"], dict), "Invalid batch")
            staged, rejected = {}, set()
            for encoded in body["events"]:
                try:
                    data = base64.b64decode(encoded, validate=True)
                    r.need(len(data) <= 16000000, "Oversized feedback")
                    event = json.loads(data)
                    # A complete signed event for an obsolete revision can
                    # never grant authority. Keep its error separate from
                    # an unreadable envelope, missing media or ID conflict.
                    try:
                        r.event_check(event, doc)
                        r.encode(event)
                    except (ValueError, KeyError, AttributeError, TypeError, RecursionError):
                        if invalid is None or not isinstance(event,dict):
                            raise
                        invalid.append(name)
                        continue
                    ident = event["id"]
                    if ident in staged:
                        rejected.add(ident)
                    r.need(event["author"] == body["author"] and type(event["revision"]) is int
                           and type(event["version"]) is int and isinstance(event["attachments"],list),
                           "Wrong device or event type")
                    for blob in event["attachments"]:
                        r.need(re.fullmatch(r.BLOB, blob), "Invalid media name")
                        payload = base64.b64decode(body["attachments"][blob], validate=True)
                        r.need(hashlib.sha256(payload).hexdigest() == Path(blob).stem, "Bad attachment")
                        shared_write(shared / blob, payload)
                    staged[ident] = data
                except (ValueError, KeyError, AttributeError, TypeError, RecursionError):
                    if name not in failed:
                        failed.append(name)
            for ident in rejected:
                staged.pop(ident,None)
                if name not in failed:
                    failed.append(name)
            for ident, data in staged.items():
                shared_write(shared / f"event-{ident}.json", data)
                r.put(inbox / "Signed" / fingerprint / (ident + ".json"),
                      r.encode(dict(library=doc["id"], slot=slot["slot"],
                                    sha256=hashlib.sha256(data).hexdigest())))
            r.put(inbox / "Devices" / (fingerprint + ".json"),
                  r.encode(dict(library=doc["id"], file=name, slot=slot["slot"],
                                fingerprint=fingerprint)), replace=True)
        except (ValueError, OSError, KeyError, AttributeError, TypeError, RecursionError,
                subprocess.SubprocessError):
            if name not in failed:
                failed.append(name)
    return failed


def returns(root, shared, inbox):
    """Stage complete remote events by ID, then let the private receiver issue receipts."""
    separate(root, shared, inbox)
    local = r.load(root)
    published, _ = index(shared)
    compatible(published, local)
    excluded = r.withdrawal_history(root, local, publication_media(root, local))
    inbox.mkdir(mode=0o700, parents=True, exist_ok=True)
    library = inbox / local["id"]
    r.need(not library.is_symlink(), "Linked library")
    invalid = []
    blocked = import_auto(shared, inbox, published, invalid=invalid)
    failed_slots = list(blocked)
    pending = {}
    # A reply may outlive its parent's shared copy. Seed only from the
    # already receipted private bytes, never a provider-supplied receipt.
    parents = {}
    subjects = {i["id"]: i["subject"] for i in published["items"]}
    for path in library.glob("event-*.json"):
        event = r.read(path)
        ident = event["id"]
        if (event["item"] in subjects and not excluded.intersection(event.get("attachments", []))
                and r.code(ident) and path.name == f"event-{ident}.json"
                and (root/("receipt-"+ident+".json")).is_file()
                and r.read(root/("receipt-"+ident+".json"))==dict(event=ident,sha256=r.digest(path))):
            parents[ident] = subjects[event["item"]]
    known = {}
    for path in sorted(shared.glob("event-*.json")):
        try:
            r.need(
                re.fullmatch("event-" + r.CODE + r"\.json", path.name), "Bad event name"
            )
            event = r.read(path)
            r.event_check(event, published)
            r.event_check(event, local)
            r.need(
                type(event["version"]) is int
                and type(event["revision"]) is int
                and isinstance(event["attachments"], list),
                "Invalid feedback types",
            )
            r.need(not excluded.intersection(event["attachments"]), "Withdrawn attachment")
            # Reject invalid Unicode and non-finite metadata before committing it
            # to the immutable exchange or rendering the operator's inbox.
            r.encode(event)
            ident = event["id"]
            r.need(path.name == f"event-{ident}.json", "Mismatched feedback ID")
            raw = path.read_bytes()
            r.need(json.loads(raw) == event, "Feedback still transferring")
            dest = root / path.name
            if dest.exists():
                r.need(
                    r.digest(dest) == hashlib.sha256(raw).hexdigest(), "Event conflict"
                )
            for blob in event["attachments"]:
                src = shared / blob
                r.need(
                    src.is_file()
                    and not src.is_symlink()
                    and src.stat().st_size <= 2_000_000_000,
                    "Missing or oversized attachment",
                )
                if not (root / blob).exists():
                    r.put(root / blob, src)
                r.need(
                    r.digest(root / blob) == Path(blob).stem
                    and r.digest(src) == Path(blob).stem,
                    "Incomplete attachment",
                )
            pending[ident] = (event, raw)
        except (ValueError, KeyError, TypeError, OSError, AttributeError, RecursionError):
            blocked.append(path.name)
    # Do not let an out-of-order reply poison the local exchange.
    subjects = {i["id"]: i["subject"] for i in published["items"]}
    while pending:
        ready = [
            i
            for i, (event, _) in pending.items()
            if not event.get("parent") or event["parent"] in known or event["parent"] in parents
        ]
        if not ready:
            blocked.extend(pending)
            break
        for ident in ready:
            event, raw = pending.pop(ident)
            subject = subjects[event["item"]]
            if event.get("parent") and known.get(event["parent"],parents.get(event["parent"])) != subject:
                blocked.append(ident)
                continue
            r.put(root / f"event-{ident}.json", raw)
            known[ident] = subject
    # Never copy arbitrary shared receipts back into local state.
    r.ingest(root, inbox, excluded=excluded)
    for ident in known:
        name = f"receipt-{ident}.json"
        try:
            shared_write(shared / name, root / name)
        except (ValueError, OSError):
            blocked.append(ident)
    report = {"verified": len(known), "waiting_or_conflicting": len(blocked)}
    if invalid:
        report["invalid_signed_events"] = len(invalid)
    if failed_slots:
        report["failed_slots"] = failed_slots
    return report


def send_reply(root, shared, ident):
    """Publish just the operator-selected response to an existing shared thread."""
    r.need(r.code(ident), "Invalid response ID")
    local = r.load(root)
    published, _ = index(shared)
    compatible(published, local)
    name = f"event-{ident}.json"
    event = r.read(root / name)
    row = r.event_check(event, published)
    r.event_check(event, local)
    r.need(
        event["id"] == ident and event.get("parent") and not event["attachments"],
        "Choose a text response with a parent",
    )
    parent = "event-" + event["parent"] + ".json"
    original = r.read(shared / parent)
    r.event_check(original, local)
    r.need(
        original["id"] == event["parent"]
        and r.digest(root / parent) == r.digest(shared / parent)
        and r.event_check(original, published)["subject"] == row["subject"],
        "Wrong shared thread",
    )
    shared_write(shared / name, root / name)


def run(root, shared, inbox, *, send=False, reply=None):
    separate(root, shared, inbox)
    inbox.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock = inbox / ".folder-sync.lock"
    r.need(not lock.is_symlink(), "Linked lock")
    with lock.open("a") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if send:
            publish(root, shared)
        if reply is not None:
            send_reply(root, shared, reply)
        report = returns(root, shared, inbox)
        r.put(
            inbox / "sync-status.json",
            r.encode(dict(**report, checked=time.time())),
            replace=True,
        )
        return report


def agent(root, shared, inbox):
    """Prepare a per-user, receive-only launchd job. Never load or enable it here."""
    separate(root, shared, inbox)
    doc = r.load(root)
    compatible(r.load(shared), doc)
    label = "local.fesreview.receive." + doc["id"]
    # Use a one-shot job. A stopped provider cannot strand the next login in a loop.
    program = [
        sys.executable,
        "-B",
        str(Path(__file__).resolve()),
        "receive",
        str(root),
        str(shared),
        str(inbox),
    ]
    return plistlib.dumps(
        {
            "Label": label,
            "ProgramArguments": program,
            "RunAtLoad": True,
            "StartInterval": 60,
            "ProcessType": "Background",
        }
    )


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "action", choices=("publish", "receive", "reply", "watch", "agent", "provision")
    )
    for name in ("exchange", "shared", "inbox"):
        parser.add_argument(name, type=lambda s: Path(s).expanduser().absolute())
    parser.add_argument("--event", help="One approved text response to send")
    parser.add_argument("--device", help="Dedicated return file label")
    args = parser.parse_args()
    if args.action == "provision":
        if not args.device:
            parser.error("Supply --device")
        separate(args.exchange, args.shared, args.inbox)
        print(provision(args.inbox, args.shared, r.load(args.exchange)["id"], args.device))
        return 0
    if (args.event is not None) != (args.action == "reply"):
        parser.error("Use --event only and always with reply")
    if args.action == "agent":
        sys.stdout.buffer.write(agent(args.exchange, args.shared, args.inbox))
        return 0
    while True:
        try:
            result = run(
                args.exchange,
                args.shared,
                args.inbox,
                send=args.action == "publish",
                reply=args.event,
            )
            print(json.dumps(result), flush=True)
            failed = bool(result["waiting_or_conflicting"])
        except PermissionError:
            print(
                "Access denied. Check folder access in the session running the receiver.",
                file=sys.stderr,
                flush=True,
            )
            failed = True
        except (ValueError, KeyError, TypeError, OSError, AttributeError, RecursionError) as exc:
            print("Folder sync incomplete.", type(exc).__name__, flush=True)
            failed = True
        if args.action != "watch":
            return int(failed)
        time.sleep(45)


if __name__ == "__main__":
    raise SystemExit(main())
