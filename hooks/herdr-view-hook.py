#!/usr/bin/env python3
"""Claude Code PermissionRequest hook that hands permission requests, AskUserQuestion and ExitPlanMode included, to HerdrView.

The terminal shows the same dialog in parallel; whichever side answers first wins.
Protocol, under $HERDR_VIEW_DIR (default ~/Library/Application Support/HerdrView):
  alive                  heartbeat file, touched by the app every 2 s
  requests/<id>.json     {"id", "created", "pid", "hook": <hook input>, "tool_use_id"?}, written here; rewritten with
                         "tool_use_id" once the tool call is found in the transcript
  responses/<id>.json    hook output JSON written by the app; {} means no decision (the terminal dialog stays)
Without a fresh heartbeat the hook exits at once with no output, so Claude Code behaves as if the hook were absent.
The hook exits without output on SIGTERM (Claude Code closing the dialog) and, as a fallback for a terminal answer
without signal, once the tool call has a result in the transcript.
The hook removes its request file on exit, so a request file exists exactly while its dialog is open; the app drops a
request whose "pid" is no longer running (hook killed with SIGKILL).
"""
import json
import os
import signal
import sys
import time
import uuid

BASE = os.environ.get("HERDR_VIEW_DIR") or os.path.expanduser("~/Library/Application Support/HerdrView")
HEARTBEAT_MAX_AGE = 6.0
POLL = 0.2
# Bytes of transcript before the request searched for the tool call; the call is written shortly before the dialog.
TRANSCRIPT_LOOKBACK = 4 * 1024 * 1024


def app_alive():
    try:
        return time.time() - os.path.getmtime(os.path.join(BASE, "alive")) < HEARTBEAT_MAX_AGE
    except OSError:
        return False


class TranscriptWatch:
    """Finds the tool call of the dialog in the transcript and reports when its result arrives.

    The call is the latest `tool_use` with the same name and input; when no input matches (Claude Code normalised it),
    the latest unanswered call with the same name.
    """

    def __init__(self, path, tool_name, tool_input):
        self.path = path
        self.tool_name = tool_name
        self.tool_input = tool_input
        self.exact = None
        self.unanswered = []
        self.offset = None
        self.partial = b""

    @property
    def tool_use_id(self):
        return self.exact or (self.unanswered[-1] if self.unanswered else None)

    def resolved(self):
        """Reads lines appended since the last call; True once the tool call has a result."""
        try:
            with open(self.path, "rb") as f:
                skip_first = initial = False
                if self.offset is None:
                    initial = True
                    size = f.seek(0, os.SEEK_END)
                    self.offset = max(0, size - TRANSCRIPT_LOOKBACK)
                    skip_first = self.offset > 0
                f.seek(self.offset)
                data = f.read()
        except (OSError, TypeError):
            return False
        self.offset += len(data)
        lines = (self.partial + data).split(b"\n")
        self.partial = lines.pop()
        if skip_first and lines:
            lines.pop(0)
        for line in lines:
            if b'"tool_use"' not in line and b'"tool_result"' not in line:
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if not isinstance(record, dict) or record.get("type") not in ("assistant", "user"):
                continue
            content = (record.get("message") or {}).get("content")
            for block in content if isinstance(content, list) else []:
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "tool_use" and block.get("name") == self.tool_name:
                    self.unanswered.append(block.get("id"))
                    if block.get("input") == self.tool_input:
                        self.exact = block.get("id")
                elif block.get("type") == "tool_result":
                    # Results already present at start belong to earlier calls, never to the open dialog.
                    done = block.get("tool_use_id")
                    if not initial and done is not None and done == self.tool_use_id:
                        return True
                    if done == self.exact:
                        self.exact = None
                    if done in self.unanswered:
                        self.unanswered.remove(done)
        return False


def write_request(path, body):
    tmp = path + ".tmp"
    try:
        with open(tmp, "w") as f:
            json.dump(body, f)
        os.replace(tmp, path)
    finally:
        remove(tmp)


def remove(path):
    try:
        os.remove(path)
    except OSError:
        pass


def exit_on_signal(signum, frame):
    # Claude Code terminates the hook when the dialog is cancelled; SystemExit runs the cleanup in main.
    raise SystemExit(0)


def main():
    if not app_alive():
        return
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, exit_on_signal)
    hook = json.load(sys.stdin)
    request_id = uuid.uuid4().hex
    requests = os.path.join(BASE, "requests")
    os.makedirs(requests, exist_ok=True)
    request_path = os.path.join(requests, request_id + ".json")
    response_path = os.path.join(BASE, "responses", request_id + ".json")
    request = {"id": request_id, "created": time.time(), "pid": os.getpid(), "hook": hook}
    watch = TranscriptWatch(hook.get("transcript_path"), hook.get("tool_name"), hook.get("tool_input"))
    # Written inside try, so a signal between write and loop still removes the file.
    try:
        write_request(request_path, request)
        while app_alive():
            if os.path.exists(response_path):
                with open(response_path) as f:
                    sys.stdout.write(f.read())
                os.remove(response_path)
                return
            if watch.resolved():
                return
            if watch.tool_use_id and "tool_use_id" not in request:
                request["tool_use_id"] = watch.tool_use_id
                write_request(request_path, request)
            time.sleep(POLL)
    finally:
        remove(request_path)


if __name__ == "__main__":
    main()
