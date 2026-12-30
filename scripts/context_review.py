"""Offline task-comprehension gates. All observations stay outside the checkout."""
import argparse
import csv
import context_copy
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DOC = ROOT / "docs/production"
CATALOG = DOC / "journeys.tsv"
SURFACES = DOC / "context-surfaces.json"
RISKS = {"basic": (), "access": ("authority",), "decision": ("authority",),
         "blind": ("isolation", "authority"), "spend": ("authority", "cost")}
FIELDS = "id gate surface anchor risk start intent success setback safe_result".split()
QUESTIONS = {
    "runtime": "Run the actual task, verify its effect on reopen and record any side effects.",
    "orientation": "As a first-time user, describe the screen, predict your first action and follow the task without hints. Explain the outcome. Stop when unsure.",
    "consequence": "What changed? What is still pending? Who acts next? Identify the visible evidence.",
    "recovery": "Reopen after interruption. Check empty filters and completed drafts for a reachable next action or a clear owner and stopping point.",
    "accessibility": "Use assistive navigation and large text. Verify names, focus, order and reachable recovery.",
    "simplicity": "Find the shortest safe path. Count visible words, competing actions, steps and required field entries. Leave discretionary fields blank. Justify every required input. Cut repetition while preserving scope, consequences, recovery and expert controls.",
    "expert": "Repeat the task at volume. Verify shortcuts, batch scope, undo and optional controls including custom limits.",
    "authority": "Try the wrong role and stale scope. Verify a safe alternative and no unintended effect.",
    "cost": "Compare a one-time grant with a limit. Simulate a lost reply. Never spend real funds.",
    "isolation": "Try to reveal prior answers using Back, assistive focus, relaunch and a second device.",
    "verification": "Independently compare the AI walkthrough and specialist findings with the synthetic runtime trace. Check the effect and setback.",
}
AI = set(QUESTIONS) - {"runtime"}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def fingerprint(obj):
    return digest(json.dumps(obj, sort_keys=True, separators=(",", ":")).encode())


def source(row):
    name = row["surface"]
    return name if "/" in name else "ios/App/" + name + ".swift"


def surfaces(root=ROOT):
    # Exact source edits require a deliberate inventory comparison, even when
    # a button is constructed dynamically or the change is in a model.
    result = {}
    for folder, suffixes in (("ios", (".swift", ".plist", ".entitlements", ".xcconfig", ".pbxproj", ".strings", ".xcstrings", ".stringsdict", ".storyboard", ".xib")),
                             ("src", (".rs",)), ("native", (".swift", ".m", ".plist")),
                             ("studio", (".py",))):
        for path in (root / folder).rglob("*"):
            if path.suffix not in suffixes or path.name.startswith("test_") or path.stem.endswith("Checks"):
                continue
            if path.resolve() != path or not path.is_file():
                raise ValueError("Expected regular source")
            result[path.relative_to(root).as_posix()] = digest(path.read_bytes())
    inventory = "docs/production/journeys.tsv"
    result[inventory] = digest((root / inventory).read_bytes())
    return result


def check_index(current, reviewed):
    changed = sorted(k for k in set(current) | set(reviewed) if current.get(k) != reviewed.get(k))
    if changed:
        raise ValueError("Review journey coverage for changed surfaces: " + ", ".join(changed))


def graph(risk):
    reviewers = ["orientation", "consequence", "recovery", "accessibility", "simplicity", "expert", *RISKS[risk]]
    return {"runtime": [], **{role: ["runtime"] for role in reviewers},
            "verification": reviewers}


def diagram(risk):
    lines = ["flowchart TD", "  change[Change or failed review] --> runtime"]
    for role, parents in graph(risk).items():
        kind = "AI" if role in AI else "Harness"
        lines.append(f'  {role}["{kind} · {role}"]')
        for parent in parents:
            lines.append(f"  {parent} --> {role}")
        lines.append(f"  {role} -. fail .-> repair")
    lines.extend(["  repair[Keep evidence and fix first cause] --> change",
                  "  verification --> ready[Ready for automated release checks]"])
    return "\n".join(lines)


