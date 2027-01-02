#!/usr/bin/env python3
"""Offline publication and receipt processing. Python 3.9+, no runtime packages."""

import argparse
import hashlib
import html
import json
import os
from pathlib import Path
import re
import shutil
import tempfile
import time
import uuid

ACCESS = {"remote-cleared", "local-only", "unclassified"}
KINDS = {
    "classification",
    "story",
    "direction",
    "asset",
    "catalog",
    "model",
    "simulation",
    "audio",
    "scene",
    "cut",
    "casting",
    "projection",
}
ACTIONS = {
    "note",
    "acknowledged",
    "working",
    "ready",
    "verified",
    "retained",
    "deferred",
    "reopen",
    "decision",
    "snapshot",
    "reply",
    "withdrawn",
}
CODE = r"[A-Za-z0-9][A-Za-z0-9_-]{0,95}"
BLOB = r"[a-f0-9]{64}\.(?:jpg|jpeg|png|mov|mp4|m4a|wav|glb|usdz|zip|fesrev)"
ROOT = Path(__file__).resolve().parents[1]


def need(ok, message):
    if not ok:
        raise ValueError(message)


def private(path):
    p = Path(path).expanduser().resolve()
    need(p != ROOT and ROOT not in p.parents, "Keep private files outside the checkout")
    return p


def encode(data):
    return (
        json.dumps(
            data,
            sort_keys=True,
            ensure_ascii=False,
            allow_nan=False,
            separators=(",", ":"),
        )
        + "\n"
    ).encode()


