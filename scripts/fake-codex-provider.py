#!/usr/bin/env python3
"""Fake OpenAI Responses API for Codex CLI: scripted replies, no account, no network.

Codex sends every model turn as `POST <base_url>/responses` and reads a server-sent event (SSE) stream back.
This server answers that request from directives in the newest user message, so integration tests and e2e checks
drive Codex deterministically.
Evidence and the captured app-server traffic: docs/research/codex.md.

Run (Python 3 standard library only):
    python3 -I scripts/fake-codex-provider.py [--port 0] [--port-file FILE] [--log FILE] [--review timeout|deny]
Port 0 picks a free port; the chosen port goes to stdout ("listening <port>") and to --port-file.
--log appends one JSON line per request (path, body) for later inspection.
--review answers auto-review requests (`approvals_reviewer = "auto_review"`): `deny` denies every action, `timeout`
sends no verdict for 10 s (set `timeout_ms = 1000` below `[auto_review]`).

Codex configuration ($CODEX_HOME/config.toml of a throwaway CODEX_HOME):
    model = "mock-model"
    model_provider = "fake"
    approval_policy = "on-request"
    sandbox_mode = "workspace-write"
    [model_providers.fake]
    name = "fake"
    base_url = "http://127.0.0.1:<port>/v1"
    wire_api = "responses"
    request_max_retries = 0
    stream_max_retries = 0
    supports_websockets = false

Directives (newest user message; the first matching prefix wins, case-sensitive):
    cmd: <shell>         exec_command with sandbox_permissions=require_escalated; triggers a command approval
                         under approval_policy "on-request"
    exec: <shell>        exec_command without escalation; runs in the sandbox, approval only under "untrusted"
    patch: <path> <text> apply_patch adding file <path> with one line <text>; triggers a file-change approval
                         outside the writable roots, or always under "untrusted"
    ask: <question>      request_user_input with two options; Codex offers the tool in Plan collaboration mode only
    think: <text>        reasoning item (streamed summary deltas), then the reply <text>
    slow: <seconds>      streams 20 text deltas spread over <seconds>; window for turn/steer and turn/interrupt
    stream: <words> <seconds>
                         streams a Markdown reply of <words> words (paragraphs, list, code block) as one delta per
                         word spread over <seconds>, as models stream; load for the live reply row
    title prompt         reply "Fake task title" (Codex asks for a thread title after the first user message)
    anything else        reply "echo: <message>", streamed as three deltas
After a tool call, the follow-up request carries the tool output; the reply is then "tool done: <last non-empty output line>".
"""

import argparse
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

_counter = 0
_counter_lock = threading.Lock()
_log_lock = threading.Lock()


def next_id(prefix):
    global _counter
    with _counter_lock:
        _counter += 1
        return f"{prefix}_{_counter}"


def message_text(item):
    content = item.get("content")
    if isinstance(content, str):
        return content
    return "".join(part.get("text", "") for part in content or [] if isinstance(part, dict))


def newest_user_text(items):
    for item in reversed(items):
        if item.get("type") in (None, "message") and item.get("role") == "user":
            text = message_text(item)
            # Codex prepends context messages (environment, instructions) as user items wrapped in tags.
            if not text.lstrip().startswith("<"):
                return text.strip()
    return ""


def tool_names(body):
    names = {}
    for tool in body.get("tools") or []:
        name = tool.get("name")
        if name:
            names[name] = tool.get("type")
    return names


def usage(input_tokens=1000, output_tokens=50):
    return {
        "input_tokens": input_tokens,
        "input_tokens_details": {"cached_tokens": 0},
        "output_tokens": output_tokens,
        "output_tokens_details": {"reasoning_tokens": 0},
        "total_tokens": input_tokens + output_tokens,
    }


