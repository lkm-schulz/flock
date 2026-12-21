#!/bin/sh
# Captures one window of a running dev-channel HerdrView build into a PNG, wherever the window sits (also off-screen
# and below the desktop picture, see HERDR_VIEW_OFFSCREEN in docs/research/test-isolation.md).
# Usage: scripts/shot.sh <window-id|title-substring> <out.png>
#   window id         numeric id from `swift scripts/dev-windows.swift`
#   title substring   first dev window whose title contains it; "" picks the first dev window
# Release builds are never captured. Needs the Screen Recording permission of the calling terminal.
set -eu
cd "$(dirname "$0")/.."

[ $# -eq 2 ] || { echo "usage: scripts/shot.sh <window-id|title-substring> <out.png>" >&2; exit 2; }
target=$1
out=$2
windows=$(swift scripts/dev-windows.swift)
case $target in
'' | *[!0-9]*) id=$(printf '%s\n' "$windows" | awk -F '\t' -v t="$target" 'index($6, t) { print $1; exit }') ;;
*) id=$(printf '%s\n' "$windows" | awk -F '\t' -v t="$target" '$1 == t { print $1; exit }') ;;
esac
if [ -z "$id" ]; then
    echo "shot.sh: no dev HerdrView window matches \"$target\"; dev windows (id, bundle, layer, bounds, visible area, title):" >&2
    printf '%s\n' "$windows" >&2
    exit 1
fi
# -o drops the window shadow, -x the shutter sound.
screencapture -x -o -l "$id" "$out"
[ -s "$out" ] || { echo "shot.sh: screencapture wrote no image for window $id" >&2; exit 1; }
echo "$out"
