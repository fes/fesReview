"""Offline copy indicators. Source literals are leads for review, never screen counts."""
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LABEL = re.compile(
    r"""\b(Button|Label|Text|Toggle|Picker|Section|Menu|DisclosureGroup|NavigationLink|"""
    r"""navigationTitle|accessibilityLabel|accessibilityHint|button|heading|label|"""
    r"""add_parser|help|description)\s*(?:\(\s*|=\s*)"""
    r"""(["'])((?:\\.|(?!\2).)*?)\2"""
)
ACTIONS = {"Button", "Toggle", "Picker", "Menu", "DisclosureGroup", "NavigationLink", "button", "add_parser"}


def indicators(text):
    values = {"literals": 0, "actions": 0, "words": 0, "inspect_lines": []}
    for hit in LABEL.finditer(text):
        action = hit.group(1) in ACTIONS
        words = len(re.findall(r"\w+(?:[-’']\w+)*", hit.group(3)))
        values["literals"] += 1
        values["actions"] += int(action)
        values["words"] += words
        if words > (5 if action else 18):
            values["inspect_lines"].append(text.count("\n", 0, hit.start()) + 1)
    return values


def changes(base, cases):
    # Use Git objects only. Never check out or execute the old version.
    if not re.fullmatch("[0-9a-f]{40}|[0-9a-f]{64}", base):
        raise ValueError("Supply the full Git base ID")
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=ROOT)

    paths = set(git("ls-tree", "-r", "--name-only", "-z", base, "--",
                    "ios", "src", "native", "studio").decode().split("\0"))
    paths.update(p.relative_to(ROOT).as_posix() for d in ("ios", "src", "native", "studio")
                 for p in (ROOT/d).rglob("*") if p.is_file())
    delta = {}
    for name in sorted(paths):
        path = ROOT/name
        if path.suffix not in {".swift", ".rs", ".py", ".m", ".strings", ".xcstrings"}:
            continue
        if path.resolve() != path:
            raise ValueError("Expected regular source")
        before = git("show", base + ":" + name).decode() if git(
            "ls-tree", base, "--", name) else ""
        after = path.read_text() if path.exists() else ""
        if before != after:
            delta[name] = {"before": indicators(before), "after": indicators(after)}
    return dict(changed=delta, cases=list(cases),
                guidance="Inspect increases and long literals. Measure the actual path in each simplicity review.")
