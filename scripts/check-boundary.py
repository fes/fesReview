"""Static tripwire for redistributable files. Never echo matching material."""

import argparse
import hashlib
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
# The icon crops and preview sheets are reviewed as exact file contents.
KEYPAD = "assets/mx-keypad-icons/"
KEYPAD_IMAGES = {
    "previews/back-1s.svg.png": "a2145ab40fd5449f377f007b0b3216b323e5bdbd2e2664dbc29c2e2d87918663",
    "previews/contact-sheet.png": "c28326168bb313073dcf0bb5f7863e052beee2c936c14ab0d64f863f03b7e9e2",
    "previews/dictate.svg.png": "dcbc36611d797db8cc4a2a1739a90e4f283ad0026fda273a17da2f740ba43f47",
    "previews/first-frame.svg.png": "3f3ea9bcce75f0876e4d09ac07fcf855b2ffa9efa50b3910edcc08307f0d3bc8",
    "previews/forward-1s.svg.png": "7aef8b75eb1790f644664981b03203fb01fd2c33308ea2c22f5904e59aafb61a",
    "previews/last-frame.svg.png": "1179e0d390406cf93a20cfc78ddb45fd690d59b2e86ce6a3c606b8f2b009cfcb",
    "previews/play-pause.svg.png": "19f2769bf0534a38e3e119966e538104da47359fb22e414822c8d8261570c04b",
    "previews/screenshot.svg.png": "73b33585f6a355ec81d85049709a1ec572c80fd93b21c609d1d8b3bc5a0b5ff5",
    "previews/your-reference-contact-sheet.png": "5576613992b038083b7b9ab4d4da8d128bc7ee46466af93e63be7ebe412a62ad",
    "previews/your-reference-crop-bounds.png": "27bab0fef25118b2e7a308ddc47569ecd25255ea246c054ebca786b2ab6b4bbd",
    "previews/your-reference-crop-overlay.png": "30510739202a85abc80b47f5a15dd47b596a571a0c51eac38f5049866f2b3076",
    "reference/back-1s.png": "671ff3fc75d68298b0810f780d8c0fe9ca87d625e410b9ecf776e50b9a6dd637",
    "reference/dictate.png": "5051084431dc9c92fe69f34bba56b8791afb03a3ee356a96d5b74a871985b12c",
    "reference/first-frame.png": "c9447e7996f51cd4a42457b9efa442096cad2636aea2e93845d9d9f0ff55073b",
    "reference/forward-1s.png": "d65700af7628731190aa0fe7bd45598743446312ff36d80f8f8945e80824f8af",
    "reference/last-frame.png": "58dbcb5e0f1a3f46e0f1a439b87e29d3bdb88998b3826f90e27405dbfde11c8c",
    "reference/play-pause.png": "ae2b9c8a36cbad23710ed38f9460b2afbd2a5c783bd25c16f9a721c24d2134a0",
    "reference/screenshot.png": "d52418993fe11010e3472208de5f5af5aef9c614228016ba5e84d3d5f54ca66c",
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
        if not name.startswith(KEYPAD) or KEYPAD_IMAGES.get(
            name[len(KEYPAD):]
        ) != hashlib.sha256(data).hexdigest():
            yield "unreviewed bitmap"
    for label, pattern in RULES.items():
        if re.search(pattern, data, re.I):
            yield label
    for url in re.findall(rb"https?://([^\s\]\[()\"'<>]+)", data):
        if url == b"www.w3.org/2000/svg" and (
            (name.startswith(KEYPAD) and name.endswith(".svg"))
            or name == "scripts/test-mx-keypad-icons.py"
        ):
            continue  # XML namespace only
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
