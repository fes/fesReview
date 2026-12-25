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


def shared_write(target, source, *, previous=None):
    """Cloud providers need same-directory rename instead of hard links."""
    expected = (
        r.digest(source)
        if isinstance(source, Path)
        else hashlib.sha256(source).hexdigest()
    )
    if re.fullmatch(r.BLOB, target.name):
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
    r.need(
        older["id"] == newer["id"]
        and older["items"] == newer["items"][: len(older["items"])],
        "Different library or rewritten history",
    )


def publish(root, shared):
    """Explicit operator step. Never publish local events, notes, secrets or loose files."""
    separate(root, shared)
    doc, raw = index(root)
    previous = None
    files = {m["file"] for row in doc["items"] for m in row["media"]}
    if shared.exists():
        if (shared / "production.json").exists():
            prior, old = index(shared)
            compatible(prior, doc)
            previous = hashlib.sha256(old).hexdigest()
        else:
            # A failed first transfer can be resumed before the index becomes visible.
            r.need(
                all(p.name in files or p.name == ".DS_Store" for p in shared.iterdir()),
                "Use a fresh review folder",
            )
    else:
        r.need(shared.parent.is_dir(), "Connect the provider before publishing")
        shared.mkdir(mode=0o700)
    for name in sorted(files):
        shared_write(shared / name, root / name)
    shared_write(shared / "production.json", raw, previous=previous)
    return len(doc["items"])


def returns(root, shared, inbox):
    """Stage complete remote events by ID, then let the private receiver issue receipts."""
    separate(root, shared, inbox)
    local = r.load(root)
    published, _ = index(shared)
    compatible(published, local)
    inbox.mkdir(mode=0o700, parents=True, exist_ok=True)
    library = inbox / local["id"]
    r.need(not library.is_symlink(), "Linked library")
    blocked = []
    pending = {}
    known = {}
    for path in sorted(shared.glob("event-*.json")):
        try:
            r.need(
                re.fullmatch("event-" + r.CODE + r"\.json", path.name), "Bad event name"
            )
            event = r.read(path)
            r.event_check(event, published)
            r.need(
                type(event["version"]) is int
                and type(event["revision"]) is int
                and isinstance(event["attachments"], list),
                "Invalid feedback types",
            )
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
            if not event.get("parent") or event["parent"] in known
        ]
        if not ready:
            blocked.extend(pending)
            break
        for ident in ready:
            event, raw = pending.pop(ident)
            subject = subjects[event["item"]]
            if event.get("parent") and known[event["parent"]] != subject:
                blocked.append(ident)
                continue
            r.put(root / f"event-{ident}.json", raw)
            known[ident] = subject
    # Never copy arbitrary shared receipts back into local state.
    r.ingest(root, inbox)
    for ident in known:
        name = f"receipt-{ident}.json"
        try:
            shared_write(shared / name, root / name)
        except (ValueError, OSError):
            blocked.append(ident)
    return {"verified": len(known), "waiting_or_conflicting": len(blocked)}


def send_reply(root, shared, ident):
    """Publish just the operator-selected response to an existing shared thread."""
    r.need(r.code(ident), "Invalid response ID")
    local = r.load(root)
    published, _ = index(shared)
    compatible(published, local)
    name = f"event-{ident}.json"
    event = r.read(root / name)
    row = r.event_check(event, published)
    r.need(
        event["id"] == ident and event.get("parent") and not event["attachments"],
        "Choose a text response with a parent",
    )
    parent = "event-" + event["parent"] + ".json"
    original = r.read(shared / parent)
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
        "action", choices=("publish", "receive", "reply", "watch", "agent")
    )
    for name in ("exchange", "shared", "inbox"):
        parser.add_argument(name, type=lambda s: Path(s).expanduser().absolute())
    parser.add_argument("--event", help="One approved text response to send")
    args = parser.parse_args()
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
