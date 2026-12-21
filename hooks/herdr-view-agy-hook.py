#!/usr/bin/env python3
"""Antigravity CLI PreToolUse hook that hands tool approvals to HerdrView.

Protocol, under $HERDR_VIEW_DIR/antigravity (default ~/Library/Application Support/HerdrView/antigravity):
  alive                  heartbeat file, touched by the app every 2 s
  requests/<id>.json     {"id", "created", "pid", "pane", "hook": <hook input>}, written here, removed on exit
  responses/<id>.json    hook output JSON written by the app, printed unchanged
  status/<id>.json       statusline JSON of the conversation (herdr-view-statusline.sh), read for the mode
  logs/hook.log          "<ISO 8601 time> <level> <reason>" lines, the last 200 kept
While this hook waits, the terminal shows no dialog: the app answers, or the hook gives up.
Only calls the CLI would ask about are forwarded (see forwards()); where the CLI policy cannot be known from outside
(unknown tools, the reading of regex rules), the hook forwards.
A call the hook does not forward gets {"decision": "allow"}, which hands the call to the normal approval policy of
the CLI (live, agy 1.5.24).
Every other way out without an app answer (a forwarded call without answer, any failure before the forward decision)
prints {"decision": "ask"}, which shows the terminal dialog: the builtin hooks.md of agy 1.5.24 describes "allow" as
"automatically allow", so "allow" for a call the policy asks about would run the call silently under that reading.
The hook never denies or approves on its own.
Every fallback to the terminal is logged except a release by policy: level "failure" for a defect the user can fix,
"info" for an expected case (app not running, no answer). The app shows the last line while its level is "failure";
the next forwarded or policy-released call after a failure appends an "ok" line.
"""
import json
import os
import re
import shlex
import signal
import sys
import time
import uuid
from urllib.parse import urlparse

BASE = os.path.join(
    os.environ.get("HERDR_VIEW_DIR") or os.path.expanduser("~/Library/Application Support/HerdrView"), "antigravity"
)
LOG = os.path.join(BASE, "logs", "hook.log")
LOG_LINES = 200
# Installed as <gemini home>/config/hooks/herdr-view-agy-hook.py; the CLI settings sit in the same gemini home.
SETTINGS = os.path.join(
    os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "antigravity-cli", "settings.json"
)
HEARTBEAT_MAX_AGE = 6.0
POLL = 0.2
# Seconds the hook waits for the app; the hooks.json entry gives the hook 30 s more before the CLI kills it.
WAIT = float(os.environ.get("HERDR_VIEW_AGY_WAIT") or 300)
# Seconds the hook waits for the first statusline capture of a new conversation.
STATUS_WAIT = float(os.environ.get("HERDR_VIEW_AGY_STATUS_WAIT") or 1.5)
# Answer for a call the hook does not forward: the CLI policy decides.
POLICY = {"decision": "allow"}
# Answer for every other way out without an app answer: the terminal dialog.
FALLBACK = {"decision": "ask"}

COMMAND_TOOLS = {"run_command"}
WRITE_TOOLS = {"write_file", "edit_file", "write_to_file", "replace_file_content"}
READ_TOOLS = {"read_file", "view_file"}
WEB_TOOLS = {"search_web", "read_url_content"}
# Tools without a permission in the CLI policy: the CLI never asks about them.
QUIET_TOOLS = {"ask_question", "manage_task", "invoke_subagent", "define_subagent", "manage_subagents", "send_message"}
# Shell constructs for which the CLI matches rules against the full command line only.
COMPLEX_COMMAND = re.compile(r"\$\(|`|<\(|>\(|\{[^}]*,[^}]*\}|[;&|\n]|[<>]&|/dev/(tcp|udp)/")


class Fallback(Exception):
    """A release to the terminal dialog with a logged reason."""

    def __init__(self, level, reason):
        super().__init__(reason)
        self.level = level
        self.reason = reason


