# Antigravity CLI

Flock starts `agy acp` and negotiates Agent Client Protocol (ACP) version 1 over standard input and output.
Loading a conversation opens another writer if a terminal still owns the session.
In a test with Antigravity CLI 1.5.24, a second language server reported `IDLE` while the owner was running.

## Session Identity and Replay

- Antigravity can announce available commands before `session/new` returns the session ID.
- `AntigravityRuntime` buffers early `session/update` events and applies only events for the returned ID.
- `session/fork` activates the child without replaying history.
- Flock requires both fork and load capabilities, checks for a distinct child ID, and calls `session/load` on a fresh connection for the child.
- Replayed messages lack timestamps.
- Flock reads only the size of `~/.gemini/antigravity-cli/conversations/<id>.db` for saved session metadata.

## Settings and Requests

In 1.5.24, `agy acp` ignored `model` and `agentMode` in `settings.json` even for new sessions.
Flock uses `session/set_config_option` with options advertised by the running agent.

| Request | Reply |
| --- | --- |
| `session/request_permission` | Select the offered `optionId` even when labels repeat, or cancel if no options are usable |
| `elicitation/create` | Return typed form values, preserving booleans and numbers |

A prompt sent during another prompt can steer the same turn.
Unless the user promotes a queued prompt, Flock waits for all outstanding prompt responses before starting the next queued prompt.
A missing `stopReason` or malformed reply disconnects the session.

[AntigravityRuntimeTests](../../Tests/FlockKitTests/AntigravityRuntimeTests.swift) exercises replay, request handling, and failures with a simulated agent.
