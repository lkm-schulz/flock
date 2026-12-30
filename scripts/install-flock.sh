#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")/.."

usage() {
    cat <<'USAGE'
Usage: scripts/install-flock.sh [--manager] [--name <slug>]

Install Flock Dev from this checkout. Use --manager to replace the helper too.
Set FLOCK_INSTALL_MODE=main to install Flock from a clean main checkout.
Before renaming a release to Flock (Release).app, stop its background service
from the menu bar when idle. Open new terminals after switching installations.
--name preview installs Flock Dev (Preview) regardless of FLOCK_INSTALL_MODE.
USAGE
}

update=0
install_id=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --manager) update=1 ;;
        --name)
            if [ "$#" -lt 2 ] || [ -n "$install_id" ]; then usage >&2; exit 2; fi
            install_id=dev.$2
            shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done

if [ -z "$install_id" ]; then
    case "${FLOCK_INSTALL_MODE:-dev}" in
        main|dev) install_id=${FLOCK_INSTALL_MODE:-dev} ;;
        *) echo "FLOCK_INSTALL_MODE: expected main or dev" >&2; exit 2 ;;
    esac
fi
. scripts/flock-installation.sh
if [ "$install_id" = main ]; then
    branch=$(git branch --show-current)
    changes=$(git status --porcelain)
    if [ "$branch" != main ] || [ -n "$changes" ]; then
        echo "Flock: clean main checkout required, use --name for a feature build" >&2
        exit 1
    fi
    git fetch origin main
    head=$(git rev-parse --verify HEAD)
    remote=$(git rev-parse --verify FETCH_HEAD)
    if [ "$head" != "$remote" ]; then
        echo "Flock: local main differs from origin/main" >&2
        exit 1
    fi
fi

# Running from another build's terminal must not redirect registration or health checks.
unset FLOCK_SERVICE FLOCK_STATE_DIR FLOCK_SESSION_ID
app=$HOME/Applications/$display_name.app
service=Contents/Helpers/FlockService.app
helper=$service/Contents/MacOS/flockd
identity=${FLOCK_SIGN_IDENTITY:--}

if [ -L "$app" ]; then
    echo "Flock: symbolic links are not supported" >&2
    exit 1
fi
installed=
if [ -e "$app" ]; then
    installed=$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")
    case "$installed" in
        "$bundle_id") codesign --verify --deep --strict "$app" ;;
        dev.flock.Flock) echo "$app: move the existing Flock installation before installing $display_name" >&2; exit 1 ;;
        *) echo "$app: refusing to replace unrelated application" >&2; exit 1 ;;
    esac
else
    update=1
    if [ "$install_id" = main ]; then
        # A running release can retain the old executable path after a Finder rename.
        swift - <<'SWIFT'
import AppKit
for id in ["dev.flock.Flock", "dev.flock.flockd"] {
    if !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
        fputs("Flock: quit the release and stop its background service when idle before installing main for the first time.\n", stderr)
        exit(1)
    }
}
SWIFT
    fi
fi

swift build --disable-keychain --disable-netrc --product Flock
if [ "$update" = 1 ]; then swift build --disable-keychain --disable-netrc --product flockd; fi
bin=$(swift build --disable-keychain --disable-netrc --show-bin-path)
mkdir -p "$HOME/Applications"
stage=$(mktemp -d "$HOME/Applications/.Flock.install.XXXXXX")
trap 'rm -rf "$stage"' EXIT
bundle=$stage/Flock.app
previous=
if [ "$update" = 0 ]; then previous=$app; fi
version=$(python3 -c 'import json; print(json.load(open(".release-please-manifest.json"))["."])')
build_number=$(git rev-list --count HEAD)
scripts/bundle-flock.sh "$stage" "$bin" "$version" "$build_number" "$identity" "$previous" "" "$install_id"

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
    registration=$("$app/Contents/MacOS/Flock" --agent-status)
    case "$registration" in
        enabled)
            "$app/$helper" --reserve-update > "$stage/reservation"
            "$app/Contents/MacOS/Flock" --unregister-agent || {
                result=$?
                "$app/$helper" --cancel-update < "$stage/reservation" || true
                exit "$result"
            }
            refresh=1 ;;
        unregistered) ;;
        *) echo "Flock: unknown background service status" >&2; exit 1 ;;
    esac
fi
# After the swap the staging directory may hold the only rollback copy.
trap - EXIT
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

rm -rf "$stage"
echo "Installed $app"
