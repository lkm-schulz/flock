#!/usr/bin/env python3
"""Claude Code MessageDisplay hook: forwards each streamed batch of assistant text to HerdrView.

Appends {"message_id", "index", "final", "delta", "ts"} as one line to
$HERDR_VIEW_DIR/stream/<session_id>.jsonl (default directory ~/Library/Application Support/HerdrView).
Prints nothing, so the terminal renders the original text.
Claude Code holds each batch until the hook exits, so the hook does no waiting and exits at once when HerdrView is not running.
"""
import json
import os
import sys
import time

BASE = os.environ.get("HERDR_VIEW_DIR") or os.path.expanduser("~/Library/Application Support/HerdrView")
MAX_BYTES = 1024 * 1024


def main():
    try:
        if time.time() - os.path.getmtime(os.path.join(BASE, "alive")) > 6.0:
            return
    except OSError:
        return
    hook = json.load(sys.stdin)
    session = hook.get("session_id")
    if not isinstance(session, str) or not session or "/" in session:
        return
    record = {key: hook.get(key) for key in ("message_id", "index", "final", "delta")}
    # Epoch seconds; the app replays an unfinished message on open only while its latest delta is recent.
    record["ts"] = time.time()
    directory = os.path.join(BASE, "stream")
    os.makedirs(directory, exist_ok=True)
    path = os.path.join(directory, session + ".jsonl")
    # The app needs only the message in progress, so the file restarts at a message start once it is large.
    try:
        rotate = hook.get("index") == 0 and os.path.getsize(path) > MAX_BYTES
    except OSError:
        rotate = False
    with open(path, "w" if rotate else "a") as f:
        f.write(json.dumps(record) + "\n")


if __name__ == "__main__":
    main()
