# Antigravity CLI Integration Research

Verified against Antigravity CLI (`agy`) 1.5.24 (Homebrew cask `antigravity-cli`, binary `/opt/homebrew/Caskroom/antigravity-cli/1.5.24,5270640559783936/antigravity`) and Herdr in an isolated named session (`docs/research/test-isolation.md`) on macOS, 2026-12-04.
No fake model provider exists (models are Google-hosted), so live checks used the real login with five trivial prompts; everything else is static evidence: help output, binary strings and embedded protobuf descriptors, the bundled skills under `~/.gemini/antigravity-cli/builtin/`, and the docs at `antigravity.google/docs/*.md` (index `antigravity.google/llms.txt`).
Captured traffic, trimmed and redacted (no tokens, no email): `Tests/AntigravityKitTests/Fixtures/`.

## 1. Lab Setup

| Item | Value |
| --- | --- |
| Herdr | Session `agytest` via `herdr` with `HERDR_SOCKET_PATH`; the user server untouched |
| Settings | Session-only `--settings <lab>/settings.json`: `trustedWorkspaces` (lab workspace), `title` and `statusLine` commands that record stdin and environment; the real `~/.gemini/antigravity-cli/settings.json` unchanged (checksum before and after) |
| Hooks | Workspace file `<lab>/ws/.agents/hooks.json` with every event; nothing written to `~/.gemini/config` |
| Herdr integration | `herdr integration install antigravity-cli` with `HOME` set to a throwaway directory only |
| Model | `--model gemini-4-hydrogen-low`; server answered HTTP 503 "No capacity available" for minutes at a time, the TUI retries up to 9 times |
| Auto-update | Homebrew wrapper sets `AGY_CLI_DISABLE_AUTO_UPDATE=true` |
| Prompt via Herdr | `pane send-text`, then `send-keys Enter` in a later call; `send-keys shift+tab` cycles the agent mode |
| Not started | `agy remote-control` (registers a device with Google, see Q1) |

## 2. Surfaces

| Surface | Kind | Attaches to a TUI conversation | Notes |
| --- | --- | --- | --- |
| In-process language server | Connect protocol (JSON or protobuf) over HTTP and gRPC on localhost, random ports | Yes, the TUI itself serves it | Every `agy` process, TUI included, runs one; CSRF header required |
| `agy acp` | Agent Client Protocol v1, JSON-RPC over stdio | No | Own process, own sessions; `session/load` of a conversation open in a TUI is a second writer |
| `agy -p --output-format stream-json` | Headless JSON lines | No | One process per run; `--resume` continues stored conversations |
| `agy remote-control` | Google relay to `antigravity.google.com` | Yes, through Google | Registers an instance with Google; no local client API |
| Hooks | Synchronous commands per event | Same process | Events, blocking `PreToolUse` decision, no live text |
| Status line and title commands | Command per state change (throttled 300 ms) | Same process | Session JSON on stdin |
| Files | SQLite (protobuf blobs) and JSONL transcripts | Read-only | `~/.gemini/antigravity-cli/` |

## 3. Transport: Language Server

| Item | Value |
| --- | --- |
| Ports | Log `~/.gemini/antigravity-cli/log/cli-<timestamp>.log` (one per process, symlink `cli.log` to the newest): "Starting language server process with pid N", then "listening on random port at P for HTTPS (gRPC)" and "P+1 for HTTP"; `lsof -a -p <pid> -iTCP -sTCP:LISTEN` agrees |
| Binding | `localhost` only |
| Protocol | Connect: unary `POST /<package.Service>/<Method>` with `Content-Type: application/json`, `Connect-Protocol-Version: 1`; server streams with `application/connect+json` and 5-byte envelopes (flags, big-endian length) |
| Auth | Header `x-antigravity-csrf-token`; missing: 401 "missing CSRF token"; wrong: 401 "invalid CSRF token"; unknown path: 404 |
| Server token | Random per process, never written to disk in TUI mode (no discovery file observed); `ANTIGRAVITY_SERVER_CSRF_TOKEN` in the environment of `agy` sets it (verified: a TUI started with a known value accepted that value on every method tried) |
| Scoped token | Agent shell commands get `ANTIGRAVITY_LS_ADDRESS` (`localhost:<http port>`), `ANTIGRAVITY_CSRF_TOKEN`, `ANTIGRAVITY_CONVERSATION_ID`, `ANTIGRAVITY_PROJECT_ID`; the token is scoped to principal `run_command` (log "[LS Auth Telemetry] Scoped token RPC called ... enforcement_enabled=true") |
| Scoped token allowed | `ListConversations`, `GetStatus`, `GetAvailableModels`, `RetrieveUserQuotaSummary`, `GetAllCascadeTrajectories`, `GetCascadeTrajectorySteps`, `StreamAgentStateUpdates`, `SendUserCascadeMessage`, `CancelCascadeInvocation` |
| Full token | `ANTIGRAVITY_SERVER_CSRF_TOKEN` value: all of the above plus `HandleCascadeUserInteraction` (verified) |
| Scoped token denied | `HandleCascadeUserInteraction`: 403 `procedure ... is not allowed for principal "run_command"` |
| Hook, status line, title environment | No language server address or token; only `ANTIGRAVITY_CONVERSATION_ID` (hooks) and `HERDR_*` |
| Services | `product.v1.ConversationService` (documented in the bundled skill `builtin/skills/conversations/SKILL.md`: Create, List, Get, Update, Delete); `exa.language_server_pb.LanguageServerService` (undocumented; method list from binary strings) |
| Other processes | A language server answers `ListConversations` and `StreamAgentStateUpdates` for conversations owned by another process from disk, with stale run state (`IDLE` while the owner was running) |

