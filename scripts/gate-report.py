"""Read-only evidence reconciliation. Never grants publication authority."""

import hashlib
import json
from pathlib import Path
import argparse
import sys

import context_review

repo = Path(__file__).resolve().parents[1]


def status(graph, candidate, evidence, folder):
    results = {}
    for key, parents, requirement in graph["gates"]:
        blocked = [name for name in parents if results.get(name) != "passed"]
        row = evidence.get(key, {})
        result = "untested"
        if row:
            if row.get("candidate") != candidate:
                result = "stale"
            elif row.get("result") != "passed":
                result = "failed" if row.get("result") == "failed" else "partial"
            elif row.get("tests") and row.get("reviewer") and row.get("artifacts"):
                result = "passed"
                for name, sha in row["artifacts"].items():
                    path = folder / name
                    if (
                        not path.is_file()
                        or path.is_symlink()
                        or folder not in path.resolve().parents
                        or hashlib.sha256(path.read_bytes()).hexdigest() != sha
                    ):
                        result = "stale"
                        break
        if key in {"comprehension", "release"} and result == "passed" and not blocked:
            if row.get("parent_digest") != context_review.fingerprint(evidence[parents[0]]):
                result = "stale"
        if key == "comprehension" and result == "passed":
            # A generic "passed" artifact cannot attest to a successful novice task.
            try:
                observations = context_review.report(
                    row.get("base"), candidate, context_review.external(folder)
                )
                if any(r["states"]["verification"] != "passed" for r in observations.values()):
                    result = "partial"
                elif row.get("context_digest") != context_review.fingerprint(observations):
                    result = "stale"
            except (ValueError, OSError):
                result = "stale"
        results[key] = result if not blocked else "blocked"
        print(
            key,
            results[key],
            " ".join(blocked),
            ("(" + result + " locally)") if blocked else "",
        )
    return results


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("candidate")
    cli.add_argument("evidence", type=Path)
    a = cli.parse_args()
    path = a.evidence.resolve()
    if repo in path.parents:
        sys.exit("Use a private evidence directory")
    graph = json.loads((repo / "docs/production/environment.json").read_text())
    states = status(graph, a.candidate, json.loads(path.read_text()), path.parent)
    sys.exit(0 if states["release"] == "passed" else 1)
