#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")/.."

update=0
case "$#:${1-}" in
    0:) ;;
    1:--manager) update=1 ;;
    *) echo "usage: scripts/install-flock.sh [--manager]" >&2; exit 2 ;;
esac

app=$HOME/Applications/Flock.app
bundle_id=dev.flock.Flock
service=Contents/Helpers/FlockService.app
helper=$service/Contents/MacOS/flockd
legacy=dev.herdrview.Flock.manager
agent=$HOME/Library/LaunchAgents/$legacy.plist
manager="$HOME/Library/Application Support/Flock/bin/FlockManager"
domain=gui/$(id -u)
identity=${FLOCK_SIGN_IDENTITY:--}

if [ -L "$app" ] || [ -L "$agent" ] || [ -L "$manager" ]; then
    echo "Flock: symbolic links are not supported" >&2
    exit 1
fi
installed=
if [ -e "$app" ]; then
    installed=$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")
    case "$installed" in
        "$bundle_id") codesign --verify --deep --strict "$app" ;;
        dev.herdrview.Flock) update=1 ;;
        *) echo "$app: refusing to replace unrelated application" >&2; exit 1 ;;
    esac
else
    update=1
fi
if [ -e "$agent" ]; then
    if [ "$(plutil -extract Label raw -o - "$agent")" != "$legacy" ] ||
        [ "$(plutil -extract Program raw -o - "$agent")" != "$manager" ]; then
        echo "$agent: unexpected launch agent" >&2
        exit 1
    fi
elif launchctl print "$domain/$legacy" >/dev/null 2>&1; then
    echo "$legacy: missing launch agent property list" >&2
    exit 1
fi

swift build --disable-keychain --disable-netrc --product Flock
if [ "$update" = 1 ]; then swift build --disable-keychain --disable-netrc --product flockd; fi
bin=$(swift build --disable-keychain --disable-netrc --show-bin-path)
mkdir -p "$HOME/Applications"
stage=$(mktemp -d "$HOME/Applications/.Flock.install.XXXXXX")
bundle=$stage/Flock.app
previous=
if [ "$update" = 0 ]; then previous=$app; fi
version=$(python3 -c 'import json; print(json.load(open(".release-please-manifest.json"))["."])')
build_number=$(git rev-list --count HEAD)
scripts/bundle-flock.sh "$stage" "$bin" "$version" "$build_number" "$identity" "$previous"

swap_app() {
    swift - "$bundle" "$app" <<'SWIFT'
import Darwin
if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
    perror("install-flock.sh: swapping app bundles")
    exit(1)
}
SWIFT
}

approved=1
register() {
    "$app/Contents/MacOS/Flock" --register-agent || {
        result=$?
        if [ "$result" -ne 77 ]; then return "$result"; fi
        approved=0
    }
}

# Service Management requires re-registration when the helper or plist changes.
refresh=0
if [ "$installed" = "$bundle_id" ] && [ "$update" = 1 ]; then
    "$app/Contents/MacOS/Flock" --unregister-agent
    refresh=1
fi
if [ -n "$installed" ]; then
    if ! swap_app; then
        if [ "$refresh" = 1 ]; then register; fi
        exit 1
    fi
else
    mv "$bundle" "$app"
fi

activate() {
    register || return 1
    if [ "$approved" = 0 ] || [ "$update" = 0 ]; then return 0; fi
    # Registration alone does not prove that launchd accepts the new binary.
    "$app/$helper" --ping
}

if ! activate; then
    if [ "$update" = 1 ]; then "$app/Contents/MacOS/Flock" --unregister-agent || true; fi
    if [ -n "$installed" ]; then
        swap_app
        if [ "$refresh" = 1 ]; then register; fi
    else
        mv "$app" "$bundle"
    fi
    echo "Flock: registration failed, staged bundle in $stage" >&2
    exit 1
fi

# Retire only the validated preview job after the new registration succeeds.
if [ -e "$agent" ]; then
    if launchctl print "$domain/$legacy" >/dev/null 2>&1; then
        launchctl bootout "$domain/$legacy"
    fi
    mv "$agent" "$stage/legacy.plist"
    if [ -f "$manager" ]; then mv "$manager" "$stage/legacy-manager"; fi
fi
rm -rf "$stage"
echo "Installed $app"