## 4. Questions And Findings

### Q1 Surfaces: Language Server Verified, Others Source Read

- **Language server (verified).** From outside the TUI process: `StreamAgentStateUpdates {conversationId, subscriberId}` streams a snapshot (all steps) and then live updates; `SendUserCascadeMessage {cascadeId, items:[{text}]}` started a turn the TUI rendered as if typed; `CancelCascadeInvocation {cascadeId}` interrupted a pending approval and the TUI printed "Answered from another device" and "Interrupted".
- Stream update fields: `status` (`CASCADE_RUN_STATUS_IDLE`, `RUNNING`), `mainTrajectoryUpdate.stepsUpdate {indices, steps}`, `turnsUpdate`, `activeHook {hookType, hookName}`, `contextWindowUsage {estimatedTokensUsed, maxContextTokens, tokenGroups}`, `fullyIdle`, `artifactSnapshotsUpdate`.
- Steps: `type` (`CORTEX_STEP_TYPE_USER_INPUT`, `PLANNER_RESPONSE`, `RUN_COMMAND`, `GENERIC`, `ERROR_MESSAGE`, ...), `status` (`GENERATING`, `WAITING`, `DONE`, `ERROR`), `metadata.toolCall {id, name, argumentsJson}`, `metadata.modelUsage`, `plannerResponse {response, thinking...}`, `requestedInteraction`.
- Live text: `PLANNER_RESPONSE` steps arrive repeatedly with status `GENERATING` and the full text so far; the reply was two tokens, so delta cadence on long replies is unverified.
- Approval request: step status `WAITING` with `requestedInteraction.permission {resource{action:"command", target}, suggestedPersistPattern, reason, actionDescription}`; the TUI shows the same prompt (options: once, this conversation, persist to settings, cancel).
- Approval answer (verified, full token): `HandleCascadeUserInteraction {cascadeId, interaction{trajectoryId, stepIndex, permission{allow:true}}}` ran the command; the TUI closed its prompt with "Answered from another device".
  `conversationId` in place of `cascadeId` fails with "conversation id is required".
  Further `permission` fields from the embedded descriptor: `scope`, `editedTarget`, `persistGrants`, `userDenyInstruction`; other interaction kinds: `elicitation`, `askQuestion`, `runCommand`, browser actions.
- **ACP (source read).** `agy acp`: `Antigravity ACP Server`, protocol version 1; `session/new`, `load`, `resume`, `list`, `close`, `fork` (1.5.23), `set_model`, `set_mode`, `set_config_option` (model, thinking level Low to Max); permission requests; questions as elicitation forms; slash commands; prompting during a turn steers.
  `session/list` hides sessions of other clients.
  Changelog 1.5.23: an advisory banner appears "when the same conversation is already open in another CLI instance ... pointing at /fork so two sessions no longer interleave writes into one trajectory"; presence locks `presence/<id>.lock` (held as open file) back this.
  ACP therefore runs its own conversations and cannot follow a TUI.
- **Remote control (docs, strings; not started).** Per process (`/remote-control`, `--remote-control`) or as a daemon (`agy remote-control start` installs a LaunchAgent and registers a device name).
  It registers an instance with Google and pairs through `antigravity.google.com/r/<instance>?p=c%2F<conversation>`; transport is a reverse tunnel plus WebRTC (`MeshClient`, ICE, TURN, Google signaling, header `X-Jetski-Remote-Control-Transport`); requires an account flag.
  Docs: live two-way sync, approvals and questions answerable from either side, settings not changeable remotely.
  No local endpoint for third-party clients; the browser view speaks the same language server API through the tunnel.
