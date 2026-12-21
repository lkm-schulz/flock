#!/bin/sh
# Builds the release channel from main HEAD and installs it as ~/Applications/HerdrView.app.
# Usage: scripts/install.sh [--force] [--icon <id>] [--help]
#   --icon   app icon id (choices and default in Resources/AppIcons/icons.json).
#            Finder and Launchpad show this icon; Settings > Appearance > App Icon can override the Dock icon at runtime.
#   --help   print this usage
#   --force  install from another branch or with uncommitted changes to tracked files
#
# The new bundle is staged next to the target and swapped in with one rename (renamex_np RENAME_SWAP), so the path
# always holds a complete bundle. A running instance keeps running; it notices the new build and offers Relaunch.
# Agents run this only when the user asks for an install; otherwise agents build and launch the dev channel
# (scripts/bundle.sh, scripts/e2e-session.sh).
set -eu
cd "$(dirname "$0")/.."

force=0
icon_args=""
while [ $# -gt 0 ]; do
    case $1 in
    --force) force=1 ;;
    -h | --help)
        sed -n '2,/^#$/p' "$0" | sed '$d; s/^# \{0,1\}//'
        exit 0
        ;;
    --icon)
        icon_args="--icon ${2:?install.sh: --icon needs an id}"
        shift
        ;;
    *)
        echo "install.sh: unknown argument $1" >&2
        exit 2
        ;;
    esac
    shift
done

branch=$(git symbolic-ref --quiet --short HEAD || echo "detached HEAD")
if [ "$force" = 0 ]; then
    if [ "$branch" != main ]; then
        echo "install.sh: checkout is on $branch, not main; switch to main or pass --force" >&2
        exit 1
    fi
    if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
        echo "install.sh: tracked files have uncommitted changes; commit or stash them, or pass --force" >&2
        git status --short --untracked-files=no >&2
        exit 1
    fi
fi

built=$(scripts/bundle.sh --channel release $icon_args | tail -1)
[ -d "$built" ] || { echo "install.sh: bundle.sh did not produce $built" >&2; exit 1; }

dest_dir=$HOME/Applications
dest=$dest_dir/HerdrView.app
mkdir -p "$dest_dir"
# Same directory as the target, so the swap is a rename within one volume.
staged=$(mktemp -d "$dest_dir/.HerdrView.install.XXXXXX")
trap 'rm -rf "$staged"' EXIT
ditto "$built" "$staged/HerdrView.app"

if [ -e "$dest" ]; then
    # After the swap, the staged path holds the previous bundle, removed by the trap.
    swift - "$staged/HerdrView.app" "$dest" <<'SWIFT'
import Darwin
let from = CommandLine.arguments[1], to = CommandLine.arguments[2]
if renamex_np(from, to, UInt32(RENAME_SWAP)) != 0 {
    fputs("install.sh: swapping \(from) and \(to) failed: \(String(cString: strerror(errno)))\n", stderr)
    exit(1)
}
SWIFT
else
    mv "$staged/HerdrView.app" "$dest"
fi

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$dest/Contents/Info.plist")
commit=$(/usr/libexec/PlistBuddy -c "Print :HerdrViewCommit" "$dest/Contents/Info.plist")
echo "Installed $dest (build $version, $commit)"
if pgrep -f "^$dest/Contents/MacOS/HerdrView" >/dev/null 2>&1; then
    echo "HerdrView is running; its sidebar offers Relaunch."
fi