def log(level, reason):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        try:
            with open(LOG) as f:
                lines = f.read().splitlines()
        except OSError:
            lines = []
        lines.append("%s %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), level, " ".join(str(reason).split())))
        tmp = "%s.%d" % (LOG, os.getpid())
        with open(tmp, "w") as f:
            f.write("\n".join(lines[-LOG_LINES:]) + "\n")
        os.replace(tmp, LOG)
    except OSError:
        pass


def resolve_failure():
    """Appends an "ok" line when the last line reports a failure."""
    try:
        with open(LOG) as f:
            lines = f.read().splitlines()
    except OSError:
        return
    if lines and lines[-1].split(" ", 2)[1:2] == ["failure"]:
        log("ok", "Approvals reach HerdrView again.")


def app_alive():
    try:
        return time.time() - os.path.getmtime(os.path.join(BASE, "alive")) < HEARTBEAT_MAX_AGE
    except OSError:
        return False


def read_object(path, missing):
    """JSON object in `path`; `missing` when the file does not exist; Fallback for any other problem."""
    try:
        with open(path) as f:
            value = json.load(f)
    except FileNotFoundError:
        return missing
    except (OSError, ValueError) as error:
        raise Fallback("failure", "Cannot read %s: %s" % (path, error))
    if not isinstance(value, dict):
        raise Fallback("failure", "%s is not a JSON object" % path)
    return value


def argument(args, *names):
    """First string argument among names. The CLI JSON-encodes CommandLine and toolSummary only."""
    for name in names:
        value = args.get(name)
        if isinstance(value, str):
            if name in ("CommandLine", "toolSummary") and value.startswith('"'):
                try:
                    decoded = json.loads(value)
                    if isinstance(decoded, str):
                        return decoded
                except ValueError:
                    pass
            return value
    return None


def inside(path, roots):
    if not path:
        return False
    path = os.path.realpath(path)
    for root in roots:
        root = os.path.realpath(root)
        if path == root or path.startswith(root.rstrip("/") + "/"):
            return True
    return False


def resource(name, args):
    """(permission action, rule target) of a tool call; (None, None) for a tool outside the policy."""
    if name in COMMAND_TOOLS:
        return "command", argument(args, "CommandLine")
    if name in WRITE_TOOLS:
        return "write_file", argument(args, "Path", "TargetFile")
    if name in READ_TOOLS:
        return "read_file", argument(args, "Path", "AbsolutePath")
    if name == "call_mcp_tool":
        return "mcp", "%s/%s" % (argument(args, "ServerName") or "", argument(args, "ToolName") or "")
    if name.startswith("mcp_"):
        return "mcp", name
    if name in WEB_TOOLS:
        url = argument(args, "Url", "url")
        return "read_url", (urlparse(url).hostname if url else None)
    return None, None


def words(command):
    try:
        return shlex.split(command)
    except ValueError:
        return command.split()


def command_matches(pattern, command):
    """True when a command rule matches under every documented reading; an ambiguous match counts as no match."""
    complex_command = COMPLEX_COMMAND.search(command) is not None
    if pattern.startswith("regex:"):
        expression = pattern[len("regex:"):]
        try:
            whole = re.fullmatch(expression, command.strip(), re.S) is not None
            if complex_command:
                return whole
            tokens, parts = expression.split(), words(command)
            per_word = len(tokens) <= len(parts) and all(
                re.fullmatch("(?:%s)" % t, w) for t, w in zip(tokens, parts)
            )
            return whole and per_word
        except re.error:
            return False
    if complex_command:
        return pattern.strip() == command.strip()
    rule, parts = words(pattern), words(command)
    return bool(rule) and parts[: len(rule)] == rule


def path_matches(pattern, path, roots):
    if not path:
        return False
    target = os.path.realpath(path)
    bases = [pattern] if os.path.isabs(pattern) else [os.path.join(r, pattern) for r in roots]
    for base in bases:
        base = os.path.realpath(base)
        if target == base or target.startswith(base.rstrip("/") + "/"):
            return True
    return False


def rule_matches(rule, action, target, roots):
    match = re.fullmatch(r"(\w+)\((.*)\)", rule.strip(), re.S)
    if not match or match.group(1) != action:
        return False
    pattern = match.group(2).strip()
    if pattern == "*":
        return True
    if target is None:
        return False
    if action == "command":
        return command_matches(pattern, target)
    if action in ("read_file", "write_file"):
        return path_matches(pattern, target, roots)
    if action == "mcp":
        server, _, tool = pattern.partition("/")
        if target.startswith("mcp_"):
            return target == "mcp_%s_%s" % (server, tool) or (tool == "*" and target.startswith("mcp_%s_" % server))
        return target == pattern or (tool == "*" and target.split("/")[0] == server)
    if action == "read_url":
        return target == pattern or target.endswith("." + pattern)
    return False


def forwards(hook, mode, settings):
    """True when the CLI would ask the user about this call in `mode` with `settings`.

    Order of the CLI policy: deny and ask rules (Deny > Ask > Allow); the strict tool permission; allow rules; mode
    and tool-permission defaults. A deny or ask match is released: the CLI denies or asks in the terminal whatever
    the app answers.
    """
    call = hook.get("toolCall") or {}
    name = call.get("name") or ""
    args = call.get("args") if isinstance(call.get("args"), dict) else {}
    roots = [p for p in hook.get("workspacePaths") or [] if isinstance(p, str)]
    permissions = settings.get("permissions") if isinstance(settings.get("permissions"), dict) else {}
    tool_permission = settings.get("toolPermission") or "request-review"
    action, target = resource(name, args)

    def ruled(key, *actions):
        rules = [r for r in permissions.get(key) or [] if isinstance(r, str)]
        return any(rule_matches(r, a, target, roots) for r in rules for a in actions)

    if action is None:
        return name not in QUIET_TOOLS
    # Write allow implies read allow; read deny implies write deny.
    if ruled("deny", action, *(["read_file"] if action == "write_file" else [])) or ruled("ask", action):
        return False
    if tool_permission == "strict":
        return True
    if ruled("allow", action, *(["write_file"] if action == "read_file" else [])):
        return False
    if action == "command":
        if tool_permission == "always-proceed" or mode == "auto":
            return False
        sandbox = settings.get("enableTerminalSandbox") in (True, "on")
        return not (tool_permission == "proceed-in-sandbox" and sandbox)
    nonworkspace = settings.get("allowNonWorkspaceAccess") is True
    if action == "write_file":
        if inside(target, roots):
            return mode not in ("accept-edits", "auto")
        return not (mode == "auto" and nonworkspace)
    if action == "read_file":
        return not (inside(target, roots) or mode == "auto" or nonworkspace)
    return tool_permission != "always-proceed"


def validated(hook):
    """Conversation ID of a PreToolUse input; Fallback when the input lacks what forwards() reads."""
    call = hook.get("toolCall")
    if not isinstance(call, dict) or not isinstance(call.get("name"), str) or not call["name"]:
        raise Fallback("failure", "Hook input has no toolCall name")
    if "args" in call and not isinstance(call["args"], dict):
        raise Fallback("failure", "Hook input toolCall args is not an object")
    paths = hook.get("workspacePaths", [])
    if not isinstance(paths, list) or not all(isinstance(p, str) for p in paths):
        raise Fallback("failure", "Hook input workspacePaths is not a list of paths")
    conversation = hook.get("conversationId")
    if not isinstance(conversation, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", conversation):
        raise Fallback("failure", "Hook input has no usable conversationId")
    return conversation


def status_of(conversation):
    path = os.path.join(BASE, "status", conversation + ".json")
    deadline = time.time() + STATUS_WAIT
    while True:
        status = read_object(path, None)
        if status is not None:
            return status
        if time.time() >= deadline:
            raise Fallback(
                "failure",
                "No statusline captured for this conversation, so the mode is unknown; check Statusline capture in "
                "Settings > Integrations > Antigravity and logs/statusline.log",
            )
        time.sleep(POLL)


def ask_app(hook):
    request_id = str(uuid.uuid4())
    requests = os.path.join(BASE, "requests")
    request_path = os.path.join(requests, request_id + ".json")
    response_path = os.path.join(BASE, "responses", request_id + ".json")

    def cleanup():
        for path in (request_path, response_path):
            try:
                os.remove(path)
            except OSError:
                pass

    def terminated(signum, _):
        cleanup()
        log("info", "Hook stopped by signal %d before HerdrView answered" % signum)
        print(json.dumps(FALLBACK))
        sys.exit(0)

    signal.signal(signal.SIGTERM, terminated)
    signal.signal(signal.SIGINT, terminated)
    try:
        try:
            os.makedirs(requests, exist_ok=True)
            request = {
                "id": request_id, "created": time.time(), "pid": os.getpid(),
                "pane": os.environ.get("HERDR_PANE_ID"), "hook": hook,
            }
            tmp = request_path + ".tmp"
            with open(tmp, "w") as f:
                json.dump(request, f)
            os.replace(tmp, request_path)
        except OSError as error:
            raise Fallback("failure", "Cannot write the approval request: %s" % error)
        deadline = time.time() + WAIT
        while time.time() < deadline:
            if os.path.exists(response_path):
                output = read_object(response_path, None)
                if output is None or not output.get("decision"):
                    raise Fallback("failure", "HerdrView answered without a decision")
                return output
            if not app_alive():
                raise Fallback("info", "HerdrView quit before it answered")
            time.sleep(POLL)
        raise Fallback("info", "HerdrView did not answer within %d s" % WAIT)
    finally:
        cleanup()


def main(stdin):
    try:
        hook = json.loads(stdin)
    except ValueError as error:
        raise Fallback("failure", "Hook input is not JSON: %s" % error)
    if not isinstance(hook, dict):
        raise Fallback("failure", "Hook input is not a JSON object")
    if hook.get("hookEventName") != "PreToolUse":
        return {}
    conversation = validated(hook)
    # The statusline omits cycle_mode in the default mode.
    mode = status_of(conversation).get("cycle_mode") or "default"
    if not forwards(hook, mode, read_object(SETTINGS, {})):
        resolve_failure()
        return POLICY
    if not app_alive():
        raise Fallback("info", "HerdrView is not running")
    resolve_failure()
    return ask_app(hook)


if __name__ == "__main__":
    try:
        result = main(sys.stdin.read())
    except Fallback as fallback:
        log(fallback.level, fallback.reason)
        result = FALLBACK
    except Exception as error:
        log("failure", "Hook error %s: %s" % (type(error).__name__, error))
        result = FALLBACK
    print(json.dumps(result))