- **stream-json (docs).** Events `init`, `step_update` (`conversation_id`, `step_index`, `state`, `step_type`, `tool_name`, `text_delta`, `usage`, `tool_info`, `subagent_info`) and `result`; input lines `{"event":"user","message":{"content":...}}`; separate process.
- **Hooks (verified).** Global `~/.gemini/config/hooks.json`, workspace `.agents/hooks.json`; events `SessionStart`, `PreInvocation`, `PostInvocation`, `PreToolUse`, `PostToolUse`, `Stop`; stdin camelCase JSON (`conversationId`, `rootConversationId`, `transcriptPath`, `artifactDirectoryPath`, `modelName`, `lastUserInput`, `toolCall {id, name, args}`, `stepIdx`, `result`, `terminationReason`, `fullyIdle`).
  `PreToolUse` output decides: `{}` (no `decision`) denied the tool call ("tool call denied by pre-tool hook"); `{"decision":"ask"}` ran without a prompt in Auto mode and showed the normal approval prompt with the hook `reason` in Default mode; `{"decision":"allow"}` in Default mode still showed the normal terminal dialogs for a file creation and an edit (`allow` hands the call to the CLI policy); `{"decision":"auto_approve"}` ran a read and `ls -l` without a dialog.
  HerdrView end to end (Default mode, isolated Herdr session): Allow (`auto_approve`) ran `echo one > one.txt` without a terminal dialog; Deny (`deny` with `reason`) blocked `echo two > two.txt`, the CLI marked the call failed and the model quoted the reason ("denied by the pre-tool hook (The user denied this tool call in HerdrView.)"); a malformed hook input logged `failure Hook input workspacePaths is not a list of paths`, the chat showed "Approvals go to the terminal: ..." and the next forwarded call cleared the notice.
  Split fallback (`ask` for forwarded calls without app answer, `allow` for calls not forwarded), two live runs in the lab:
  without `agentMode` in the session settings the CLI started in Auto mode in the trusted lab workspace (statusline `cycle_mode` `auto`); a workspace file creation was not forwarded, the hook answered `allow` without a log line, and the CLI wrote the file without a dialog.
  With `"agentMode": ""` in the session settings (Default mode; the value `default` is rejected as "unrecognized value") and no app heartbeat, the same file creation was forwarded, the hook printed `{"decision": "ask"}` and logged `info HerdrView is not running`, and the terminal showed the normal dialog "Allow creation of this file?"; Esc cancelled the call and no file was written.
  Conflict: the builtin `skills/agy-customizations/docs/hooks.md` of 1.5.24 describes `allow` as "Automatically allow the tool execution" and lists no `auto_approve`; the live result above, the web `hooks.md` ("`allow`: ... delegating to the next hook or default policy"; "`auto_approve`: automatically approves the tool call when the default policy would otherwise prompt") and the 1.5.24 changelog ("a `PreToolUse` hook returning `auto_approve`") agree with each other, not with the builtin file.
  The decision is recorded on the step as `metadata.preToolHookResults`.
- **Herdr integration (script run from the lab workspace hooks; installed into a fake home only).** `herdr integration install antigravity-cli` writes `~/.gemini/config/hooks/herdr-agent-state.sh` (integration `antigravity_cli`, version 4) and a `herdr` entry in `~/.gemini/config/hooks.json` for `PreInvocation` only; the script calls `pane.report_agent_session` with `source` `herdr:antigravity_cli`, `agent` `agy`, the conversation id and the transcript path.
  Installation requires an existing `~/.gemini/config`; the user home has none, so the integration is not installed.
- **Storage (verified).** `conversations/<id>.db` (SQLite WAL; `steps` table with protobuf payloads), `conversation_summaries.db` (titles, previews, FTS5), `brain/<id>/.system_generated/logs/transcript.jsonl` and `transcript_full.jsonl` (JSON lines `{step_index, source, type, status, created_at, content, tool_calls, model, *_tokens, error}`), `presence/<id>.lock`, `cache/last_conversations.json` (cwd to last conversation), `history.jsonl` (prompt history with conversation id).
  Opening the live databases with `sqlite3 -readonly` fails (error 14, WAL); copies work.
- **Verdict.** Only the language server of the TUI process gives live streaming, approvals, questions and settings for a conversation the user started in a pane.

### Q2 Pane To Conversation: Verified With The Integration Script Run From Workspace Hooks

