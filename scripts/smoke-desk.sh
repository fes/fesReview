#!/usr/bin/env bash
# Pass an already booted simulator UDID. Uses a unique bundle and synthetic movie.
set -euo pipefail
cd "$(dirname "$0")/.."
device="${1:?Pass the UDID of a booted iOS simulator}"
scratch="$(mktemp -d)"
scratch="$(cd "$scratch" && pwd -P)"
bundle="com.feslabs.fesReview.smoke-$(uuidgen)"
simctl="${SIMCTL:-$(xcrun -f simctl)}"
cleanup() {
    "$simctl" uninstall "$device" "$bundle" >/dev/null 2>&1 || true
    rm -rf "$scratch"
}
trap cleanup EXIT
mkdir "$scratch/fixture"
xcrun swift scripts/fixture.swift "$scratch/fixture/a.mov"
cp "$scratch/fixture/a.mov" "$scratch/fixture/b.mov"
PYTHONPATH=studio python3 -B -c 'import sys,pathlib,test_review;test_review.fixture(pathlib.Path(sys.argv[1]))' "$scratch/fixture"
xcodebuild -quiet -project ios/fesReview.xcodeproj -target fesReview -configuration Debug -sdk iphonesimulator \
    ARCHS="$(uname -m)" SYMROOT="$scratch/products" OBJROOT="$scratch/objects" \
    REVIEW_BUNDLE_ID="$bundle" SWIFT_ACTIVE_COMPILATION_CONDITIONS=REVIEW_SMOKE COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO build
app="$scratch/products/Debug-iphonesimulator/fesReview.app"
codesign --force --sign - "$app/PlugIns/ReviewShare.appex"
codesign --force --sign - "$app"
"$simctl" install "$device" "$app"
docs="$("$simctl" get_app_container "$device" "$bundle" data)/Documents"
docs="$(cd "$docs" && pwd -P)"
bridge() {
    python3 -B studio/folder_sync.py "$1" "$scratch/fixture/Exchange" "$docs/Exchange" "$scratch/inbox" "${@:2}"
}
bridge publish
check_stage() {
    SIMCTL_CHILD_REVIEW_DESK_CHECK="$1" "$simctl" launch "$device" "$bundle"
    for _ in {1..60}; do
        if test -f "$docs/failed.txt"; then cat "$docs/failed.txt";exit 1;fi
        if test -f "$docs/$1.txt"; then break;fi
        sleep 1
    done
    cat "$docs/$1.txt";echo
    "$simctl" terminate "$device" "$bundle"
}
check_stage connect
mv "$docs/Exchange/production.json" "$docs/unavailable"
check_stage offline
mv "$docs/unavailable" "$docs/Exchange/production.json"
check_stage retry
bridge receive
parent=$(python3 -B - "$docs/Exchange" <<'PY'
from pathlib import Path
import sys,json
print(next(e["id"] for p in Path(sys.argv[1]).glob("event-*.json") if (e:=json.loads(p.read_bytes()))["item"]=="words-1"))
PY
)
reply=$(python3 -B studio/review.py respond "$scratch/fixture/Exchange" "$parent" words-2 ready "Check new wording" editor)
bridge reply --event "$reply"
check_stage receipt

# A decision and its reference can have the same title and revision.
python3 -B - "$docs" <<'PYTEST'
import json, pathlib, sys
folder = pathlib.Path(sys.argv[1])
base = dict(kind="direction", revision=1, title="Harbor", show="Story", season="", episode="E01",
            refs=[], media=[], details="", blocks=[dict(id="line", text="The bell rang.")])
rows = [dict(base, id=key, subject=key) for key in ("reference", "draft")]
rows[1].update(decisionMode="draft-v1", questions=[dict(id="story", text="Story and staging")])
work = [dict(item="reference", state="library", label="Script reference"),
        dict(item="draft", state="action", label="Review")]
(folder / "decisions.json").write_text(json.dumps(
    dict(version=1, id="decisions", title="Decisions", items=rows, work=work)))
PYTEST
python3 -B - "$docs" <<'PYLINK'
import json, pathlib, sys, uuid
folder = pathlib.Path(sys.argv[1])
(folder / "tablet-feedback.json").write_text(json.dumps(
    dict(format="feedback-v1", library="decisions", slot=str(uuid.uuid4()))))
PYLINK
check_stage decisions
PYTHONPATH=studio python3 -B - "$docs" <<'PYTEST'
import base64, hashlib, json, pathlib, sys
import folder_sync
folder = pathlib.Path(sys.argv[1])
index = folder / "decisions.json"
doc = json.loads(index.read_bytes())
event, = (folder.parent / "Library/Application Support/ProductionDesk/decisions").glob("event-*.json")
packet = json.loads((folder / "tablet-feedback.json").read_bytes())
fingerprint, batch = folder_sync.signed_payload(packet)
assert [base64.b64decode(data) for data in batch["events"]] == [event.read_bytes()]
assert len(fingerprint) == 64
doc["acknowledgments"] = {json.loads(event.read_bytes())["id"]: hashlib.sha256(event.read_bytes()).hexdigest()}
index.write_text(json.dumps(doc))
PYTEST
check_stage decisionReceipt

# The inbox survives relaunch, exports only explicitly selected copies and
# accepts a single matching response. No server or studio profile is needed.
check_idea() {
    SIMCTL_CHILD_REVIEW_IDEAS="$1" "$simctl" launch "$device" "$bundle"
    for _ in {1..60}; do
        if test -f "$docs/$1.txt"; then break; fi
        sleep 1
    done
    cat "$docs/$1.txt"; echo
    grep -qx PASS "$docs/$1.txt"
    "$simctl" terminate "$device" "$bundle"
}
check_idea create
python3 -B - "$docs" <<'PYTEST'
import json, pathlib, sys, zipfile
root = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(root / "Discuss.zip") as z:
    req = json.loads(z.read("idea.json"))
    assert req["purpose"] == "discuss"
    ref, = req["references"]
    assert set(z.namelist()) == {"idea.json", "References/" + ref["file"]}
reply = {k: req[k] for k in ("request", "idea", "revision")}
reply.update(format="idea-reply-v1", text="Try a light shower.")
(root / "Reply.json").write_text(json.dumps(reply))
PYTEST
check_idea reply
check_idea reopen
python3 -B - "$docs" <<'PYTEST'
import json, pathlib, sys, zipfile
with zipfile.ZipFile(pathlib.Path(sys.argv[1]) / "Develop.zip") as z:
    req = json.loads(z.read("idea.json"))
    assert req["purpose"] == "develop" and not req["references"]
    assert len(req["discussion"]) == 5 and z.namelist() == ["idea.json"]
PYTEST
