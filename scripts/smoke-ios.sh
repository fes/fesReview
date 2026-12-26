#!/usr/bin/env bash
# Pass an already booted simulator UDID. Uses a unique bundle and synthetic movie.
set -euo pipefail
cd "$(dirname "$0")/.."
device="${1:?Pass the UDID of a booted iOS simulator}"
mkdir -p target
scratch="$(mktemp -d "$PWD/target/ios-XXXXXX")"
bundle="com.feslabs.fesReview.smoke-$(uuidgen)"
simctl="${SIMCTL:-$(xcrun -f simctl)}"
cleanup() {
    "$simctl" uninstall "$device" "$bundle" >/dev/null 2>&1 || true
    rm -rf "$scratch"
}
trap cleanup EXIT
xcrun swift scripts/fixture.swift "$scratch/variable.mov"
xcodebuild -quiet -project ios/fesReview.xcodeproj -target fesReview -configuration Debug \
    -sdk iphonesimulator ARCHS="$(uname -m)" SYMROOT="$scratch/products" OBJROOT="$scratch/objects" \
    REVIEW_BUNDLE_ID="$bundle" SWIFT_ACTIVE_COMPILATION_CONDITIONS=REVIEW_SMOKE COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO build
app="$scratch/products/Debug-iphonesimulator/fesReview.app"
codesign --force --sign - "$app/PlugIns/ReviewShare.appex"
codesign --force --sign - "$app"
"$simctl" install "$device" "$app"
docs="$("$simctl" get_app_container "$device" "$bundle" data)/Documents"
cp "$scratch/variable.mov" "$docs/"
SIMCTL_CHILD_REVIEW_FIXTURE=variable.mov "$simctl" launch "$device" "$bundle"
for _ in {1..60}; do
    if test -f "$docs/failed.txt"; then cat "$docs/failed.txt"; exit 1; fi
    if test -f "$docs/passed.txt"; then break; fi
    sleep 1
done
cat "$docs/passed.txt"
echo
ditto "$docs/variable.mov.fesreview" "$scratch/variable.mov.fesreview"
cp "$docs/review.zip" "$scratch/review.zip"
ditto -x -k "$scratch/review.zip" "$scratch/unpacked"
FESREVIEW_IOS_SMOKE="$scratch" cargo test --locked --test ios_roundtrip -- --ignored