- Without the integration Herdr reports `agent` `agy` and `agent_status` from screen detection (`working` during the retry spinner), no `agent_session`.
- With the integration, `agent_session` follows the first prompt (`PreInvocation`); before the first prompt no conversation exists (status line `conversation_id` empty).
- Terminal title: unchanged by default; a `title` command receives `conversation_id` and its output becomes the pane title (Herdr `terminal_title` `agy <id>` in the lab).
- Process side: the pane process tree gives the `agy` pid; pid to port from the per-process log or `lsof`; `ListConversations` on that port returns all stored conversations, so the active one comes from the stream of the pane conversation id or from `cache/last_conversations.json` (cwd).
- Status line `transcript_path` points to `~/.gemini/antigravity/brain/...` (without `-cli`), which does not exist; hooks give the correct `transcript_full.jsonl` path.

### Q3 Feature Map: Verified Where Marked, Otherwise Source Read

| AgentKit | Antigravity (language server) | Evidence |
| --- | --- | --- |
| `conversation()` | `StreamAgentStateUpdates` snapshot plus updates; history pages via `GetCascadeTrajectorySteps {cascadeId}` | Verified |
| `userPrompt`, `assistantText` | `USER_INPUT` step `userInput`; `PLANNER_RESPONSE` `plannerResponse.response` | Verified |
| `reasoning` | `plannerResponse` thinking fields (`thinkingSignature`; text fields per descriptor) | Source read |
| `tool` | Step types (`RUN_COMMAND`, `GENERIC` with `metadata.toolCall`) | Verified for commands |
| `appendText` | Repeated `GENERATING` snapshots of the step | Verified, cadence unverified |
| `AgentRequest.approval` | `WAITING` step with `requestedInteraction.permission`; answer `HandleCascadeUserInteraction` (full token only) | Verified |
| `AgentRequest.questions` | `requestedInteraction.askQuestion` / `elicitation` | Source read |
| `AgentRequest.plan` | Plan mode artifacts and review (`artifact_review_mode`) | Source read |
| `send` | `SendUserCascadeMessage` | Verified |
| Steer, queue | `delivery_strategy` on `SendUserCascadeMessage`; `DeleteQueuedUserInputStep` | Source read |
| `interrupt` | `CancelCascadeInvocation` (also `CancelCascadeSteps`, `ForceStopCascadeTree`) | Verified |
| `rewind` | `RevertToCascadeStep`, `GetRevertPreview`; TUI `/rewind` | Source read |
| Compaction | `/compact` | Docs |
| Subagents | Status line `subagents[]`; `has_subtrajectory` steps; `subagent_info` in stream-json | Docs, schema |
| Model | `GetAvailableModels` (model map with display names, disabled flags, plan tags); `agy models` lists 4 Gemini 4 Hydrogen ids (low, medium, high, xhigh) | Verified |
| Effort | Part of the model id; `--effort low|medium|high|xhigh|max` | Docs |
| Mode | default, accept-edits, auto, plan (Shift+Tab, `--mode`, setting `agentMode`); status line `cycle_mode` (omitted in default) | Verified in TUI |
| Setting change from outside | Candidates `UpdateAgentConfig`, `config_overrides` on `SendUserCascadeMessage`; `GetAgentConfig` is unimplemented locally (501) | Source read |
| Context | Stream `contextWindowUsage`; status line `context_window` | Verified |
| Usage | `RetrieveUserQuotaSummary` (buckets with `remainingFraction`, `resetTime`); `agy usage --json`; status line `quota` | Verified |
| Slash commands | `GetSlashCommands` (needs a resolved model config, 500 without); docs list `/compact`, `/fork`, `/rewind`, `/model`, `/effort`, `/permissions`, `/plan`, `/context`, `/usage` and more | Partly |
| Status | Stream `status`, `fullyIdle`; status line `agent_state` (idle, working, tool_use, reviewing, ...), `tool_confirmation_pending`, `pending_input_count` | Verified |

### Q4 Stability And Versioning: Docs And Source Read

- `ConversationService` (`product.v1`) is documented for agents inside `agy` through the bundled skill; methods beyond it are internal.
- `LanguageServerService` (`exa.language_server_pb`) is the internal IDE and Remote Control API inherited from Windsurf and Cascade; no published schema, no version negotiation; `GetAgentConfig` and `ListAvailableModels` already answer "unimplemented: local".
- Scoped tokens are new (flag `enable-scoped-csrf-tokens`); the allowed method set may shrink.
- ACP is an open protocol (version 1) and the stablest surface, but owns its sessions.
- Hooks, status line and title payloads are documented and versioned with the CLI docs.
- Release cadence: about weekly (1.5.23 to 1.5.24 changelog); the wrapper disables auto-update, Homebrew updates the cask.