def catalog():
    edges = json.loads((DOC / "environment.json").read_text())["gates"]
    gates = [g[0] for g in edges]
    if [g[:2] for g in edges[-2:]] != [["comprehension", ["integration"]], ["release", ["comprehension"]]]:
        raise ValueError("Invalid review prerequisites")
    if gates[-2:] != ["comprehension", "release"]:
        raise ValueError("Missing comprehension gate")
    result = {}
    with CATALOG.open(encoding="utf-8") as f:
        reader = csv.DictReader(f, delimiter="|")
        if reader.fieldnames != FIELDS:
            raise ValueError("Unexpected journey columns")
        for row in reader:
            if set(row) != set(FIELDS) or not all(v and v.strip() for v in row.values()):
                raise ValueError("Incomplete journey at line " + str(reader.line_num))
            key = row["id"]
            if (not re.fullmatch("[a-z][a-z0-9-]*", key) or key in result
                    or row["risk"] not in RISKS or row["gate"] not in gates[:-3]):
                raise ValueError("Invalid journey " + key)
            path = ROOT / source(row)
            if source(row) not in REVIEWED or row["anchor"] not in path.read_text():
                raise ValueError("Check entry point for " + key)
            result[key] = row
    if not set(gates[1:-3]) <= {r["gate"] for r in result.values()}:
        raise ValueError("Missing functional area")
    return result


def platforms(row):
    if source(row).startswith("ios/"):
        return ["phone", "tablet"]
    return ["mac"] if source(row).startswith("src/") else ["operator"]


def plan(base, candidate):
    if not base or not candidate:
        raise ValueError("Supply the base and candidate")
    check_index(surfaces(), REVIEWED)
    rows = catalog()
    scope = fingerprint([base, candidate, REVIEWED, rows,
                         digest(Path(__file__).read_bytes()), digest(Path(context_copy.__file__).read_bytes()), digest((DOC / "environment.json").read_bytes())])
    return {k + "." + platform: dict(binding=fingerprint([scope, k, platform]),
                platform=platform, task=r, loops=graph(r["risk"]))
            for k, r in rows.items() for platform in platforms(r)}


def affected(cases, paths):
    """Development queue only. Never substitute this for the release matrix."""
    if not paths:
        return cases
    gates = {"feedback", "contract", "transport"}
    # Explicitly narrow self-contained views only. Shared models, unknown
    # sources, removals and mixed changes conservatively trigger the full plan.
    isolated = {
        "ios/App/CastingView.swift":{"assets"},
        "ios/App/DeskCategories.swift":{"library","feedback"},
        "studio/drive.py":{"transport"},
        "studio/folder_sync.py":{"transport"},
    }
    companions = {"studio/test_drive.py":"studio/drive.py",
                  "studio/test_folder_sync.py":"studio/folder_sync.py"}
    for path in paths:
        if companions.get(path) in paths:
            continue
        if path not in isolated or path not in REVIEWED:
            return cases
        gates.update(isolated[path])
    return {k:c for k,c in cases.items() if c["task"]["gate"] in gates
            or source(c["task"]) in paths or c["task"]["risk"] in ("access","spend","blind")}


def packet(case, role):
    # Keep the scorer's oracle, code anchors, earlier submissions and remedies out.
    task = case["task"]
    data = dict(platform=case["platform"], goal=task["intent"], prompt=QUESTIONS[role])
    if role in {"runtime", "verification"}:
        data["rubric"] = {k: task[k] for k in ("start", "success", "setback", "safe_result")}
    if role in ("recovery", "authority", "cost", "isolation"):
        data["change"] = task["setback"]
    return data


def evidence_hash(folder, record):
    name = record.get("artifact")
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9_-]+[.][A-Za-z0-9]+", name):
        return None
    path = folder / name
    if path.is_symlink() or not path.is_file() or not path.stat().st_size:
        return None
    return digest(path.read_bytes())


# Only the ordinary route is measured here. Confirmations still count as steps.
NO_ENTRY = {"resume-takes", "default-approval", "diagnostic-result"}