class Stream:
    """Writes Responses API SSE events in the framing Codex parses (`event:` line, `data:` line, blank line)."""

    def __init__(self, handler):
        self.handler = handler
        self.response_id = next_id("resp")

    def send(self, event):
        payload = f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode()
        self.handler.wfile.write(payload)
        self.handler.wfile.flush()

    def created(self):
        self.send({"type": "response.created", "response": {"id": self.response_id}})

    def completed(self):
        self.send({"type": "response.completed", "response": {"id": self.response_id, "usage": usage()}})

    def text(self, text, chunks=3, delay=0.0):
        size = max(1, -(-len(text) // chunks))
        self.deltas(text, [text[start:start + size] for start in range(0, len(text), size)], delay)

    def deltas(self, text, deltas, delay=0.0):
        item_id = next_id("msg")
        self.send({
            "type": "response.output_item.added",
            "item": {"type": "message", "role": "assistant", "id": item_id, "content": []},
        })
        for delta in deltas:
            self.send({"type": "response.output_text.delta", "item_id": item_id, "delta": delta})
            if delay:
                time.sleep(delay)
        self.send({
            "type": "response.output_item.done",
            "item": {"type": "message", "role": "assistant", "id": item_id,
                     "content": [{"type": "output_text", "text": text}]},
        })

    def reasoning(self, summary):
        item_id = next_id("rs")
        self.send({"type": "response.output_item.added", "item": {"type": "reasoning", "id": item_id, "summary": []}})
        for word in summary.split(" "):
            self.send({"type": "response.reasoning_summary_text.delta", "item_id": item_id,
                       "delta": word + " ", "summary_index": 0})
        self.send({
            "type": "response.output_item.done",
            "item": {"type": "reasoning", "id": item_id,
                     "summary": [{"type": "summary_text", "text": summary}]},
        })

    def function_call(self, name, arguments, namespace=None):
        self.send({
            "type": "response.output_item.done",
            "item": {"type": "function_call", "id": next_id("fc"), "call_id": next_id("call"),
                     "name": name, "arguments": json.dumps(arguments), **({"namespace": namespace} if namespace else {})},
        })

    def custom_tool_call(self, name, tool_input):
        self.send({
            "type": "response.output_item.done",
            "item": {"type": "custom_tool_call", "id": next_id("ctc"), "call_id": next_id("call"),
                     "name": name, "input": tool_input},
        })


def respond(stream, body, review=None):
    items = body.get("input") or []
    stream.created()
    # The schema of the structured output tells a review from the turn of the agent.
    if review and "outcome" in json.dumps(body.get("text") or {}):
        if review == "timeout":
            time.sleep(10)
            return
        stream.text(json.dumps({"risk_level": "high", "user_authorization": "low", "outcome": "deny",
                                "rationale": "Fake provider denies."}), chunks=1)
        stream.completed()
        return
    last = items[-1] if items else {}
    # With `--review timeout` the agent repeats its command after every result, as an agent that retries.
    if review != "timeout" and last.get("type") in ("function_call_output", "custom_tool_call_output"):
        output = last.get("output")
        if isinstance(output, list):
            output = "".join(part.get("text", "") for part in output if isinstance(part, dict))
        lines = [line for line in str(output or "").splitlines() if line.strip()]
        stream.text(f"tool done: {lines[-1].strip() if lines else ''}")
        stream.completed()
        return

    text = newest_user_text(items)
    tools = tool_names(body)
    # Codex v2 delivers the child task as an agent message with a separate payload.
    if last.get("type") == "agent_message" and message_text(last).startswith("Message Type: NEW_TASK"):
        text = next((part["encrypted_content"] for part in last.get("content", [])
                     if part.get("encrypted_content", "").startswith("slow:")), "")
    if text.startswith("tool: collaboration.spawn_agent "):
        stream.function_call("spawn_agent", json.loads(text.split(" ", 2)[2]), namespace="collaboration")
    elif text.startswith("cmd:") or text.startswith("exec:"):
        escalated = text.startswith("cmd:")
        command = text.split(":", 1)[1].strip()
        arguments = {"cmd": command, "yield_time_ms": 1000}
        if escalated:
            arguments["sandbox_permissions"] = "require_escalated"
            arguments["justification"] = "Fake provider asks for approval."
        stream.function_call("exec_command" if "exec_command" in tools else "shell_command",
                             arguments if "exec_command" in tools else {"command": command})
    elif text.startswith("patch:"):
        rest = text.split(":", 1)[1].strip()
        path, _, line = rest.partition(" ")
        patch = f"*** Begin Patch\n*** Add File: {path}\n+{line or 'hello'}\n*** End Patch\n"
        kind = tools.get("apply_patch")
        if kind == "custom":
            stream.custom_tool_call("apply_patch", patch)
        elif kind == "function":
            stream.function_call("apply_patch", {"input": patch})
        else:
            stream.function_call("exec_command", {"cmd": f"apply_patch <<'EOF'\n{patch}EOF\n"})
    elif text.startswith("ask:"):
        question = text.split(":", 1)[1].strip() or "Proceed?"
        if "request_user_input" not in tools:
            stream.text("request_user_input is not offered in this collaboration mode")
        else:
            stream.function_call("request_user_input", {"questions": [{
                "id": "confirm", "header": "Confirm", "question": question,
                "options": [{"label": "Yes (Recommended)", "description": "Continue."},
                            {"label": "No", "description": "Stop."}],
            }]})
    elif text.startswith("think:"):
        stream.reasoning("Thinking about the request step by step.")
        stream.text(text.split(":", 1)[1].strip() or "thought")
    elif text.startswith("Generate a concise, single-line task title"):
        # Codex names new threads through an ephemeral side thread (threadSource "thread_title") with this prompt.
        stream.text("Fake task title", chunks=1)
    elif text.startswith("slow:"):
        try:
            seconds = float(text.split(":", 1)[1].strip() or "10")
        except ValueError:
            seconds = 10.0
        stream.text("".join(f"chunk{i} " for i in range(20)), chunks=20, delay=seconds / 20)
    elif text.startswith("stream:"):
        words, seconds = (text.split(":", 1)[1].split() + ["400", "20"])[:2]
        deltas = markdown_words(int(words))
        stream.deltas("".join(deltas), deltas, delay=float(seconds) / max(1, len(deltas)))
    else:
        stream.text(f"echo: {text}")
    stream.completed()


def markdown_words(count):
    """`count` words of Markdown as word deltas: paragraphs, then every fifth block a list or a code block."""
    deltas = []
    block = 0
    while len(deltas) < count:
        block += 1
        if block % 5 == 0:
            deltas += ["```swift\n"] + [f"let value{i} = compute({i}) " for i in range(8)] + ["\n```\n\n"]
        elif block % 5 == 3:
            deltas += [f"- item {i} of the list with **bold** text\n" for i in range(6)] + ["\n"]
        else:
            deltas += [f"word{len(deltas) + i} " for i in range(40)] + ["`code` and *emphasis*.\n\n"]
    return deltas[:count]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    log_path = None
    review = None

    def log_message(self, *args):
        pass

    def record(self, body):
        if not self.log_path:
            return
        with _log_lock, open(self.log_path, "a") as log:
            log.write(json.dumps({"time": time.time(), "method": self.command, "path": self.path, "body": body}) + "\n")

    def do_GET(self):
        self.record(None)
        if self.path.split("?")[0].endswith("/models"):
            self.reply_json(200, {"models": []})
        else:
            self.reply_json(404, {"error": {"message": f"fake provider: no route {self.path}"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        try:
            body = json.loads(raw or b"{}")
        except ValueError:
            body = {"unparsed": raw.decode(errors="replace")}
        self.record(body)
        if not self.path.split("?")[0].endswith("/responses"):
            self.reply_json(404, {"error": {"message": f"fake provider: no route {self.path}"}})
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            respond(Stream(self), body, self.review)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def reply_json(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--port-file")
    parser.add_argument("--log")
    parser.add_argument("--review", choices=["timeout", "deny"])
    args = parser.parse_args()
    Handler.review = args.review
    Handler.log_path = args.log
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    port = server.server_address[1]
    if args.port_file:
        with open(args.port_file, "w") as handle:
            handle.write(f"{port}\n")
    print(f"listening {port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
