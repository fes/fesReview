"""Static tripwire for redistributable files. Never echo matching material."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
PUBLIC = {
    "accounts.google.com",
    "oauth2.googleapis.com",
    "www.googleapis.com",
    "developer.apple.com",
    "support.apple.com",
    "www.apple.com",
    "github.com",
    "support.google.com",
    "www.peakstep.com",
}
RULES = {
    "personal path": rb"/(?:Users|Volumes|home)/[^/\s]+/",
    "credential": rb"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----|(?:gh[pousr]_|github_pat_|AIza|ya29\.|sk-[a-z]-)[A-Za-z0-9_-]{18,}|(?:token|secret|password|api[_-]?key)\s*[:=]\s*['\"][^'\"]{10,}",
    "embedded project": rb"(?:project|production|episode)\.id\s*==\s*\"[^\"]{5,}",
    "private key path": rb"[\w-]+\.(?:p8|pem|p12|mobileprovision)\b",
}


def graph():
    data = json.loads((ROOT / "docs/production/environment.json").read_text())
    seen = set()
    for gate, parents, expected in data["gates"]:
        if not gate or gate in seen or not set(parents) <= seen or not expected:
            raise ValueError("Invalid gate ordering")
        seen.add(gate)
    if (
        not {
            "isolation",
            "contract",
            "library",
            "feedback",
            "script",
            "assets",
            "motion",
            "spatial",
            "projection",
            "transport",
            "integration",
            "comprehension",
            "release",
        }
        <= seen
    ):
        raise ValueError("Missing gate")
    if [g[:2] for g in data["gates"][-2:]] != [
        ["comprehension", ["integration"]], ["release", ["comprehension"]]
    ]:
        raise ValueError("Review prerequisites changed")
    for source, dest, label in data["flows"]:
        if (
            source not in data["zones"]
            or dest not in data["zones"]
            or dest == "source"
            or (dest == "release" and source != "source")
            or not label
        ):
            raise ValueError("Invalid zone boundary")
    print("Graph", " → ".join(row[0] for row in data["gates"]))


def findings(name, data, terms):
    if name.endswith(
        (
            ".mov",
            ".mp4",
            ".wav",
            ".glb",
            ".usdz",
            ".zip",
            ".ipa",
            ".log",
            ".env",
            ".fesrev",
            ".jpeg",
            ".jpg",
        )
    ):
        yield "private or unreviewed asset"
    if (
        name.endswith(".png")
        and name != "ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
    ):
        yield "unreviewed bitmap"
    for label, pattern in RULES.items():
        if re.search(pattern, data, re.I):
            yield label
    for url in re.findall(rb"https?://([^\s\]\[()\"'<>]+)", data):
        host = url.split(b"/")[0].decode("ascii", "ignore")
        if host not in PUBLIC or (
            host == "github.com"
            and not url.startswith(
                (
                    b"github.com/fes/fesReview",
                    b"github.com/fes/fesTerm/",
                    b"github.com/weichsel/ZIPFoundation",
                    b"github.com/rust-lang/crates.io-index",
                )
            )
        ):
            yield "unreviewed destination"
    if any(t in data.lower() or t in name.lower().encode() for t in terms):
        yield "private marker"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--deny", type=Path, help="Private file of literal markers outside the tree"
    )
    ap.add_argument(
        "--tree", type=Path, help="Scan an unpacked clean export without Git"
    )
    args = ap.parse_args()
    graph()
    root = (args.tree or ROOT).resolve()
    terms = []
    if args.deny:
        if any(p in args.deny.resolve().parents for p in (root, ROOT)):
            sys.exit("Use an external marker file")
        terms = [
            v.strip().lower() for v in args.deny.read_bytes().splitlines() if v.strip()
        ]
        if not terms:
            sys.exit("Empty marker file")
    if args.tree or not (ROOT / ".git").exists():
        files = [p for p in root.rglob("*") if p.is_symlink() or not p.is_dir()]
    else:
        files = [
            ROOT / n.decode()
            for n in subprocess.check_output(
                ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                cwd=ROOT,
            ).split(b"\0")
            if n
        ]
    problems = 0
    for i, p in enumerate(sorted(files)):
        name = p.relative_to(root).as_posix()
        if (
            p.is_symlink()
            or not p.is_file()
            or root not in p.resolve().parents
            or p.stat().st_size > 8000000
        ):
            errors = ["unsupported file"]
        else:
            errors = list(set(findings(name, p.read_bytes(), terms)))
        if errors:
            print("File", i + 1, "blocked", ", ".join(sorted(errors)))
            problems += 1
    print(
        len(files),
        "checked,",
        problems,
        "blocked. History and release artifacts require independent review.",
    )
    return bool(problems)


if __name__ == "__main__":
    sys.exit(main())