def simple_trace(rec, journey=None):
    # Count the actual starting viewport and route, not source lines.
    names = {"words", "actions", "steps", "fields"}
    def valid(counts):
        return (isinstance(counts, dict) and counts.keys() == names
                and all(type(v) is int and v >= 0 for v in counts.values()))
    before, after = rec.get("before"), rec.get("after")
    if not valid(after) or not isinstance(rec.get("decision"), str) or not rec["decision"].strip():
        return False
    # Even a new task needs a measured comparison with its simpler prototype.
    if not valid(before) or not before["steps"] or not after["steps"]:
        return False
    required = rec.get("required_inputs", [])
    if (not isinstance(required, list) or len(required) != after["fields"]
            or any(not isinstance(v, str) or len(v.split()) < 3 for v in required)
            or any(c["fields"] > c["steps"] for c in (before, after))
            or (journey in NO_ENTRY and after["fields"])):
        return False
    increases = {k for k in names if after[k] > before[k]}
    reasons = rec.get("reasons", {})
    return (isinstance(reasons, dict) and reasons.keys() == increases
            and all(isinstance(v, str) and len(v.strip().split()) >= 3 for v in reasons.values()))


def reconcile(case, records, folder):
    """Fail closed. Hashes bind the observation and its parents, not a person's identity."""
    states, receipts, used, artifacts = {}, {}, set(), set()
    for role, parents in case["loops"].items():
        rec = records.get(role)
        if any(states.get(p) != "passed" for p in parents):
            states[role] = "blocked"
            continue
        if not rec:
            states[role] = "untested"
            continue
        if not isinstance(rec, dict):
            states[role] = "invalid"
            continue
        expected = {p: receipts[p] for p in parents}
        if rec.get("binding") != case["binding"] or rec.get("parents") != expected:
            states[role] = "stale"
            continue
        if rec.get("result") != "passed" or rec.get("findings") != []:
            states[role] = "failed"
            continue
        kind = "ai" if role in AI else "automation"
        sha = evidence_hash(folder, rec)
        who = rec.get("reviewer")
        if isinstance(who, str):
            who = who.strip().casefold()
        if (not sha or sha != rec.get("sha256") or sha in artifacts
                or not isinstance(who, str) or not who.strip() or who in used
                or rec.get("kind") != kind or rec.get("role") != role
                or not isinstance(rec.get("observed"), str) or not rec["observed"].strip()
                or fingerprint(rec.get("checks")) != fingerprint(expected_checks(role))):
            states[role] = "invalid"
            continue
        if role == "orientation" and (rec.get("unbriefed") is not True or type(rec.get("hints")) is not int or rec["hints"] != 0
                                 or not all(isinstance(rec.get(k), str) and rec[k].strip()
                                            for k in ("first_action", "prediction", "explanation"))):
            states[role] = "invalid"
            continue
        if role == "simplicity" and not simple_trace(rec, case.get("task", {}).get("id")):
            states[role] = "invalid"
            continue
        if role == "runtime" and rec.get("synthetic") is not True:
            states[role] = "invalid"
            continue
        states[role] = "passed"
        receipts[role] = fingerprint(rec)
        used.add(who)
        artifacts.add(sha)
    return states, receipts


def expected_checks(role):
    labels = {
        "runtime": "entry effect reopen no_extra_effect",
        "orientation": "purpose first_action prediction unaided safe_conclusion correct_explanation",
        "consequence": "effect scope next_owner",
        "accessibility": "focus names size alternative_input",
        "simplicity": "plain_words one_clear_next_step discretionary_inputs_skippable no_redundancy warnings_preserved power_preserved",
        "expert": "repeat precision reversible optional_controls_reachable",
        "recovery": "interruption preservation next_action_or_owner safe_exit",
        "authority": "denied stale alternative",
        "cost": "scope amount replay",
        "isolation": "clean_entry private_resume private_exit",
        "verification": "trace_matches_effect setback_retested no_open_findings",
    }
    return {k: True for k in labels[role].split()}


