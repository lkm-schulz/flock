#!/usr/bin/env python3
"""Claude Code PreCompact, PostCompact and SessionStart hook: tells HerdrView about compactions and session changes.

PreCompact and PostCompact append {"event", "trigger", "ts"} as one line to $HERDR_VIEW_DIR/events/<session_id>.jsonl
(default directory ~/Library/Application Support/HerdrView); "event" is the hook_event_name, "trigger" is manual or auto.
SessionStart in a Herdr pane replaces $HERDR_VIEW_DIR/panes/<HERDR_PANE_ID>.json with {"pane", "session", "source",
"socket", "ts"}: Herdr records the new session of a pane after /clear, /resume or a restart without an event.
Prints nothing: Claude Code uses PreCompact stdout as instructions for the compaction summary and SessionStart stdout as
context.
Claude Code waits for these hooks, so the hook does no waiting and exits at once when HerdrView is not running.
"""
import json
import os
import sys
import time

BASE = os.environ.get("HERDR_VIEW_DIR") or os.path.expanduser("~/Library/Application Support/HerdrView")
EVENTS = ("PreCompact", "PostCompact")
MAX_BYTES = 64 * 1024


def main():
    try:
        if time.time() - os.path.getmtime(os.path.join(BASE, "alive")) > 6.0:
            return
    except OSError:
        return
    hook = json.load(sys.stdin)
    session = hook.get("session_id")
    event = hook.get("hook_event_name")
    if not isinstance(session, str) or not session or "/" in session:
        return
    if event == "SessionStart":
        report_session(hook, session)
        return
    if event not in EVENTS or is_subagent(hook):
        return
    # Epoch seconds; the app shows a compaction it missed only while the start is recent.
    record = {"event": event, "trigger": hook.get("trigger"), "ts": time.time()}
    directory = os.path.join(BASE, "events")
    os.makedirs(directory, exist_ok=True)
    path = os.path.join(directory, session + ".jsonl")
    # The app needs only the latest compaction, so the file restarts at a compaction start once it is large.
    try:
        rotate = event == "PreCompact" and os.path.getsize(path) > MAX_BYTES
    except OSError:
        rotate = False
    with open(path, "w" if rotate else "a") as f:
        f.write(json.dumps(record) + "\n")


def is_subagent(hook):
    """Subagent hooks carry the session_id of the main conversation, so a subagent compaction would read as one of the
    main conversation; agent_id marks them, and the transcript path of a subagent lies in a subagents directory."""
    path = hook.get("transcript_path")
    return bool(hook.get("agent_id")) or (isinstance(path, str) and "/subagents/" in path)


def report_session(hook, session):
    pane = os.environ.get("HERDR_PANE_ID")
    # Subagents run their own SessionStart; the pane keeps the session of the main conversation.
    if not pane or "/" in pane or pane.startswith(".") or is_subagent(hook):
        return
    # A background session runs in the Claude Code daemon, whose environment names the pane that started the daemon,
    # not a pane that shows the session. Claude Code sets CLAUDE_JOB_DIR for every background session.
    # Added with AttachedBackgroundSession (Swift follower that finds the pane of a background session); correct
    # without the follower too, so the rule stays when the follower goes.
    if os.environ.get("CLAUDE_JOB_DIR"):
        return
    record = {
        "pane": pane, "session": session, "source": hook.get("source"),
        "socket": os.environ.get("HERDR_SOCKET_PATH"), "ts": time.time(),
    }
    directory = os.path.join(BASE, "panes")
    os.makedirs(directory, exist_ok=True)
    tmp = os.path.join(directory, ".%s.%d" % (pane, os.getpid()))
    with open(tmp, "w") as f:
        f.write(json.dumps(record))
    os.replace(tmp, os.path.join(directory, pane + ".json"))


if __name__ == "__main__":
    main()
