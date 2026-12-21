#!/bin/sh
# Runs the bundled app against an isolated, named Herdr session for live checks that send input.
# Recipe and caveats: docs/research/test-isolation.md.
#
# Usage: scripts/e2e-session.sh <command> [session]
#   start   start the headless Herdr server <session> and create workspace "e2e" with one shell pane
#   app     copy the dev build (build/dev/HerdrView Dev.app) into the state directory as a separate app and launch the
#           copy in the background with HERDR_VIEW_OFFSCREEN=1 (windows hidden below the desktop picture, never
#           activated; capture with scripts/shot.sh); E2E_OFFSCREEN=0 shows the windows on screen; records a
#           performance report into view/perf/ (HERDR_VIEW_PERF=1) unless E2E_PERF=0; CODEX_HOME is
#           $E2E_CODEX_HOME, else codex/ in the state directory, so the app never reads ~/.codex; a missing
#           config.toml there gets the thread id in the terminal title (dev builds run no launch setup);
#           HERDR_VIEW_GEMINI_HOME is $E2E_GEMINI_HOME, else home/.gemini in the state directory, so the app never
#           reads ~/.gemini
#   env     print the environment (shell syntax) that targets the session and the state directory
#   check   list the workspaces of the session; exits 1 when the session has none
#   stop    quit the copy, stop the Codex daemon of its CODEX_HOME, stop and delete the session, remove the state
#           directory and the defaults of the copy
#
# Session name: argument, else $E2E_SESSION, else "e2etest"; must not be "default".
# State directory: $E2E_DIR, else $TMPDIR/herdr-view-e2e-<session>; holds the server log, the app copy and
# HERDR_VIEW_DIR (subdirectory view/).
# The copy has bundle identifier dev.herdrview.HerdrView.dev.e2e.<session>, so its defaults and saved window state stay
# apart from the installed app and other dev builds; like every dev build it has no URL scheme, so herdrview:// links
# keep opening the installed app.
# The copy launches with -ApplePersistenceIgnoreState YES and starts without restored windows.
set -eu
cd "$(dirname "$0")/.."

cmd=${1:?usage: e2e-session.sh start|app|env|check|stop [session]}
session=${2:-${E2E_SESSION:-e2etest}}
if [ "$session" = default ]; then
    echo "e2e-session.sh: refusing to use the default Herdr session" >&2
    exit 2
fi
dir=${E2E_DIR:-${TMPDIR:-/tmp}/herdr-view-e2e-$session}
dir=${dir%/}
socket=$HOME/.config/herdr/sessions/$session/herdr.sock
bundle_id=dev.herdrview.HerdrView.dev.e2e.$session
build="build/dev/HerdrView Dev.app"
app=$dir/HerdrView.app
codex_home=${E2E_CODEX_HOME:-$dir/codex}
gemini_home=${E2E_GEMINI_HOME:-$dir/home/.gemini}

# Herdr panes export HERDR_* for the server they belong to; every herdr call here targets the named session only.
herdr_session() {
    env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID HERDR_SOCKET_PATH="$socket" herdr "$@"
}

case $cmd in
start)
    mkdir -p "$dir/view"
    if [ -S "$socket" ] && herdr_session workspace list >/dev/null 2>&1; then
        echo "e2e-session.sh: session $session already running" >&2
        exit 1
    fi
    # The redirections cover the whole subshell and exec leaves no shell waiting on the server: an intermediate shell
    # holding the stdout of this script kept a pipe reader (`start | tail`) waiting for the server to exit.
    (cd /tmp && exec env -u HERDR_SOCKET_PATH -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
        nohup herdr --session "$session" server) >"$dir/server.log" 2>&1 </dev/null &
    tries=0
    until [ -S "$socket" ] && herdr_session workspace list >/dev/null 2>&1; do
        tries=$((tries + 1))
        if [ "$tries" -gt 50 ]; then
            echo "e2e-session.sh: server did not answer on $socket within 10 s; log:" >&2
            tail -5 "$dir/server.log" >&2
            exit 1
        fi
        sleep 0.2
    done
    herdr_session workspace create --cwd /tmp --label e2e >/dev/null
    herdr_session workspace list
    ;;
app)
    [ -d "$build" ] || { echo "e2e-session.sh: $build missing; run scripts/bundle.sh" >&2; exit 1; }
    channel=$(/usr/libexec/PlistBuddy -c "Print :HerdrViewChannel" "$build/Contents/Info.plist" 2>/dev/null || true)
    [ "$channel" = dev ] || { echo "e2e-session.sh: $build is not a dev channel build; run scripts/bundle.sh" >&2; exit 1; }
    [ -S "$socket" ] || { echo "e2e-session.sh: session $session not running; run start first" >&2; exit 1; }
    mkdir -p "$dir/view" "$codex_home"
    if [ ! -f "$codex_home/config.toml" ]; then
        printf '[tui]\nterminal_title = ["activity", "thread-name", "project-name", "thread-id"]\n' >"$codex_home/config.toml"
    fi
    rm -rf "$app"
    cp -R "$build" "$app"
    plist=$app/Contents/Info.plist
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName HerdrView E2E" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName HerdrView E2E" "$plist"
    codesign --force --deep --sign - "$app" >/dev/null 2>&1
    rm -rf "$HOME/Library/Saved Application State/$bundle_id.savedState"
    # open passes its own environment to the app; HERDR_* from an enclosing Herdr pane would name a foreign pane.
    env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
        open -g -n --env "HERDR_SOCKET_PATH=$socket" --env "HERDR_VIEW_DIR=$dir/view" \
        --env "CODEX_HOME=$codex_home" --env "HERDR_VIEW_GEMINI_HOME=$gemini_home" --env "HERDR_VIEW_OFFSCREEN=${E2E_OFFSCREEN:-1}" --env "HERDR_VIEW_PERF=${E2E_PERF:-1}" "$app" \
        --args -ApplePersistenceIgnoreState YES
    echo "$app"
    ;;
env)
    echo "export HERDR_SOCKET_PATH='$socket'"
    echo "export HERDR_VIEW_DIR='$dir/view'"
    echo "export E2E_APP='$app'"
    echo "export E2E_BUNDLE_ID='$bundle_id'"
    echo "export CODEX_HOME='$codex_home'"
    echo "export HERDR_VIEW_GEMINI_HOME='$gemini_home'"
    ;;
check)
    out=$(herdr_session workspace list)
    echo "$out"
    [ -n "$out" ]
    ;;
stop)
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
    pkill -f "$app/Contents/MacOS/HerdrView" 2>/dev/null || true
    if [ -d "$codex_home/app-server-daemon" ]; then
        CODEX_HOME=$codex_home codex app-server daemon stop >/dev/null 2>&1 || true
    fi
    env -u HERDR_SOCKET_PATH herdr session stop "$session" || true
    env -u HERDR_SOCKET_PATH herdr session delete "$session" || true
    defaults delete "$bundle_id" >/dev/null 2>&1 || true
    rm -rf "$HOME/Library/Saved Application State/$bundle_id.savedState" "$dir"
    ;;
*)
    echo "e2e-session.sh: unknown command $cmd" >&2
    exit 2
    ;;
esac