def report(base, candidate, folder, cases=None):
    cases = cases or plan(base, candidate)
    results, artifacts = {}, set()
    for key, case in cases.items():
        path = folder / (key + ".json")
        if path.is_symlink():
            raise ValueError("Use regular observation files")
        records = json.loads(path.read_text()) if path.is_file() else {}
        if not isinstance(records, dict) or not records.keys() <= case["loops"].keys():
            raise ValueError("Unexpected evidence for " + key)
        states, receipts = reconcile(case, records, folder)
        for role in receipts:
            rec = records[role]
            sha = rec["sha256"]
            if sha in artifacts:
                raise ValueError("Reused evidence across cases at " + key)
            artifacts.add(sha)
        results[key] = dict(states=states, receipts=receipts, binding=case["binding"])
    return results


def queue(results):
    # Never issue a handoff on an error. The coordinator must repair it first.
    return {key: dict(ready=[r for r, state in result["states"].items() if state == "untested"],
                      repair=[r for r, state in result["states"].items()
                              if state in {"failed", "stale", "invalid"}])
            for key, result in results.items() if result["states"]["verification"] != "passed"}


def external(folder):
    folder = folder.resolve()
    if folder == ROOT or ROOT in folder.parents or not folder.is_dir():
        raise ValueError("Use an existing private run folder outside the checkout")
    return folder


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["inventory", "check", "plan", "focus", "changes", "diagram", "queue", "packet", "report"])
    parser.add_argument("--candidate")
    parser.add_argument("--base")
    parser.add_argument("--case")
    parser.add_argument("--role", choices=sorted(QUESTIONS))
    parser.add_argument("--folder", type=Path)
    args = parser.parse_args()
    if args.command == "inventory":
        print(json.dumps(surfaces(), indent=2, sort_keys=True))
        return 0
    if args.command == "check":
        check_index(surfaces(), REVIEWED)
        rows = catalog()
        print(len(rows), "journeys,", sum(len(platforms(r)) for r in rows.values()),
              "platform cases. Coverage check only.")
        return 0
    if args.command == "focus":
        import subprocess
        def commit(name):
            if name:
                ref = subprocess.run(["git","rev-parse","--verify","--quiet","--end-of-options",name+"^{commit}"],
                                     cwd=ROOT,text=True,capture_output=True)
                if not ref.returncode and re.fullmatch("[a-f0-9]{40}|[a-f0-9]{64}",ref.stdout.strip()):
                    return ref.stdout.strip()
            parser.error("Supply valid Git base and candidate commits")
        args.base, args.candidate = commit(args.base), commit(args.candidate)
    cases = plan(args.base, args.candidate)
    if args.command == "focus":
        import subprocess
        changed = subprocess.check_output(["git","diff","--name-only","--no-renames","-z",
                                           args.base,args.candidate,"--"],cwd=ROOT).decode().split("\0")
        paths = set(filter(None,changed)) - {"docs/production/context-surfaces.json"}
        print(json.dumps(affected(cases,paths),indent=2))
        return 0
    if args.command == "changes":
        print(json.dumps(context_copy.changes(args.base, cases), indent=2))
        return 0
    if args.command == "plan":
        print(json.dumps(cases, indent=2))
        return 0
    if args.command == "diagram":
        if args.case not in cases:
            parser.error("Select a case")
        print(diagram(cases[args.case]["task"]["risk"]))
        return 0
    if not args.folder:
        parser.error("Supply --folder")
    folder = external(args.folder)
    results = report(args.base, args.candidate, folder, cases)
    if args.command == "queue":
        print(json.dumps(queue(results), indent=2))
        return 0
    if args.command == "report":
        print("context_digest", fingerprint(results), file=sys.stderr)
        print(json.dumps(results, indent=2))
        return int(any(r["states"]["verification"] != "passed" for r in results.values()))
    if args.case not in cases or args.role not in cases[args.case]["loops"]:
        parser.error("Select an applicable case and role")
    if results[args.case]["states"][args.role] == "blocked":
        parser.error("Missing, failed or stale prerequisite. No packet issued.")
    print(json.dumps(packet(cases[args.case], args.role), indent=2))
    return 0


REVIEWED = json.loads(SURFACES.read_text()) if SURFACES.exists() and SURFACES.stat().st_size else {}
if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError) as error:
        sys.exit(str(error))
