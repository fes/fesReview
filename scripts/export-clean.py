"""Create a candidate from an explicit, reviewed inventory. Never export history."""

import argparse
from pathlib import Path
import subprocess
import tempfile
import sys
import zipfile
import shutil
import hashlib

repo = Path(__file__).resolve().parents[1]
cli = argparse.ArgumentParser()
cli.add_argument("output", type=Path)
cli.add_argument("--deny", type=Path, required=True)
a = cli.parse_args()
if repo in a.output.resolve().parents or repo in a.deny.resolve().parents:
    sys.exit("Use private external paths")
if a.output.exists():
    sys.exit("Choose a new output path")
names = (repo / "docs/production/source-files.txt").read_text().splitlines()
if len(names) != len(set(names)):
    sys.exit("Duplicate inventory entries")
with tempfile.TemporaryDirectory() as temp:
    clean = Path(temp) / "fesReview"
    for name in names:
        f = repo / name
        if (
            repo not in f.resolve().parents
            or not f.is_file()
            or f.is_symlink()
            or any(
                p in {"..", ".git", "target", "dist", "node_modules", "__pycache__"}
                for p in Path(name).parts
            )
            or Path(name).is_absolute()
            or f.resolve() != f
        ):
            sys.exit("Unsafe inventory")
        target = clean / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(f, target)
        target.chmod(0o755 if f.stat().st_mode & 0o111 else 0o644)
    subprocess.run(
        [
            sys.executable,
            "-B",
            repo / "scripts/check-boundary.py",
            "--tree",
            clean,
            "--deny",
            a.deny,
        ],
        check=True,
    )
    subprocess.run(
        [sys.executable, "-B", "-m", "unittest", "discover", "-s", "studio"],
        cwd=clean,
        check=True,
    )
    with zipfile.ZipFile(a.output, "x", compression=zipfile.ZIP_DEFLATED) as z:
        for name in sorted(names):
            info = zipfile.ZipInfo("fesReview/" + name)
            info.create_system = 3
            info.external_attr = (clean / name).stat().st_mode << 16
            z.writestr(
                info, (clean / name).read_bytes(), compress_type=zipfile.ZIP_DEFLATED
            )
    with zipfile.ZipFile(a.output) as z:
        if z.testzip() or sorted(z.namelist()) != [
            "fesReview/" + n for n in sorted(names)
        ]:
            sys.exit("Failed archive verification")
print(len(names), "verified files", hashlib.sha256(a.output.read_bytes()).hexdigest())
