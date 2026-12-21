#!/bin/sh
# statusLine command of Claude Code and Antigravity CLI that captures the statusline JSON for HerdrView, then runs the
# original command.
#
# Usage: herdr-view-statusline.sh [--subdirectory NAME] [COMMAND]
#   --subdirectory NAME  capture below $HERDR_VIEW_DIR/NAME instead of $HERDR_VIEW_DIR (Antigravity: antigravity)
#   COMMAND              original statusLine command as one shell string (e.g. 'ccstatusline'); omitted prints nothing.
# Writes stdin unchanged to <base>/status/<session_id>.json, where <base> is $HERDR_VIEW_DIR (default directory
# ~/Library/Application Support/HerdrView) plus the subdirectory, atomically (temp file, then rename), on every
# invocation. An empty session_id (Antigravity before the first prompt) skips the capture.
# A failed capture (including a missing python3) writes "<ISO 8601 time> <reason>" to <base>/logs/statusline.log; the next successful
# capture removes the file, so the file exists exactly while capturing fails.
# Then pipes the same stdin into COMMAND, whose output and exit code become those of this script.
# Capture failures never block the statusline: the original command always runs.

base=${HERDR_VIEW_DIR:-"$HOME/Library/Application Support/HerdrView"}
if [ "${1-}" = "--subdirectory" ]; then
    base="$base/$2"
    shift 2
fi
log="$base/logs/statusline.log"
input=$(cat)

capture='
import json, os, sys, time
base, log = sys.argv[1], sys.argv[2]
data = sys.stdin.buffer.read()
try:
    hook = json.loads(data)
    session = hook.get("session_id") if isinstance(hook, dict) else None
    if session == "":
        sys.exit(0)
    if not isinstance(session, str) or not session or "/" in session or session.startswith("."):
        raise ValueError("statusline JSON has no usable session_id")
    directory = os.path.join(base, "status")
    os.makedirs(directory, exist_ok=True)
    tmp = os.path.join(directory, ".%s.%d" % (session, os.getpid()))
    try:
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, os.path.join(directory, session + ".json"))
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)
    if os.path.exists(log):
        os.remove(log)
except Exception as error:
    os.makedirs(os.path.dirname(log), exist_ok=True)
    with open(log, "w") as f:
        f.write("%s %s: %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), type(error).__name__, error))
'
# Captures stderr only, so a missing python3 or a crash before the capture logs its reason.
if ! error=$(printf '%s' "$input" | python3 -I -c "$capture" "$base" "$log" 2>&1 >/dev/null); then
    # Last line by parameter expansion: a PATH without python3 may lack tail as well.
    reason=${error##*"
"}
    mkdir -p "$base/logs" 2>/dev/null &&
        printf '%s python3 capture failed: %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "${reason:-no error output}" >"$log" 2>/dev/null
fi

[ $# -eq 0 ] && exit 0
printf '%s' "$input" | /bin/sh -c "$1"
