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
    PRODUCT_BUNDLE_IDENTIFIER="$bundle" SWIFT_ACTIVE_COMPILATION_CONDITIONS=REVIEW_SMOKE COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO build
app="$scratch/products/Debug-iphonesimulator/fesReview.app"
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