### Q5 Recommendation

- **Decided (user): option 3, hooks plus transcript**, implemented in `AntigravityKit`; the language-server client below was not built (`docs/decisions.md`).
- **Approach: `AntigravityKit` client of the TUI language server**, behind `AgentKit` like `CodexKit`: per pane, find the `agy` pid, port and conversation id, subscribe with `StreamAgentStateUpdates`, map steps to items and requests, send with `SendUserCascadeMessage`, interrupt with `CancelCascadeInvocation`.
- **Blocker: the full CSRF token.** The TUI never publishes its token. Options, best first:
  1. The app supplies `ANTIGRAVITY_SERVER_CSRF_TOKEN` to `agy` (a secret generated and stored by the app; exported from the user shell configuration or set by a wrapper the integration installs); verified to work; gives every method.
  2. Scoped token captured from an agent shell: works for stream, send and cancel, not for approvals; needs a tool run per conversation, so not practical.
  3. Read-only fallback without a token: `transcript.jsonl` tail, status line JSON, Herdr screen state; approvals through a blocking `PreToolUse` hook bridge (like Claude Code) or the terminal.
- **Capabilities with option 1:** live items and text, approvals, prompt, interrupt, model catalog, context and quota (verified); questions, steer and queue, rewind (source read).
- **Losses:** setting changes from outside are unverified (Remote Control docs say settings cannot be changed remotely, so the TUI may own them; fallback: pane keys `shift+tab`, `/model`, `/effort`); internal API may change in any release; ACP features (fork) only through the TUI.
- **Effort:** similar to `CodexKit` minus the transport complexity (plain HTTP and Connect JSON); hand-written `Codable` types for steps and updates are the bulk.

## 5. Design Consequences (Option 3, Built)

- Conversation from `transcript_full.jsonl` (whole steps), status and mode from the captured statusline JSON, conversation id from the Herdr `agent_session`.
- Approvals through a blocking `PreToolUse` hook bridge; the terminal shows no dialog while the hook waits, so the hook forwards only calls the CLI policy asks about (Section 6) and releases every other call with `allow`.
- A forwarded call without an app answer (app not running, timeout, app release, bridge failure) and any failure before the forward decision get `ask`: the terminal dialog appears under both readings of `allow` (Section 4, Hooks).
- Every fallback of the hook to the terminal carries its reason in `logs/hook.log`; the app shows a logged failure in setup and as a chat notice.
- Controls through pane input: prompt text, Esc, `/effort <level>`, Shift+Tab; each change confirmed from the statusline.

## 6. Permission Policy (Source Read)

From `antigravity.google/docs/permissions.md`, `sandbox.md`, `modes.md` and `settings.md` (fetched 2026-12-04); mirrored by `forwards()` in `hooks/herdr-view-agy-hook.py` and tested in `AgyHookScriptTests`.
Live: only the Default mode dialogs for writes and edits (Section 4, Hooks); everything else in this table is source read.

| Step | Rule |
| --- | --- |
| Rule order | Deny, then Ask, then Allow; a write deny also needs the read deny check (read deny implies write deny), a read allow also accepts a write allow |
| `toolPermission` | `strict` asks for every call without a deny or ask match; `always-proceed` runs commands, MCP and web calls; `proceed-in-sandbox` runs commands while `enableTerminalSandbox` is on; `request-review` (default) asks |
| Commands | Auto mode runs them; prefix rules match word-wise (shell words); a command with substitution, process substitution, brace lists, chaining, background or network redirects matches only an exact full-line rule |
| `regex:` rules | The docs give two readings (full-line match; prefix match per shell word); the hook releases only when both readings match |
| Writes | Inside `workspacePaths`: ask in Default mode, run in accept-edits and Auto mode; outside: ask unless Auto mode with `allowNonWorkspaceAccess` |
| Reads | Inside `workspacePaths`: run; outside: ask unless Auto mode or `allowNonWorkspaceAccess` |
| MCP, web | Ask unless `always-proceed` |
| Questions, tasks, subagents | No permission check |

## 7. Not Verified

- Questions (`askQuestion`, elicitation), plan mode review, subagents, rewind, compaction on the wire.
- Live text cadence for long replies; `delivery_strategy` steer and queue semantics.
- Changing model, effort or mode from outside the TUI.
- ACP and stream-json traffic (docs only; no fixture).
- The Herdr integration installed in a real gemini home (the lab ran its script from workspace hooks; `herdr integration install` ran against a fake home only).
- Remote Control (registers a device with Google; not started).
- The permission policy beyond Default mode writes and edits (Section 6), and the MCP and URL argument names beyond the recorded tool calls.