def digest(file):
    need(file.is_file() and not file.is_symlink(), "Missing or linked object")
    h = hashlib.sha256()
    with file.open("rb") as f:
        for chunk in iter(lambda: f.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def read(file):
    need(
        file.is_file() and not file.is_symlink() and file.stat().st_size <= 16000000,
        "Missing, linked or oversized metadata",
    )
    return json.loads(file.read_bytes())


def put(dest, data, replace=False):
    """Stage on the same volume. Never replace an immutable event with a different one."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    need(not dest.is_symlink(), "Linked destination")
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as out:
        tmp = Path(out.name)
        try:
            if isinstance(data, Path):
                with data.open("rb") as src:
                    shutil.copyfileobj(src, out)
            else:
                out.write(data)
            out.flush()
            os.fsync(out.fileno())
            if re.fullmatch(BLOB, dest.name):
                need(digest(tmp) == dest.stem, "Changed media")
            if replace:
                os.replace(tmp, dest)
            else:
                try:
                    os.link(tmp, dest)
                except FileExistsError:
                    need(digest(tmp) == digest(dest), "Immutable object conflict")
        finally:
            tmp.unlink(missing_ok=True)


def code(v):
    return isinstance(v, str) and re.fullmatch(CODE, v)


def media(path):
    return digest(path) + path.suffix.lower()


def validate_generation(job):
    plan = job["generation"]
    audio = job.get("mobile", {})
    need(isinstance(plan, dict) and audio.get("lines") and set(plan) - {"rights", "recovery", "ceiling"} ==
         {"token", "state", "credits", "reserved", "limit", "numbers", "preserved"}
         and isinstance(plan["token"], str) and re.fullmatch("[0-9a-f]{64}", plan["token"])
         and plan["state"] in ("ready","setup","rights","requested","queued","running","held","complete")
         and all(type(plan[k]) is int and 0 <= plan[k] <= 100_000_000 for k in ("credits","limit","reserved"))
         and 1 <= plan["credits"] <= 10_000_000
         and all(isinstance(plan[k],list) for k in ("numbers","preserved")) and plan["numbers"],
         "Invalid recording estimate")
    if "ceiling" in plan:
        need(plan["state"] == "held" and type(plan["ceiling"]) is int
             and 0 <= plan["ceiling"] <= 100_000_000 and "recovery" not in plan, "Invalid episode cap")
    if "recovery" in plan:
        r = plan["recovery"]
        need(plan["state"] == "held" and isinstance(r, dict) and set(r) == {"kind","token","cost","missing"}
             and isinstance(r["token"], str) and re.fullmatch("[0-9a-f]{64}", r["token"])
             and r["kind"] in ("rate", "checks", "history") and type(r["cost"]) is int
             and 0 <= r["cost"] <= plan["credits"] and (r["kind"] == "rate") == (r["cost"] > 0)
             and isinstance(r["missing"], list) and all(type(n) is int and n in plan["numbers"] for n in r["missing"])
             and len(r["missing"]) == len(set(r["missing"])) and (r["kind"] == "checks") == (not r["missing"]),
             "Invalid recovery")
    if "rights" in plan:
        report = plan["rights"]
        need(plan["state"] == "requested" and isinstance(report, dict)
             and set(report) == {"token", "state", "last", "count", "sources"}
             and isinstance(report["token"], str) and re.fullmatch("[a-f0-9]{64}", report["token"])
             and report["state"] in ("blocked", "unavailable", "enrollment")
             and report["last"] in ("none", "evidence", "replace", "refresh", "multiple")
             and type(report["count"]) is int and 0 <= report["count"] <= 500
             and isinstance(report["sources"], list) and len(report["sources"]) <= 500
             and (report["state"] == "blocked") == bool(report["sources"]), "Invalid rights checklist")
        seen = set()
        for row in report["sources"]:
            need(isinstance(row, dict) and set(row) - {"detail"} == {"id", "kind", "reason", "shots"}
                 and isinstance(row["id"], str) and re.fullmatch("S[0-9]{3}", row["id"]) and row["id"] not in seen
                 and row["kind"] in ("voice", "sound", "visual")
                 and row["reason"] in ("study", "territory", "expired", "review")
                 and isinstance(row["shots"], list) and len(row["shots"]) <= 100
                 and all(type(n) is int and 1 <= n <= 100000 for n in row["shots"]), "Invalid rights source")
            if "detail" in row:
                card = row["detail"]
                keys = {"title", "origin", "preview", "basis", "need", "credit"}
                quote = {"credits", "estimate", "until"}
                need(isinstance(card, dict) and set(card) - {"outcome", "territory", "fileCheck"} in (keys | {"lane"}, keys | {"lane"} | quote)
                     and card["lane"] in ("evidence", "check", "decision"), "Invalid source summary")
                if "fileCheck" in card:
                    need(card["fileCheck"] in ("matched","unknown","missing","changed"), "Invalid file check")
                if "territory" in card:
                    need(row["reason"] == "study" and card.get("fileCheck") == "matched" and isinstance(card["territory"], str)
                         and len(card["territory"]) <= 80, "Invalid screening territory")
                for field in set(card) - {"credits"}:
                    t = card[field]
                    need(isinstance(t, str) and t.strip() and t.isprintable()
                         and len(t) <= (72 if field == "credit" else 240)
                         and not re.search(r"[/\\{}<>]|(?:file|data|javascript):|[\w.-]+@[\w.-]+|\b[a-f0-9]{40,}\b", t, re.I),
                         "Private or invalid rights summary")
                if "credits" in card:
                    need(type(card["credits"]) is int and 1 <= card["credits"] <= 10_000_000
                         and re.fullmatch(r"\d{4}-\d{2}-\d{2}", card["until"]), "Invalid replacement estimate")
            seen.add(row["id"])
    numbers = plan["numbers"] + plan["preserved"]
    need(all(type(n) is int for n in numbers) and len(set(numbers)) == len(numbers)
         and set(numbers) == {line["number"] for line in audio["lines"] if "take" not in line},
         "Quote must account for precisely the missing lines")


def validate_mobile(job):
    data = job["mobile"]
    def sha(s):
        return isinstance(s, str) and re.fullmatch("[0-9a-f]{64}", s)
    need(job["state"] == "ready" and isinstance(data, dict)
         and set(data) <= {"token", "sha256", "frames", "fps", "lines", "questions", "outcome"}
         and sha(data.get("token")) and isinstance(data.get("lines"), list)
         and isinstance(data.get("questions"), dict) and len(data["questions"]) <= 16
         and all(code(k) and isinstance(v, str) and 0 < len(v) <= 500 for k,v in data["questions"].items())
         and data.get("outcome") in (None, "recorded", "rework", "held", "selected", "requested", "blocked")
         and type(data.get("frames")) is int and type(data.get("fps")) is int,
         "Invalid mobile review")
    if not job["cues"]:
        need(not data["lines"] and sha(data.get("sha256")) and 1 < data["frames"] <= 100000000
             and 1 <= data["fps"] <= 240, "Invalid listening assignment")
        return
    need(len(data["lines"]) == len(job["cues"]) and data["frames"] == data["fps"] == 0
         and not data["questions"], "Check recording lines")
    for line, cue in zip(data["lines"], job["cues"]):
        need(isinstance(line, dict) and isinstance(cue, dict) and set(line) <=
             {"number","role","text","take","flags"} and type(line.get("number")) is int
             and line["number"] == cue.get("number")
             and isinstance(line.get("role"), str) and len(line["role"]) <= 160
             and isinstance(line.get("text"), str) and len(line["text"]) <= 5000
             and type(line.get("flags")) is int and 0 <= line["flags"] <= 1000
             and (sha(line.get("take")) if cue.get("state") in ("timing","fits") else "take" not in line),
             "Invalid recording candidate")
    need(sha(data.get("sha256")) if any("take" in line for line in data["lines"])
         else data.get("sha256") == "", "Missing take package")


def validate_artwork(doc, items, waiting):
    """Allow only panels already in this library and linked to the approved cut."""
    reviews = doc.get("artworkReviews", {})
    need(isinstance(reviews, dict), "Check artwork assignments")
    states = {w["item"]: w["state"] for w in doc.get("work", [])}
    for parent, art in reviews.items():
        work = doc.get("productionWork", {}).get(parent, {})
        need(parent in waiting and work.get("dispatchStage") == "briefs"
             and work.get("boardReview") == "pass" and work.get("preview")
             and isinstance(art, dict) and set(art) == {"key","owners","rows"}
             and isinstance(art["key"], str) and re.fullmatch("[a-f0-9]{64}", art["key"])
             and isinstance(art["rows"], list) and 0 < len(art["rows"]) <= 500
             and len(art["rows"]) == work["motion"]["shots"], "Check artwork assignment")
        owners = art["owners"]
        panel = doc.get("administration", {})
        need(isinstance(owners, list) and owners and all(isinstance(k,str) and k in panel.get("admins",[])
             and k in doc.get("processingDevices",[]) and any(m.get("id") == k and m.get("enabled") is True
             and m.get("owner") is True for m in panel.get("members",[])) for k in owners)
             and len(set(owners)) == len(owners), "Check artwork authority")
        groups, shots = {}, set()
        for row in art["rows"]:
            need(isinstance(row, dict) and set(row) - {"flagged","choice","previous"} ==
                 {"shot","scene","file","gallery","suggestion"}
                 and all(isinstance(row[k],str) for k in ("shot","scene","file","gallery"))
                 and re.fullmatch("[A-Za-z0-9_.-]{1,96}", row["shot"]) and row["shot"] not in shots
                 and re.fullmatch("[A-Za-z0-9_.-]{1,32}", row["scene"])
                 and re.fullmatch(r"[a-f0-9]{64}\.jpg", row["file"])
                 and row["suggestion"] in ("keep","replace","check") and type(row.get("flagged",False)) is bool
                 and ("choice" not in row or row["choice"] in ("keep","replace","conflict")), "Check artwork panel")
            shots.add(row["shot"])
            groups.setdefault(row["gallery"], []).append(row)
        need(len(groups) == work["sceneCount"] == len({r["scene"] for r in art["rows"]}), "Check artwork coverage")
        for key, rows in groups.items():
            card = items.get(key)
            need(card and states.get(key) == "library" and card["kind"] == "direction"
                 and card["refs"] == [parent, work["preview"]]
                 and all(card[k] == items[parent][k] for k in ("show","season","episode","revision"))
                 and len({r["scene"] for r in rows}) == 1
                 and [m["file"] for m in card["media"]] == [r["file"] for r in rows],
                 "Check artwork edition and media")
            for index, row in enumerate(rows):
                if "previous" not in row:
                    continue
                versions = row["previous"]
                need("choice" not in row and isinstance(versions,list) and 0 < len(versions) <= 64,
                     "Check artwork history")
                seen = {key}
                for number, version in enumerate(versions):
                    need(isinstance(version,dict) and set(version) == {"gallery","file","shot","scene","number","total"}
                         and version["shot"] == row["shot"] and version["scene"] == row["scene"]
                         and type(version["number"]) is int and version["number"] == number
                         and type(version["total"]) is int and version["total"] == len(versions)
                         and isinstance(version["gallery"],str) and version["gallery"] not in seen
                         and isinstance(version["file"],str) and re.fullmatch(r"[a-f0-9]{64}\.jpg",version["file"]),
                         "Check previous panel")
                    seen.add(version["gallery"])
                    previous = items.get(version["gallery"])
                    need(previous and states.get(version["gallery"]) == "library"
                         and all(previous[k] == card[k] for k in ("kind","refs","show","season","episode","revision"))
                         and len(previous["media"]) == len(rows)
                         and previous["media"][index]["file"] == version["file"]
                         and previous["media"][index]["label"] == card["media"][index]["label"],
                         "Check previous artwork gallery and slot")



def stage_offers(doc):
    """Certify addressable producer offers in one complete publication.

    The digest describes a snapshot. Recompute on every publication or use.
    It cannot establish delivery, pickup or a person's decision.
    """
    validate(doc)
    items = {row["id"]: row for row in doc["items"]}
    result = {}
    for uid, devices in doc.get("producerStages", {}).items():
        # A deliberately disabled stage remains representable for recovery.
        if not devices:
            continue
        record = dict(library=doc["id"], item=items[uid], audience=sorted(devices))
        result[uid] = hashlib.sha256(encode(record)).hexdigest()
    return result


def validate(doc):
    need(
        doc["version"] == 1 and code(doc["id"]) and doc["title"].strip(),
        "Invalid library",
    )
    retired = doc.get("retiredItemsV1", [])
    withdrawn = doc.get("withdrawnMediaV1", [])
    need(all(isinstance(ids, list) and all(code(i) for i in ids)
             and len(set(ids)) == len(ids) for ids in (retired, withdrawn)), "Invalid removal list")
    keys = {row["id"] for row in doc["items"]}
    need(keys.isdisjoint(retired) and set(withdrawn) <= keys
         and not any(w["item"] in withdrawn for w in doc.get("work", []))
         and (not withdrawn or "work" in doc), "Removed item is still assigned")
    seen, versions = set(), set()
    links = {}
    for row in doc["items"]:
        key = row["id"]
        sub = row["subject"]
        rev = row["revision"]
        need(
            code(key)
            and key not in seen
            and code(sub)
            and type(rev) is int
            and rev > 0
            and (sub, rev) not in versions,
            "Missing or repeated revision identity",
        )
        need(
            row["kind"] in KINDS
            and all(
                isinstance(row[x], str)
                for x in ("title", "show", "season", "episode", "details")
            ),
            "Invalid item",
        )
        seen.add(key)
        versions.add((sub, rev))
        if "reviewAccess" in row:
            permission = row["reviewAccess"]
            need(
                row["kind"] != "story"
                and isinstance(permission, dict)
                and set(permission) == {"asset", "access", "previous", "fixed"}
                and code(permission["asset"])
                and code(permission["previous"])
                and type(permission["fixed"]) is bool
                and isinstance(permission["access"], str)
                and permission["access"] in ACCESS
                and (not permission["fixed"] or permission["access"] == "local-only"),
                "Invalid review access",
            )
        questions = row.get("questions", [])
        need(
            len(questions) <= 64
            and all(code(q["id"]) and q["text"].strip() for q in questions)
            and len({q["id"] for q in questions}) == len(questions),
            "Invalid review form",
        )
        if "decisionMode" in row:
            need(
                row["decisionMode"] in ("draft-v1", "stage-v1")
                and row["kind"] not in ("story", "classification")
                and questions,
                "Invalid decision scope",
            )
        blocks = row["blocks"]
        need(
            all(code(b["id"]) and b["text"].strip() for b in blocks)
            and len({b["id"] for b in blocks}) == len(blocks),
            "Invalid block",
        )
        need(
            all(
                re.fullmatch(BLOB, m["file"]) and m["label"].strip()
                for m in row["media"]
            ),
            "Invalid media",
        )
        extensions = [Path(m["file"]).suffix for m in row["media"]]
        if row["kind"] in {
            "model",
            "projection",
            "audio",
            "casting",
            "asset",
            "catalog",
            "scene",
            "cut",
            "simulation",
        }:
            types = {
                "model": {".usdz", ".glb"},
                "projection": {".mov", ".mp4"},
                "audio": {".wav", ".m4a"},
                "casting": {".zip"},
                "asset": {".png", ".jpg", ".jpeg"},
                "catalog": {".png", ".jpg", ".jpeg"},
                "simulation": {".mp4", ".mov", ".usdz", ".glb"},
            }
            need(
                set(extensions) <= types.get(row["kind"], {".mov", ".mp4", ".zip"}),
                "Unsupported media for review type",
            )
            if row["kind"] == "projection":
                need(len(extensions) == 2, "A projection needs two layers")
            if (
                row["kind"] in {"model", "casting", "simulation"}
                or ".zip" in extensions
            ):
                need(len(extensions) == 1, "Create one review per package or model")
            if row["kind"] == "audio":
                if blocks and blocks[0]["id"] == "soundNotesV1":
                    parent = next((i for i in doc["items"] if row["refs"] == [i["id"]]), None)
                    need(parent and parent["kind"] == "direction"
                         and all(parent[k] == row[k] for k in ("show", "season", "episode", "revision"))
                         and not questions and "decisionMode" not in row
                         and 1 <= len(extensions) == len(blocks) <= 12
                         and set(extensions) == {".wav"}
                         and len({m["file"] for m in row["media"]}) == len(blocks),
                         "Check sound note clips and edition")
                else:
                    need(len(extensions) <= 2, "Use a casting round for larger voice sets")
        if row["kind"] == "classification":
            need(
                "reviewAccess" in row
                and not (blocks or row["media"] or questions or row["refs"]),
                "Classification items are metadata only",
            )
        elif row["kind"] in ("story", "direction"):
            need(blocks, "Empty script")
            if row["kind"] == "story":
                need(
                    not row["details"]
                    and not row["media"]
                    and not row["refs"]
                    and all(set(b) == {"id", "text"} for b in blocks),
                    "Blind packet contains extra context",
                )
        else:
            need(
                len(row["media"]) >= (2 if row["kind"] == "projection" else 1),
                "Missing media",
            )
        need(not set(withdrawn).intersection(row["refs"]), "Referenced media cannot be withdrawn")
        links[key] = row["refs"]
    if "work" in doc:
        requests = doc["work"]
        latest = {}
        for row in doc["items"]:
            latest[row["subject"]] = max(latest.get(row["subject"], 0), row["revision"])
        active = {
            i["id"] for i in doc["items"] if latest[i["subject"]] == i["revision"]
        }
        indexed = set()
        need(isinstance(requests, list), "Invalid work list")
        for entry in requests:
            need(
                set(entry) == {"item", "state", "label"}
                and entry["item"] in seen
                and entry["item"] not in indexed
                and entry["state"] in {"action", "waiting", "library", "history"}
                and (entry["state"] == "history" or entry["item"] in active)
                and isinstance(entry["label"], str)
                and len(entry["label"]) <= 320,
                "Invalid assignment or superseded edition",
            )
            indexed.add(entry["item"])
    activity = doc.get("activity", {})
    waiting = {w["item"] for w in doc.get("work", []) if w["state"] == "waiting"}
    assigned = {w["item"] for w in doc.get("work", []) if w["state"] == "action"}
    if "productionRecovery" in doc:
        check = doc["productionRecovery"]
        need(isinstance(check, dict) and set(check) == {"token", "state", "checked", "shows", "failed"}
             and isinstance(check["token"], str) and re.fullmatch("[a-f0-9]{64}", check["token"])
             and check["state"] in ("ready", "checked", "attention", "interrupted", "expired")
             and all(type(check[k]) is int for k in ("checked", "shows", "failed"))
             and 0 <= check["failed"] <= check["shows"] <= 10000 and 0 <= check["checked"] <= 253402300799
             and (check["checked"] == 0) == (check["state"] == "ready")
             and (check["failed"] > 0) == (check["state"] == "attention")
             and (check["state"] != "checked" or check["shows"] > 0), "Invalid production recovery report")
    stages = doc.get("producerStages", {})
    need(isinstance(stages, dict), "Invalid producer assignments")
    if stages:
        panel = doc.get("administration", {})
        need(isinstance(panel, dict) and isinstance(panel.get("members"), list)
             and isinstance(panel.get("admins"), list), "Missing producer directory")
        active_owners = {m["id"] for m in panel["members"]
                         if isinstance(m, dict) and code(m.get("id")) and m.get("enabled") is True
                         and m.get("owner") is True and m["id"] in panel["admins"]
                         and m["id"] in doc.get("processingDevices", [])}
        for item, devices in stages.items():
            row = next((i for i in doc["items"] if i["id"] == item), None)
            need(item in assigned and row and row["kind"] == "direction"
                 and row.get("decisionMode") == "stage-v1" and row["blocks"] and row["blocks"][0]["id"] != "claim"
                 and isinstance(devices, list) and all(code(d) and d in active_owners for d in devices)
                 and len(set(devices)) == len(devices), "Check producer stage and assigned devices")
    parents = set()
    for row in doc["items"]:
        if (row["id"] in assigned and row["kind"] == "audio" and row["blocks"]
                and row["blocks"][0]["id"] == "soundNotesV1"):
            parent, = row["refs"]
            need(parent in waiting and parent not in parents, "Expected one current sound review")
            parents.add(parent)
    need(isinstance(activity, dict), "Invalid production activity")
    for item, update in activity.items():
        need(
            item in waiting
            and isinstance(update, dict)
            and set(update) == {"state", "since", "checked"}
            and update["state"] in ("queued", "running", "stalled", "checking")
            and type(update["since"]) is int
            and type(update["checked"]) is int
            and 0 < update["since"] <= update["checked"] < 100_000_000_000,
            "Invalid production activity",
        )
    for field in ("reported", "workerSeen"):
        if field in doc:
            need(type(doc[field]) is int and 0 < doc[field] < 100_000_000_000, "Invalid report time")
    steps = doc.get("steps", {})
    need(isinstance(steps, dict), "Invalid next steps")
    if "steps" in doc:
        need(all(isinstance(steps.get(parent), dict) and steps[parent].get("kind") == "inspect"
                 for parent in parents), "Sound review requires an editor follow-up")
    items = {i["id"]: i for i in doc["items"]}
    pictures = doc.get("pictureDispatch", {})
    need(isinstance(pictures, dict), "Invalid picture dispatch list")
    for item, job in pictures.items():
        need(item in waiting and items[item]["kind"] == "direction" and not items[item].get("decisionMode")
             and item not in activity and item not in steps and item not in doc.get("followUps", {})
             and isinstance(job, dict) and set(job) == {"key", "state", "shots"}
             and isinstance(job["key"], str) and re.fullmatch("[0-9a-f]{64}", job["key"])
             and job["state"] in ("ready", "queued", "failed", "complete")
             and type(job["shots"]) is int and 1 <= job["shots"] <= 100000, "Invalid picture dispatch")
    production = doc.get("productionWork", {})
    need(isinstance(production, dict), "Invalid production queue")
    linked_reviews = set()
    for item, task in production.items():
        need(item in waiting and items[item]["kind"] == "direction" and not items[item].get("decisionMode")
             and isinstance(task, dict) and set(task) <= {"kind", "state", "key", "due", "found", "unmatched", "raised", "preview", "boardReview", "sceneCount", "motion", "shotStage", "shotCard", "dispatchStage", "dispatchCard", "overrunCue", "timingCheck", "affectedLines", "openedAt", "acceptedAt", "requestedAt"}
             and task.get("kind") in ("preview", "scenes", "mix", "archive", "casting", "verification", "changes", "conflict", "script", "inspect")
             and task.get("state") in ("open", "queued", "prepared", "failed", "claimed", "overdue")
             and type(task.get("due")) is int and 0 < task["due"] < 100000000000
             and not (task["state"] == "claimed" and "raised" in task)
             and ("raised" not in task or type(task["raised"]) is int and 0 < task["raised"] < 100000000000)
             and ("found" not in task or type(task["found"]) is int and 0 <= task["found"] <= 5000)
             and ("key" not in task or isinstance(task["key"], str) and re.fullmatch("[a-f0-9]{64}", task["key"])),
             "Invalid production work")
        if "openedAt" in task:
            need(type(task["openedAt"]) is int and 0 < task["openedAt"] < 100000000000
                 and task.get("raised", task["openedAt"]) >= task["openedAt"], "Invalid opening time")
        if "requestedAt" in task:
            need("openedAt" in task and type(task["requestedAt"]) is int
                 and task["openedAt"] <= task["requestedAt"] < 100000000000
                 and task["requestedAt"] <= task.get("raised", task["requestedAt"]),
                 "Invalid request time")
        if "acceptedAt" in task:
            need("openedAt" in task and "raised" not in task and task["state"] in ("claimed", "overdue")
                 and type(task["acceptedAt"]) is int and task.get("requestedAt", task["openedAt"]) <= task["acceptedAt"] < 100000000000,
                 "Invalid acceptance time")
        if "found" in task:
            need(task["kind"] in ("archive","casting") and task["state"] in ("prepared","claimed","overdue"),
                 "Invalid recording search result")
        if "unmatched" in task:
            need("found" in task and type(task["unmatched"]) is int and task["unmatched"] >= 0
                 and 1 <= task["found"] + task["unmatched"] <= 5000, "Invalid recording search totals")
        if "sceneCount" in task:
            need("preview" in task and type(task["sceneCount"]) is int and 1 <= task["sceneCount"] <= 5000,
                 "Invalid scene count")
        if "motion" in task:
            motion = task["motion"]
            need(task.get("boardReview") == "pass" and "sceneCount" in task
                 and isinstance(motion, dict) and set(motion) == {"shots","briefs","references","prompts","clips"}
                 and type(motion["shots"]) is int
                 and all(type(v) is int and 0 <= v <= motion["shots"] for v in motion.values())
                 and motion["shots"] == pictures.get(item,{}).get("shots")
                 and motion["briefs"] <= task["sceneCount"] <= motion["shots"], "Invalid shot readiness")
        if "shotStage" in task or "shotCard" in task:
            stage = task.get("shotStage")
            need(stage in ("review", "references", "changes", "verify") and "motion" in task
                 and task["kind"] == "scenes" and task["state"] in ("prepared", "claimed", "overdue")
                 and task["motion"]["briefs"] == task["sceneCount"]
                 and ("shotCard" in task) == (stage == "review"), "Invalid shot stage")
            if stage == "review":
                uid = task["shotCard"]
                need(code(uid) and stages.get(uid) and task["state"] == "prepared"
                     and [q["id"] for q in items[uid].get("questions",[])] == ["shots"]
                     and not {"key","acceptedAt","raised"} & task.keys()
                     and all(items[uid][k] == items[item][k] for k in ("show","season","episode","revision")),
                     "Check current shot assignment")
        if "dispatchStage" in task or "dispatchCard" in task:
            plan = task.get("dispatchStage")
            reference = task.get("shotStage") == "references"
            need(plan in ("references","editorial","briefs","revision","feedback","verify","access")
                 and (task["kind"] == "inspect" or reference) and "shotCard" not in task
                 and (plan not in ("references","briefs") or reference)
                 and (plan not in ("editorial","revision") or task["kind"] == "inspect")
                 and ("dispatchCard" in task) == (plan in ("references","editorial")), "Invalid work plan")
            if "dispatchCard" in task:
                uid = task["dispatchCard"]
                need(code(uid) and stages.get(uid) and task["state"] == "prepared"
                     and [q["id"] for q in items[uid].get("questions",[])] == [plan]
                     and not {"key","acceptedAt","raised"} & task.keys()
                     and all(items[uid][k] == items[item][k] for k in ("show","season","episode","revision")),
                     "Check production plan assignment")
        for link in ("shotCard","dispatchCard"):
            if link in task:
                need(task[link] not in linked_reviews, "Duplicate review link")
                linked_reviews.add(task[link])
        if "timingCheck" in task:
            need("overrunCue" in task and task["timingCheck"] in ("verify", "picture", "dialogue", "inspect"),
                 "Invalid timing check")
        if "affectedLines" in task:
            need("timingCheck" in task and type(task["affectedLines"]) is int and 1 <= task["affectedLines"] <= 5000,
                 "Invalid timing count")
        if "overrunCue" in task:
            need(task["kind"] == "mix" and task["state"] in ("failed","claimed","overdue")
                 and isinstance(task["overrunCue"], str)
                 and re.fullmatch(r"C-E[0-9]{2,3}-S[0-9]{2,3}-[0-9]{3,5}", task["overrunCue"]), "Invalid cue")
        if "boardReview" in task:
            need("preview" in task and task["boardReview"] in ("pass","rework","uncertain","conflict"),
                 "Invalid storyboard review")
        if "preview" in task:
            need(isinstance(task["preview"], str), "Invalid preview ID")
            cut = items.get(task["preview"], {})
            need(task["kind"] == "scenes" and pictures.get(item, {}).get("state") == "complete"
                 and cut.get("kind") == "cut" and cut["refs"] == [item]
                 and all(cut[k] == items[item][k] for k in ("show", "season", "episode", "revision"))
                 and any(w["item"] == cut["id"] and w["state"] == "library" for w in doc["work"])
                 and len(cut["media"]) == 1 and cut["media"][0]["file"].endswith(".mp4"),
                 "Invalid storyboard preview")
    for item, step in steps.items():
        need(
            item in activity and activity[item]["state"] == "stalled"
            and items[item]["kind"] == "direction"
            and isinstance(step, dict)
            and set(step) <= {"kind", "key", "claims", "ok", "checked", "assignment"}
            and step.get("kind") in ("research", "listen", "recordings", "inspect")
            and ("key" not in step or (isinstance(step["key"], str)
                and re.fullmatch("[0-9a-f]{64}", step["key"])))
            and ("ok" in step) == ("checked" in step)
            and ("ok" not in step or (type(step["ok"]) is bool and
                type(step["checked"]) is int and 0 < step["checked"] < 100_000_000_000)),
            "Invalid production handoff",
        )
        if "assignment" in step:
            job = step["assignment"]
            need(isinstance(job, dict) and "key" in step and step["kind"] in ("listen", "recordings")
                 and set(job) <= {"state", "token", "cues", "code", "mobile", "generation", "remoteRequested", "scriptHold", "remoteStatus", "deliveryKey", "episodeReview"}
                 and ("episodeReview" not in job or (job["episodeReview"] == "episode-v1"
                      and step["kind"] == "listen" and isinstance(job.get("mobile"), dict)
                      and "outcome" not in job["mobile"]))
                 and ("deliveryKey" not in job or (step["kind"] == "listen" and
                      job.get("remoteStatus") == "clearance" and isinstance(job["deliveryKey"], str)
                      and re.fullmatch("[0-9a-f]{64}", job["deliveryKey"])))
                 and ("remoteStatus" not in job or (job.get("remoteRequested") is True and
                      job["remoteStatus"] in ("clearance", "transfer", "repair")))
                 and ("scriptHold" not in job or (job["scriptHold"] is True and "generation" not in job))
                 and ("remoteRequested" not in job or (job["remoteRequested"] is True and
                      job.get("state") == "ready" and "mobile" not in job and "generation" not in job))
                 and job.get("state") in ("available", "ready")
                 and isinstance(job.get("token"), str) and re.fullmatch("[0-9a-f]{64}", job["token"])
                 and (job.get("code") == job["token"][:12].upper() if job["state"] == "ready"
                      else "code" not in job)
                 and isinstance(job.get("cues"), list) and len(job["cues"]) <= 5000
                 and bool(job["cues"]) == (step["kind"] == "recordings"), "Invalid assignment")
            if "mobile" in job:
                validate_mobile(job)
            if "generation" in job:
                validate_generation(job)
            last = 0
            for cue in job["cues"]:
                need(isinstance(cue, dict) and set(cue) <= {"number", "state", "overMS"}
                     and type(cue.get("number")) is int and last < cue["number"] <= 100000
                     and cue.get("state") in ("fits", "timing", "source", "unchecked")
                     and ((type(cue.get("overMS")) is int and 0 < cue["overMS"] <= 86400000)
                          if cue["state"] == "timing" else "overMS" not in cue), "Invalid cue")
                last = cue["number"]
        if "claims" in step:
            lines = {b["id"] for b in items[item]["blocks"]}
            claims = step["claims"]
            need(
                step["kind"] == "research" and isinstance(claims, dict)
                and len(claims) <= 1000 and all(
                    re.fullmatch("C[0-9]{1,8}", k) and isinstance(ids, list)
                    and len(ids) <= len(lines) and all(isinstance(i, str) and i in lines for i in ids)
                    for k, ids in claims.items()
                ), "Unknown claim passage",
            )
    receipts = doc.get("acknowledgments", {})
    need(
        isinstance(receipts, dict)
        and all(
            code(k) and isinstance(v, str) and re.fullmatch("[0-9a-f]{64}", v)
            for k, v in receipts.items()
        ),
        "Invalid receipt summary",
    )
    applications = doc.get("applications", {})
    need(isinstance(applications, dict) and all(
        event in receipts and isinstance(result, dict) and set(result) == {"state", "sha256"}
        and result["sha256"] == receipts[event]
        and result["state"] in ("applied", "held", "pending", "superseded", "rejected")
        for event, result in applications.items()
    ), "Invalid application summary")
    progress = doc.get("executionV1", {})
    need(isinstance(progress, dict), "Invalid progress")
    for key, step in progress.items():
        row = items.get(key, {})
        need(key in waiting and row.get("kind") == "direction" and "decisionMode" not in row
             and isinstance(step, dict)
             and set(step) == {"revision", "phase", "next", "since", "due"}
             and all(type(step[k]) is int and 0 < step[k] < 100_000_000_000
                     for k in ("since", "due", "revision"))
             and row["revision"] == step["revision"] and step["since"] < step["due"]
             and step["phase"] in ("review", "queued", "running", "retry", "verify", "reconcile", "operator")
             and isinstance(step["next"], str) and re.fullmatch(r"[ -~]{1,150}", step["next"])
             and step["next"].strip(), "Invalid execution summary")
    validate_artwork(doc, items, waiting)
    done = set()
    for key, parents in links.items():
        need(set(parents) <= done, "Unknown, cyclic or forward asset dependency")
        done.add(key)


def load(root):
    doc = read(root / "production.json")
    validate(doc)
    return doc


def withdrawal_history(root, doc, files=None):
    """Keep private blob exclusions across retirement and empty mirror rebuilds."""
    if files is None:
        removed = set(doc.get("withdrawnMediaV1", []))
        files = {m["file"] for row in doc["items"] if row["id"] not in removed for m in row["media"]}
    path = root / ".drive-withdrawals.json"
    previous = set()
    if path.exists() or path.is_symlink():
        history = read(path)
        need(history["library"] == doc["id"] and isinstance(history["blobs"], list)
               and all(re.fullmatch(BLOB, name) for name in history["blobs"]),
               "Check private withdrawal history")
        previous = set(history["blobs"])
    excluded = previous | ({m["file"] for row in doc["items"] for m in row["media"]} - files)
    need(files.isdisjoint(excluded), "Previously withdrawn media remains in the catalog")
    if excluded != previous:
        put(path, encode(dict(library=doc["id"], blobs=sorted(excluded))), replace=True)
    return excluded


def publish(root, spec, *, stage_only=False):
    root.mkdir(parents=True, exist_ok=True)
    need(
        root != spec.parent and root not in spec.parents,
        "Keep source and review folders separate",
    )
    raw = read(spec)
    old = load(root) if (root / "production.json").exists() else None
    doc = dict(version=1, id=raw["id"], title=raw["title"], items=[])
    if old:
        need(old["id"] == doc["id"], "Different library")
        need(stage_only or not any(k in old for k in (
            "applications", "productionWork", "artworkReviews", "executionV1", "administration",
            "producerStages", "productionRecovery", "processingDevices")),
            "Refresh this managed library through its original receiver")
        # The canonical catalog explicitly retires IDs. Omitting an item from
        # a partial input spec never removes it. Keep receipts and references.
        retired = old.get("retiredItemsV1", [])
        if "retiredItemsV1" in raw:
            requested = raw["retiredItemsV1"]
            need(isinstance(requested, list) and all(code(i) for i in requested), "Invalid retirement")
            removed = set(requested) - set(retired)
            need(removed <= {row["id"] for row in old["items"]}, "Unknown retirement")
            if removed:
                need(not any(read(path)["item"] in removed for path in root.glob("event-*.json")),
                     "Keep items with feedback in history")
            retired = sorted(set(retired) | removed)
        if retired:
            doc["retiredItemsV1"] = retired
        doc["items"].extend(row for row in old["items"] if row["id"] not in retired)
    if "work" in raw:
        doc["work"] = raw["work"]
        for field in ("activity", "steps", "reported", "workerSeen", "pictureDispatch"):
            if field in raw:
                doc[field] = raw[field]
    elif old and "work" in old:
        raise ValueError("Include the complete work list on refresh")
    if old and old.get("acknowledgments"):
        doc["acknowledgments"] = old["acknowledgments"]
    by_id = {i["id"]: i for i in doc["items"]}
    copies = {}
    for x in raw["items"]:
        row = {
            k: x.get(k, "") for k in ("title", "show", "season", "episode", "details")
        }
        row.update(
            id=x["id"],
            subject=x.get("subject", x["id"]),
            revision=x.get("revision", 1),
            kind=x["kind"],
            refs=x.get("refs", []),
            blocks=x.get("blocks", []),
            media=[],
        )
        if "reviewAccess" in x:
            row["reviewAccess"] = x["reviewAccess"]
        if "decisionMode" in x:
            row["decisionMode"] = x["decisionMode"]
        if "questions" in x:
            row["questions"] = x["questions"]
        for m in x.get("media", []):
            path = spec.parent / m["path"]
            need(
                spec.parent.resolve() in path.resolve().parents
                and not path.is_symlink(),
                "Use local media beneath the spec",
            )
            name = media(path)
            row["media"].append(dict(file=name, label=m["label"]))
            copies[name] = path
        if row["id"] in by_id:
            need(
                row == by_id[row["id"]],
                "Revision is immutable. Publish a new ID and revision.",
            )
        else:
            doc["items"].append(row)
            by_id[row["id"]] = row
    removed_media = set((old or {}).get("withdrawnMediaV1", []))
    marker = root / ".withdrawn-media.json"
    if marker.exists() or marker.is_symlink():
        record = read(marker)
        need(record["library"] == doc["id"] and isinstance(record["items"], dict), "Check withdrawn media")
        removed_media.update(record["items"])
        need(not set(record["items"].values()).intersection(copies), "Withdrawn media is still selected")
    if removed_media:
        doc["withdrawnMediaV1"] = sorted(removed_media - set(doc.get("retiredItemsV1", [])))
    # Drop stale or unrecognized hints. The index and feedback must remain usable.
    reports = raw.get("episodePhasesV1")
    if isinstance(reports, dict):
        progress = {}
        for w in doc.get("work", []):
            uid = w["item"]
            entry = reports.get(uid)
            item = by_id[uid]
            if (w["state"] == "history" or item["kind"] != "direction" or not item["episode"]
                    or not isinstance(entry, dict) or entry.get("revision") != str(item["revision"])):
                continue
            fields = {key: entry[key] for key in ("script", "audio", "scenes", "review")
                      if entry.get(key) in ("complete", "blocked", "ready", "waiting", "decision")}
            if entry.get("casting") in ("selected", "waiting"):
                fields["casting"] = entry["casting"]
            basis = entry.get("basis")
            if isinstance(basis, str) and re.fullmatch("[0-9a-f]{64}", basis):
                fields["basis"] = basis
            reading = entry.get("reading")
            linked = by_id.get(reading) if isinstance(reading, str) else None
            if (linked and linked["kind"] == "story" and
                    all(linked[k] == item[k] for k in ("show", "season", "episode", "revision"))):
                fields["reading"] = reading
            if fields:
                progress[uid] = dict(fields, revision=entry["revision"])
        if progress and len(encode(dict(doc, episodePhasesV1=progress))) <= 16000000:
            doc["episodePhasesV1"] = progress
    validate(doc)
    need(len(encode(doc)) <= 16000000, "Split this library into smaller indexes")
    for name, path in copies.items():
        put(root / name, path)
    if not stage_only:
        # An offline retirement can remove the only reference to hidden media
        # before Drive has observed it. Retain the exclusion across rebuilds.
        if old:
            withdrawal_history(root, dict(old, withdrawnMediaV1=removed_media))
        withdrawal_history(root, doc)
        put(root / "production.json", encode(doc), replace=True)
    return doc


def event_check(event, doc):
    need(
        event["version"] == 1
        and event["library"] == doc["id"]
        and code(event["id"])
        and code(event["author"])
        and event["action"] in ACTIONS,
        "Invalid event identity",
    )
    row = next((i for i in doc["items"] if i["id"] == event["item"]), None)
    need(row and row["revision"] == event["revision"], "Unknown revision")
    need(
        type(event["created"]) in (int, float) and 0 <= event["created"] < 1e12,
        "Invalid creation time",
    )
    need(
        isinstance(event["text"], str)
        and 0 < len(event["text"].strip()) <= 64000
        and isinstance(event["anchor"], dict)
        and all(isinstance(x, str) for x in event["anchor"].values()),
        "Invalid feedback",
    )
    anchor = event["anchor"]
    if "proposedAccess" in anchor:
        permission = row.get("reviewAccess", {})
        need(
            event["action"] == "note"
            and not permission.get("fixed", True)
            and anchor["proposedAccess"] in ACCESS
            and anchor["proposedAccess"] != permission["access"]
            and anchor.get("accessAsset") == permission["asset"]
            and anchor.get("accessPrevious") == permission["previous"],
            "Invalid review access proposal",
        )
    if event["action"] == "decision" and "decisionMode" in row:
        mode = row["decisionMode"]
        choice = anchor.get("decision")
        approval = "Approve for draft" if mode == "draft-v1" else "Approve this stage"
        need(
            anchor.get("reviewed") == mode
            and (
                choice in ("pass", "notes", "rework", "uncertain")
                or (choice == "check" and mode == "draft-v1")
            )
            and (
                (set(anchor) == {"reviewed", "decision"} and event["text"] == approval)
                if choice == "pass"
                else anchor.get("note") == event["text"]
            )
            and (
                ("block" not in anchor and "quote" not in anchor)
                or any(
                    b["id"] == anchor.get("block") and b["text"] == anchor.get("quote")
                    for b in row["blocks"]
                )
            ),
            "Confirm the scope, note and original passage",
        )
    elif event["action"] == "decision" and row.get("questions"):
        need(
            anchor.get("decision") in ("pass", "rework", "uncertain")
            and all(
                anchor.get("answer." + q["id"], "").strip() for q in row["questions"]
            ),
            "Incomplete decision",
        )
        if anchor["decision"] == "rework":
            ids = [b["id"] for b in row["blocks"]]
            need(
                anchor.get("setup") in ids
                and anchor.get("block") in ids
                and ids.index(anchor["setup"]) <= ids.index(anchor["block"])
                and anchor.get("suggestion", "").strip(),
                "Missing correction or earlier setup",
            )
    if "block" in anchor:
        need(any(b["id"] == anchor["block"] for b in row["blocks"]), "Unknown passage")
    if "file" in anchor:
        need(any(m["file"] == anchor["file"] for m in row["media"]), "Unknown media")
    need(
        len(event["attachments"]) <= 8
        and all(re.fullmatch(BLOB, n) for n in event["attachments"]),
        "Unsafe attachment",
    )
    if event.get("parent") is not None:
        need(code(event["parent"]) and event["parent"] != event["id"], "Invalid reply")
    return row


def ingest(root, inbox, *, excluded=None):
    need(inbox != root and root not in inbox.parents, "Keep the inbox separate")
    doc = load(root)
    inbox = inbox / doc["id"]
    need(not inbox.is_symlink(), "Linked inbox")
    if excluded is None:
        excluded = withdrawal_history(root, doc)
    pending = sorted(root.glob("event-*.json"))
    accepted = {}
    # A prior transport could stage an offline return after an explicit
    # retirement. Retain its bytes and any dependent replies without a receipt.
    retired = set(doc.get("retiredItemsV1", []))
    withheld = set()
    for path in pending:
        event = read(path)
        if event.get("item") in retired or excluded.intersection(event.get("attachments", [])):
            need(code(event["id"]) and path.name == "event-" + event["id"] + ".json",
                 "Mismatched retired event")
            withheld.add(event["id"])
            continue
        event_check(event, doc)
        need(path.name == "event-" + event["id"] + ".json", "Mismatched event ID")
        accepted[event["id"]] = (path, event)
    done = set()
    while accepted:
        ready = [
            i
            for i, (_, e) in accepted.items()
            if not e.get("parent") or e["parent"] in done or e["parent"] in withheld
        ]
        need(ready, "Missing parent or cycle. Retry after sync.")
        for ident in ready:
            path, e = accepted.pop(ident)
            if e.get("parent") in withheld:
                withheld.add(ident)
                continue
            if e.get("parent"):
                prev = read(inbox / ("event-" + e["parent"] + ".json"))
                rows = {r["id"]: r["subject"] for r in doc["items"]}
                need(rows[prev["item"]] == rows[e["item"]], "Reply crosses subjects")
            for blob in e["attachments"]:
                need(digest(root / blob) == Path(blob).stem, "Incomplete attachment")
                if not (inbox / blob).exists():
                    put(inbox / blob, root / blob)
                need(
                    digest(inbox / blob) == Path(blob).stem,
                    "Corrupted received attachment",
                )
            raw = path.read_bytes()
            need(json.loads(raw) == e, "Changed feedback during transfer")
            put(inbox / path.name, raw)
            put(
                root / ("receipt-" + ident + ".json"),
                encode(dict(event=ident, sha256=hashlib.sha256(raw).hexdigest())),
            )
            done.add(ident)
    report(inbox, doc, done)
    return len(done)


def episode_editions(doc, latest):
    """Match current, browsable mobile items. A new component invalidates the old request."""
    states = {w["item"]: w["state"] for w in doc.get("work", [])}
    withdrawn = set(doc.get("withdrawnMediaV1", []))
    groups = {}
    for row in doc["items"]:
        uid = row["id"]
        if not row["episode"] or uid in withdrawn or row["revision"] != latest[row["subject"]]["revision"]:
            continue
        state = states.get(uid, "history")
        if "work" in doc and state == "history":
            continue
        if (row["kind"] == "audio" and row["blocks"] and row["blocks"][0]["id"] == "scriptReadV1"
                and state not in ("action", "waiting")):
            continue
        scope = row["show"], row["season"], row["episode"]
        groups.setdefault(scope, {})[uid] = str(row["revision"])
    result = {}
    for members in groups.values():
        payload = "|".join(sorted(uid + ":" + rev for uid, rev in members.items()))
        bases = sorted(v for uid in members
                       if (v := doc.get("episodePhasesV1", {}).get(uid, {}).get("basis")))
        edition = hashlib.sha256("|".join([payload, *bases]).encode()).hexdigest()
        result.update(dict.fromkeys(members, edition))
    return result


def episode_change(event, edition):
    """Project a request for triage only. Never execute directions or grant an order."""
    a = event["anchor"]
    labels = {"cast": "Recast characters", "script": "Adjust script", "scene": "Re-render a scene"}
    kind = a.get("episodeRedo")
    if (event["action"] != "reopen" or kind not in labels or event.get("parent") or event["attachments"]
            or set(a) != {"episodeRedo", "targets", "direction", "edition"}
            or not edition or a["edition"] != edition or len(a["targets"]) > 100000):
        return
    try:
        targets = json.loads(a["targets"])
        note = a["direction"]
        if (not isinstance(targets, list) or len(targets) > 64
                or any(not isinstance(t, str) or not t.strip() or len(t.encode()) > (4000 if kind == "script" else 200)
                       or any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in t) for t in targets)
                or len(set(targets)) != len(targets) or len(note.encode()) > 4000
                or (kind == "cast" and not targets) or (kind == "scene" and len(targets) != 1)
                or (kind == "script" and (len(targets) > 1 or not note.strip() or (targets and (len(note.splitlines()) != 1 or note == targets[0]))))
                or event["text"] != "\n".join(filter(None, [labels[kind], *targets, note]))):
            return
    except (ValueError, RecursionError):
        return
    return dict(phase=kind, targets=targets, direction=note, edition=edition)


def report(inbox, doc, ids):
    """A rebuildable private work list, never an approval record."""
    rows = {r["id"]: r for r in doc["items"]}
    latest = {}
    affected = set()
    for row in rows.values():
        if latest.get(row["subject"], {}).get("revision", 0) < row["revision"]:
            latest[row["subject"]] = row
    for row in rows.values():
        if any(
            ref in affected or latest[rows[ref]["subject"]]["id"] != ref
            for ref in row["refs"]
        ):
            affected.add(row["id"])
    events = [read(inbox / ("event-" + i + ".json")) for i in ids]
    parents = {e.get("parent") for e in events}
    editions = episode_editions(doc, latest)
    cards = []
    queue = []
    for e in sorted(events, key=lambda e: (e.get("created", 0), e["id"]), reverse=True):
        row = rows[e["item"]]
        new = latest[row["subject"]]
        anchor = e["anchor"]
        line = next((b for b in new["blocks"] if b["id"] == anchor.get("block")), None)
        changed = row != new and (line is None or line["text"] != anchor.get("quote"))
        leaf = e["id"] not in parents
        queue.append(
            dict(
                event=e["id"],
                item=row["id"],
                current=new["id"],
                status=e["action"],
                leaf=leaf,
                recheck=changed,
                attachments=e["attachments"],
            )
        )
        esc = html.escape
        label = f"{row['title']} · R{row['revision']} · {e['action']}"
        if e["action"] == "decision" and "decisionMode" in row:
            label += " · " + anchor["decision"]
            queue[-1]["decision"] = anchor["decision"]
        if "episodeRedo" in anchor and e["action"] == "reopen":
            change = episode_change(e, editions.get(row["id"]))
            if not change or row["id"] in affected:
                queue[-1]["recheck"] = changed = True
            elif leaf and not changed:
                queue[-1]["changeRequest"] = dict(change, show=row["show"], season=row["season"],
                                                   episode=row["episode"], revision=row["revision"])
                label += " · Episode change requested · Check scope before starting"
        if "proposedAccess" in anchor:
            label += " · Proposed AI review " + anchor["proposedAccess"]
        if changed:
            label += " · Recheck the original anchor"
        refs = " ".join(
            f'<a href="{a}" download>Attachment {n + 1}</a>'
            for n, a in enumerate(e["attachments"])
        )
        cards.append(
            f"<article><b>{esc(label)}</b><p>{esc(e['text'])}</p>"
            f"<p>{esc(anchor.get('suggestion', ''))}</p>{refs} "
            f'<a href="event-{e["id"]}.json">Details</a></article>'
        )
    body = (
        '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">'
        "<title>Review inbox</title><style>body{background:#10151c;color:#edf4f6;max-width:48rem;"
        "margin:auto;padding:2rem;font:17px system-ui}article{background:#1a222c;padding:1rem;"
        "border-radius:1rem;margin:1rem 0}b,a{color:#60d2e0}p{white-space:pre-wrap}</style>"
        f"<h1>{html.escape(doc['title'])}</h1><p>{len(ids)} events · {len(affected)} items use superseded inputs</p>"
        + "".join(cards)
    )
    for name, content in [
        ("queue.json", encode(dict(events=queue, recheck=sorted(affected)))),
        ("index.html", body.encode()),
    ]:
        target = inbox / name
        if not target.exists() or target.is_symlink() or target.read_bytes() != content:
            put(target, content, replace=True)


def reply(root, parent, item, action, text, author):
    doc = load(root)
    row = next(r for r in doc["items"] if r["id"] == item)
    need(code(parent), "Invalid parent")
    original = read(root / ("event-" + parent + ".json"))
    need(
        any(
            r["id"] == original["item"] and r["subject"] == row["subject"]
            for r in doc["items"]
        ),
        "Different subject",
    )
    event = dict(
        version=1,
        library=doc["id"],
        id=str(uuid.uuid4()),
        parent=parent,
        item=item,
        revision=row["revision"],
        action=action,
        text=text,
        author=author,
        anchor={},
        attachments=[],
        created=time.time(),
    )
    event_check(event, doc)
    put(root / ("event-" + event["id"] + ".json"), encode(event))
    return event["id"]


def demo(folder):
    sample = dict(
        id="example",
        title="Review desk",
        items=[
            dict(
                id="words-1",
                subject="words",
                revision=1,
                title="Reading",
                kind="story",
                show="Sample",
                season="Season 1",
                episode="01",
                blocks=[
                    dict(id="L1", text="The bell rang."),
                    dict(id="L2", text="We turned around."),
                ],
            ),
            dict(
                id="words-2",
                subject="words",
                revision=2,
                title="Reading",
                kind="story",
                show="Sample",
                season="Season 1",
                episode="01",
                blocks=[
                    dict(id="L1", text="The harbor bell rang."),
                    dict(id="L2", text="We turned around."),
                ],
            ),
            dict(
                id="blocking",
                title="Stage directions",
                kind="direction",
                show="Sample",
                season="Season 1",
                episode="01",
                blocks=[dict(id="B1", text="Hold the wide view until the turn.")],
            ),
        ],
    )
    put(folder / "example.json", encode(sample))
    publish(folder / "Exchange", folder / "example.json")


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser()
    sub = cli.add_subparsers(dest="command", required=True)
    for cmd in ("demo", "publish", "receive", "respond", "check"):
        p = sub.add_parser(cmd)
        p.add_argument("root", type=private)
        if cmd == "publish":
            p.add_argument("spec", type=private)
        if cmd == "receive":
            p.add_argument("inbox", type=private)
            p.add_argument("--watch", action="store_true")
        if cmd == "respond":
            for k in ["parent", "item", "action", "text", "author"]:
                p.add_argument(k)
    a = cli.parse_args()
    if a.command == "demo":
        demo(a.root)
    elif a.command == "publish":
        print(len(publish(a.root, a.spec)["items"]), "requests")
    elif a.command == "respond":
        print(reply(a.root, a.parent, a.item, a.action, a.text, a.author))
    elif a.command == "receive":
        while True:
            try:
                print(ingest(a.root, a.inbox), "verified events", flush=True)
            except (ValueError, OSError, KeyError, TypeError) as exc:
                if not a.watch:
                    raise
                print(
                    "Pending invalid or incomplete delivery",
                    type(exc).__name__,
                    flush=True,
                )
            if not a.watch:
                break
            time.sleep(15)
    else:
        doc = load(a.root)
        for row in doc["items"]:
            for m in row["media"]:
                need(
                    digest(a.root / m["file"]) == Path(m["file"]).stem, "Changed source"
                )
        print("Verified", len(doc["items"]), "requests")


if __name__ == "__main__":
    main()
