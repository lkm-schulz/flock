#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# != 2 || ! $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! $2 =~ ^[1-9][0-9]*$ ]]; then
    echo "usage: scripts/package-flock.sh MAJOR.MINOR.PATCH BUILD_NUMBER" >&2
    exit 2
fi
if [ "$(uname -m)" != arm64 ]; then
    echo "package-flock.sh: Apple Silicon required" >&2
    exit 1
fi

swift build --disable-keychain --disable-netrc -c release --force-resolved-versions --product Flock
bin=$(swift build --disable-keychain --disable-netrc -c release --show-bin-path)
out=build/release
mkdir -p "$out"
stage=$(mktemp -d "$out/.Flock.XXXXXX")
mounted=0
cleanup() {
    if (( mounted )); then hdiutil detach "$stage/previous" || return 1; fi
    rm -rf "$stage"
}
trap cleanup EXIT

inputs=$(python3 scripts/backend-inputs.py)
previous=
if [[ -n "${FLOCK_PREVIOUS_DMG:-}" ]]; then
    hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$stage/previous" "$FLOCK_PREVIOUS_DMG"
    mounted=1
    candidate=$stage/previous/Flock.app
    info=$candidate/Contents/Info.plist
    codesign --verify --deep --strict "$candidate"
    test "$(plutil -extract CFBundleIdentifier raw -o - "$info")" = dev.flock.Flock
    if [[ $(plutil -extract FlockBackendInputs raw -o - "$info") == "$inputs" ]]; then
        previous=$candidate
    fi
fi
if [[ -z "$previous" ]]; then
    swift build --disable-keychain --disable-netrc -c release --force-resolved-versions --product flockd
fi
scripts/bundle-flock.sh "$stage" "$bin" "$1" "$2" - "$previous" "$inputs"
plutil -extract FlockBackendBuild raw -o - "$stage/Flock.app/Contents/Info.plist" > "$stage/backend-build"
mkdir "$stage/image"
mv "$stage/Flock.app" "$stage/image/"
hdiutil create -volname Flock -srcfolder "$stage/image" -format UDZO "$stage/Flock.dmg"
hdiutil verify "$stage/Flock.dmg"
(cd "$stage" && shasum -a 256 Flock.dmg > Flock.dmg.sha256)
mv "$stage/backend-build" "$stage/Flock.dmg" "$stage/Flock.dmg.sha256" "$out/"
