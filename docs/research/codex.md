# Codex Integration Research

Live checks against Codex CLI 0.167.0 (aarch64-apple-darwin) and Herdr 0.9.5 on macOS, 2026-12-04; Q11 to Q13 against Codex CLI 0.177.4, 2026-12-15.
Each fact below is a live observation unless marked *source-read* (read in the `openai/codex` tree, not run) or *schema* (generated experimental schema only).
Every check ran with a throwaway `CODEX_HOME` and `HOME` under `/private/tmp`, model calls answered by `scripts/fake-codex-provider.py`, and Herdr in an isolated named session (`docs/research/test-isolation.md`).
Captured traffic, trimmed: `Tests/CodexKitTests/Fixtures/` (one JSON file per scenario, `messages` in wire order, `dir` `out` for app to daemon).
Source references point into the `openai/codex` tree at `codex-rs/`.

## 1. Lab Setup

| Item | Value |
| --- | --- |
| Model provider | `[model_providers.fake]` with `wire_api = "responses"`, `base_url = "http://127.0.0.1:<port>/v1"`, retries 0, `supports_websockets = false`; header of the fake provider script lists the full `config.toml` |
| Requests Codex sends | `POST /v1/responses` only (server-sent events back); no auth, no other endpoint |
| Account | None; `account/rateLimits/updated` carries nulls |
| Unknown model | `mock-model` yields one `warning` notification per turn (missing model metadata); harmless |
| Bundled model on the fake provider | After `thread/settings/update` to `gpt-6.1-sol`, requests carried no `tools` field, so tool directives cannot work; switch back to `mock-model` for tool tests |
| Daemon updater | On by default; disable with `$CODEX_HOME/app-server-daemon/settings.json` `{"updater":{"autoUpdateEnabled":false}}` before the first start |
| Network | The daemon fetches `github.com/openai/plugins.git` at start (no account involved) |
| Hook trust | Hooks added by `herdr integration install codex` need a one-time trust prompt in the TUI; trust is stored as `[hooks.state."<file>:session_start:0:0"] trusted_hash` in `config.toml` |
| Prompt via Herdr | `pane send-text` followed by `send-keys Enter` in the same instant leaves the text in the composer (TUI paste-burst detection); Enter in a separate, later call submits |

## 2. Transport

| Item | Value |
| --- | --- |
| Socket | `$CODEX_HOME/app-server-control/app-server-control.sock`, a symlink to `/private/tmp/codex-daemon-<uid>/<sha256 of the symlink path>` (keeps the real path under the 104-byte `sun_path` limit) |
| Permissions | Socket 0600 in a 0700 directory; a `.lock` file sits beside the socket |
| Framing | WebSocket over the Unix socket: HTTP upgrade `GET / HTTP/1.1` with `Host: localhost`, then one JSON-RPC message per text frame; client frames masked |
| JSON-RPC | No `jsonrpc` field in server messages; the server tolerates one from the client |
| `codex app-server proxy` | Copies raw bytes between stdio and the socket (`stdio-to-uds`), so a client behind the proxy still speaks WebSocket |
| Handshake | `initialize {clientInfo{name,title,version}, capabilities{experimentalApi:true}}`, then notification `initialized`; result `{userAgent, codexHome, platformFamily, platformOs}`; `remoteControl/status/changed` follows |
| Experimental schema | `codex app-server generate-json-schema --experimental --out <dir>` |
| Request ids | Server-to-client request ids (approvals, user input) count per connection from 0 |
| Shutdown | `codex app-server daemon stop`: clients get EOF without a WebSocket close frame; socket and symlink target removed |

## 3. Questions And Findings

### Q1 Second Client: Verified

- `thread/loaded/list` returns `{data:[threadId], nextCursor}` and lists a TUI thread before its first turn; `thread/list` (default params) omits that thread until the first turn.
- `thread/resume` of a TUI thread before its first user message fails with `-32600 "no rollout found for thread id"`; the TUI writes no rollout until then (`resume-before-first-turn.json`).
- `thread/resume` right after `thread/start` and a first `turn/start` can fail with "failed to read thread: thread-store internal error: failed to read session metadata <path>: rollout at <path> is empty" while the rollout file exists but holds nothing yet.
- `thread/turns/list` with `itemsView:"full"` returns each turn with its prompt and reply items (opt-in integration test `LiveDaemonTests`; the fake provider emits no reasoning, so reasoning in `full` is unverified).
- `thread/resume` result: `{thread{id, path, source, originator, threadSource, historyMode:"paginated", status, turns, ...}, model, modelProvider, cwd, approvalPolicy, approvalsReviewer, sandbox, reasoningEffort, collaborationMode{mode, settings{model, reasoning_effort, developer_instructions}}}`, followed by `thread/tokenUsage/updated` and `thread/goal/cleared`.
- Full-history hydration is deprecated: `thread/resume` and `thread/read` with turns emit `deprecationNotice` ("use `excludeTurns: true`, then page with `thread/turns/list` and `thread/items/list`"); `resume-full.json`, `resume-paged.json`.
- `thread/turns/list` pages newest turn first, `itemsView:"summary"` (reasoning omitted); `thread/items/list` pages oldest item first, entries `{turnId, item, startedAtMs, completedAtMs}`; both return `nextCursor` and `backwardsCursor`.
- TUI threads report `source:"vscode"`, `originator:"codex-tui"`, `threadSource:"user"`; embedded (`--no-daemon`) threads report `source:"cli"`.
- Every client receives `thread/started`, `thread/status/changed` and `thread/closed` for all threads without subscribing; item and turn events need `thread/resume` (subscription).
- Each first user message spawns an ephemeral title thread (`threadSource:"thread_title"`, `ephemeral:true`) that starts, runs and closes; filter by `threadSource`.
- Turn notifications seen: `turn/started`, `item/started`, `item/completed`, `item/agentMessage/delta {itemId, delta}`, `item/reasoning/summaryTextDelta {itemId, delta, summaryIndex}`, `item/commandExecution/outputDelta {itemId, delta}`, `turn/diff/updated`, `thread/tokenUsage/updated`, `thread/status/changed` (`active` with `activeFlags` such as `waitingOnApproval`, `idle`, `notLoaded`), `thread/readState/changed`, `account/rateLimits/updated`, `warning`, `turn/completed`.
- `turn/completed.turn.items` holds only the final `agentMessage` (`itemsView:"summary"`); keep items from `item/completed`.
- Item types seen: `userMessage` (`clientId` set by the TUI, null from the app), `agentMessage`, `reasoning {summary[], content[]}`, `commandExecution {command, cwd, processId, source, status, commandActions, aggregatedOutput, exitCode, durationMs}`, `fileChange {changes[{path, kind{type}, diff}]}`.
- Codex 0.177.4 with an OpenAI model (rollout of a live user session, read only): `AgentMessage` items carry `phase` (`commentary` mid-turn, `final_answer` for the closing message; the schema also lists `partial_answer` and says providers may omit it); the `item_completed` of a `SubAgentActivity` item (`kind` `completed`) came right before the one of the final answer, and `task_complete` 44 s after it.
- A command that outlives `yield_time_ms` keeps running after `turn/completed`: its later `outputDelta` and `item/completed` arrive after the turn ended, and output written before `item/started` arrives only in `aggregatedOutput` (`command-output-delta.json`).

### Q2 Approvals From Either Side: Verified

- Command approval: `item/commandExecution/requestApproval {threadId, turnId, itemId, reason, command, cwd, commandActions, proposedExecpolicyAmendment, availableDecisions:["accept", {"acceptWithExecpolicyAmendment":{...}}, "cancel"]}`; app answers `{"decision":"accept"}`.
- File change approval: `item/fileChange/requestApproval {threadId, turnId, itemId, reason, grantRoot}`; the diff is in the preceding `item/started` `fileChange`.
- User input (Plan mode only): `item/tool/requestUserInput {threadId, turnId, itemId, questions[{id, header, question, isOther, isSecret, options[{label, description}]}], isBlocking, autoResolutionMs}`; answer `{"answers":{"<questionId>":{"answers":["<label>"]}}}`.
- Whichever side answers first wins: the daemon sends `serverRequest/resolved {threadId, requestId}` to every client, and the TUI removes its prompt when the app answered.
- Answered from the app: command approval and user input; answered in the TUI: file change and user input (`approval-*.json`, `request-user-input.json`).
- No item represents the user-input tool call itself; only the request and the following agent reply appear.

### Q3 Turns From The App: Verified

- `turn/start {threadId, input:[{type:"text", text, text_elements:[]}]}` returns `{turn{id, status:"inProgress", itemsView:"notLoaded"}}`; the TUI renders the user message and the reply.
- `turn/steer {threadId, expectedTurnId, input}` returns `{turnId}`; the streaming `agentMessage` gets `item/started` but never `item/completed`, then a new sampling with the steer input follows in the same turn; the TUI shows the steer message.
- `turn/interrupt {threadId, turnId}` returns `{}`; `turn/completed` with `status:"interrupted"`, the open `agentMessage` stays orphaned; the TUI shows "Conversation interrupted".
- Typing into the pane through Herdr yields the same event stream with `userMessage.clientId` set (`turn-typed-in-pane.json`); the app API needs no Enter timing and returns the turn id.

### Q4 Settings: Verified

- `thread/settings/update {threadId, model?, effort?, approvalPolicy?, sandboxPolicy?, collaborationMode?}` returns `{}`, then `thread/settings/updated {threadId, threadSettings{cwd, approvalPolicy, approvalsReviewer, sandboxPolicy, model, modelProvider, serviceTier, effort, summary, collaborationMode, ...}}` to the clients.
- TUI footer follows model and effort ("GPT-6.1-Sol high") and Plan mode ("Plan mode (⇧tab to cycle)"); `/status` follows approval policy (`Workspace (Ask for approval)` for `on-request`, `Custom (workspace, never)` for `never`).
- Sandbox change takes effect on the next tool call (a patch outside the workspace then needed approval).
- `collaborationMode` needs `settings.model`; the daemon fills `developer_instructions` with the Plan mode prompt.
- `model/list` returns the catalog bundled with the CLI, not the provider models: `{data:[{id, model, displayName, description, hidden, supportedReasoningEfforts[{reasoningEffort, description}], defaultReasoningEffort, inputModalities, serviceTiers, isDefault, ...}]}`; efforts seen: low, medium, high, xhigh, max, ultra.

### Q5 Embedded TUI And Rollout Fallback: Verified

- `codex --no-daemon` runs an in-process server: its thread is absent from `thread/loaded/list` and present in `thread/list` with `source:"cli"`, `status notLoaded`.
- Detection rule: Herdr pane with `agent:"codex"` whose thread (from `agent_session`) is not in `thread/loaded/list`.
- *Source-read*: TUI falls back to embedded mode without `--no-daemon` on `--oss`, `--profile`, `-c` overrides (except `features.*` and `tui.fullscreen_transcript`), `--strict-config`, `--dangerously-bypass-hook-trust`, workload identity, `CODEX_EXEC_SERVER_URL`, or a failed optional attach (`tui/src/daemon_startup.rs`).
- Rollout: `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-<timestamp>-<threadId>.jsonl`, written per item during the turn (`rollout-embedded.jsonl`).
- Record types: `session_meta`, `turn_context`, `world_state`, `response_item` (`message`, `reasoning`, `function_call`, `function_call_output`), `event_msg` (`task_started`, `thread_settings_applied`, `item_completed`, `token_count`, `task_complete`, `turn_aborted`), `token_usage_record`, `retained_context`.
- `event_msg.item_completed.item` uses PascalCase types and snake_case fields (`UserMessage`, `AgentMessage`, `Reasoning {summary_text}`, `CommandExecution {command[], parsed_cmd, cwd:"file://..."}`, `FileChange`), unlike the camelCase app-server items.
- Before the first turn `thread/resume` fails (no rollout yet), while `thread/read` returns the thread with `model` and `reasoningEffort`; the app-server has no other read of thread settings (generated schema, `codex app-server generate-json-schema`).
- Rollouts carry no deltas and no pending approvals: a read-only fallback shows finished items only and needs Herdr `agent_status: blocked` for approvals.

### Q6 Herdr: Verified

- Herdr detects Codex from the process without any integration (`agent:"codex"`).
- `agent_status` from screen heuristics: `idle` at the prompt, `working` while streaming, `blocked` while an approval prompt shows, back to `idle` after the answer.
- `herdr integration install codex` honours `CODEX_HOME`: writes `herdr-agent-state.sh`, `hooks.json` (one `SessionStart` hook) and `[features] hooks = true`; the hook only reports `pane.report_agent_session` (no status).
- Embedded TUI with the pane environment intact: `agent_session {agent:"codex", kind:"id", source:"herdr:codex", value:<threadId>}` after the first turn.
- Daemon-backed TUI: `agent_session` stays null; the hook runs in the daemon, whose environment lacks `HERDR_ENV`, `HERDR_PANE_ID` and `HERDR_SOCKET_PATH` even when a pane with those variables started it (mechanism not located in source), so the hook exits early.
- `tui.terminal_title = [..., "thread-id"]` puts the thread id into the terminal title, which Herdr reports as `terminal_title`; Codex cuts the thread id item to 29 characters plus `...` (`tui/src/chatwidget/status_surfaces.rs`, `truncate_terminal_title_part(value, 32)`; observed `work | 01a24096-75e8-76e1-a320-883d4...`); Herdr keeps 256 characters of the title, so no Herdr field carries the full id, and `/new` switches the title to the new thread id.
- Consequence: pane to thread mapping for daemon-backed TUIs needs another key: the terminal title, else the single loaded `threadSource:"user"` thread per `cwd`; with two TUIs in one directory, start time against pane detection decides only when no other pane could have started the thread, otherwise the pane stays unresolved.

### Q7 Skills And Slash Commands: Verified (Skills), Source Read (Commands)

- `skills/list` returns `{data:[{cwd, skills:[{name, description, interface{displayName, shortDescription, iconSmall, iconLarge, defaultPrompt}, path, scope, enabled, pluginId}]}]}`; a fresh home lists system skills such as `imagegen`, `openai-docs`.
- TUI slash commands (`tui/src/slash_command.rs`), grouped by app-server equivalent (matched by name against the experimental schema; not called live):

| Group | Commands |
| --- | --- |
| Settings through `thread/settings/update` | `/model`, `/permissions`, `/plan`, `/presets` |
| Own app-server method | `/compact` (`thread/compact/start`), `/review` (`review/start`), `/rename` (`thread/name/set`), `/fork` (`thread/fork`), `/new` (`thread/start`), `/archive` (`thread/archive`), `/delete` (`thread/delete`), `/goal` (`thread/goal/*`), `/ps` and `/stop` (`thread/backgroundTerminals/*`), `/mcp` (`mcpServerStatus/list`), `/skills` (`skills/list`), `/hooks` (`hooks/list`), `/apps` (`app/list`), `/plugins` (`plugin/*`), `/memories` (`memory/*`), `/feedback` (`feedback/*`), `/logout` (`account/logout`), `/experimental` (`experimentalFeature/*`) |
| Prompt only | `/init` |
| TUI only | `/resume`, `/side`, `/btw`, `/agents`, `/subagents`, `/diff`, `/mention`, `/status`, `/usage`, `/copy`, `/export`, `/raw`, `/tui`, `/theme`, `/statusline`, `/keymap`, `/vim`, `/voice`, `/title`, `/cd`, `/pwd`, `/clear`, `/quit`, `/exit`, `/config`, `/debug-config`, `/daemon`, `/warnings`, `/rollout`, `/recap`, `/import`, `/worktree`, `/app`, `/ide`, `/auto-review`, `/setup-default-sandbox`, `/pets`, `/daybreak`, debug commands |

- `/new` or `/resume` in the TUI moves the TUI to another thread; the app sees `thread/started` but no link to the pane.

### Q8 Daemon Lifecycle: Verified

- The first plain `codex` TUI starts the daemon: it copies its own binaries (about 400 MB) into `$CODEX_HOME/packages/app-server-daemon/releases/<version>-<target>/` and runs `codex app-server --listen unix:// --analytics-default-enabled --managed-daemon` from there.
- State: `$CODEX_HOME/app-server-daemon/` holds `daemon.pid` (JSON with pid and process identity), `settings.json`, locks and `daemon.stderr.log`.
- The daemon outlives the TUI (reparented to launchd); with the app still subscribed, the thread stayed in `thread/loaded/list` after the TUI quit.
- `codex app-server daemon start|stop|restart|version` manage it; `version` prints `{status, backend:"pid", managedCodexPath, managedCodexVersion, socketPath, cliVersion, appServerVersion}`.
- Each `CODEX_HOME` gets its own daemon, binaries and hashed socket under the same `/private/tmp/codex-daemon-<uid>/`.
- *Source-read*: daemon settings from `config.toml` belong to the daemon until restart; per-invocation flags that differ force embedded mode or a restart prompt (`daemon_startup.rs`).

### Q9 Rewind, Compaction And App-Started Threads: Verified

Opt-in integration test `LiveDaemonTests` against a throwaway daemon with the fake provider.

- `thread/start` from a client reports `source:"vscode"` and `threadSource:null` unless the request passes `threadSource:"user"`; only user threads count as TUI threads.
- `thread/resume` of a thread a client started, before its first turn is recorded, fails with `-32600 "list_turns is not supported yet"`; it succeeds once the turn is recorded.
- `thread/revert {threadId, beforeTurnId}` returns the thread; meanwhile `thread/status/changed` reports `notLoaded`, then `idle`, without `thread/started`, and `thread/reverted {threadId}` follows; `thread/turns/list` afterwards returns only the turns before `beforeTurnId`.
- `thread/compact/start {threadId}` produces a `contextCompaction` item that completes.
- `account/rateLimits/read` without a ChatGPT account fails with "codex account authentication required to read rate limits".

### Q10 Daemon Restart, Update And 0.174.0: Verified

Lab: CLI 0.167.0, daemon swapped to 0.174.0 by hand (updater disabled in the lab home), one daemon-backed TUI, dev app watching.

- Rollout `session_meta.payload.source`: `vscode` for a TUI attached to the daemon (`originator` `codex-tui`), `cli` for `codex --no-daemon` (Q5); *schema*: `SessionSource` is a string or an object (`custom`, `subAgent`), so a decoder needs to accept both.
- `codex app-server daemon restart` while idle: the TUI reconnects silently and loads its thread again; the app chat stays live.
- Restart during a turn: the old daemon drains running work (about 60 s with a long turn; a short turn finishes first), the TUI shows "Reconnecting to server…", then reconnects; a turn still running at the cutover ends interrupted.
- `daemon stop`: the TUI shows "Reconnecting to server…" without end (observed 2m 44s); Ctrl-C then prints "Disconnected from this task. Any running work continues. To reconnect, run: codex resume <id>" and exits to the shell, and Herdr reports the agent released (`agent_status` `unknown`).
- After `daemon start` the waiting TUI reconnects within about a second and loads its thread again; a client connected before that sees only `thread/status/changed` (`idle`) for the thread, no `thread/started`.
- The updater (`$CODEX_HOME/app-server-daemon/settings.json` `updater.autoUpdateEnabled`, default on) replaces the daemon binaries and restarts the daemon on its own, so daemon and CLI versions diverge (`daemon version` shows `cliVersion` and `appServerVersion`).

Schema diff 0.167.0 to 0.174.0 (`codex app-server generate-json-schema --experimental`), limited to what CodexKit uses:

| Area | Change |
| --- | --- |
| Methods, notifications, server requests used by CodexKit | Unchanged, including v1 `initialize` and the approval request and response schemas |
| `Thread` | Optional `attachedToThreadId`, `daybreakProgramPropagationEnrolled` |
| Items | Optional `agentMessage.moderation`, `mcpToolCall.environmentId`, `imageGeneration.imageMetadata` |
| Notifications | Optional `item/completed` `contentTokenCount`; `CodexErrorInfo` gained enum values |
| Thread settings and lists | Optional `ThreadSettings.environments`, `ModelListParams.modelProvider`; `ThreadItemEntry.outputDeferred` only on request |
| Removed | Server request `currentTime/read` (unused) |
| Added methods | `modelProvider/*`, `thread/search/*`, `thread/realtime/list`, `thread/prepareApprovedPlan`, `account/voiceSettings/*`, `account/securitySetup/read` |

### Q11 Codex TUI In A Herdr Pane (0.177.4): Verified

Lab: Codex CLI 0.177.4 on Herdr 0.9.5, daemon-backed TUI (119 columns), throwaway `CODEX_HOME`, fake provider; a second app-server client on the daemon socket watched the thread.

#### Rewind (Esc Esc)

| Item | Observation |
| --- | --- |
| Precondition | Composer empty (`composer_is_empty`, also not in a paste burst; *source* `app_backtrack.rs` `handle_backtrack_esc_key`) and no popup or view |
| With text in the composer | Esc does nothing visible (no hint, no overlay), checked twice |
| While a turn runs | Esc interrupts (footer `esc to interrupt`, then `■ Conversation interrupted - use /feedback ...`); the next Esc primes, the one after opens the picker |
| First Esc | Footer line 2 becomes `esc again to edit previous message` (replaces `← for agents · ? for shortcuts`); composer placeholder stays |
| Time window | None. Hint still shown after 3 s. *Source* (`browsing.rs` `cancel_primed_browsing_for_event`): primed state ends on any non-Esc key, non-move mouse event, or paste, not on time |
| Second Esc | Footer line 2: `Browsing transcript · ↑↓/jk scroll · ←→/hl prompts · ⌃t details · ↵ rewind · esc back`. Composer stays on screen. The selected prompt text is reverse video in `format: ansi` only; plain text shows no selection |
| Moving | Latest user prompt selected first; Left or h goes to older prompts, Right or l to newer, Up/Down/j/k scroll |
| Confirm | Enter |
| Cancel | Esc while browsing returns to the normal screen (one press; footer back to `← for agents ...`) |
| Gone marker | `Browsing transcript` footer disappears; history gets `• Conversation reverted to this point. File changes are unchanged.`; composer prefilled with the selected prompt (`› first prompt`); footer line 2 empty while the composer has text |
| Fixed keys | Esc backtrack is not configurable (`fixed.backtrack`) |

Second client after confirming (global notifications, subscribed or not): `thread/status/changed` `notLoaded`, then `idle`, then `thread/reverted {threadId}`.
No `thread/rolledBack` (*source*: `EventMsg::ThreadRolledBack` is dropped in `bespoke_event_handling.rs`).
`thread/turns/list` afterwards returns only the turns before the selected prompt (first prompt: empty list).
Enter in the TUI composer then sends the prompt as a new turn.
Typing right after Esc lost the first typed character once; not reproduced, cause unverified.
A client subscribed by `thread/resume` before the rewind still received turn items afterwards, but no `thread/settings/updated` (Shift+Tab in the TUI) until it sent `thread/resume` again (HerdrView dev app, 2026-12-15).
Screens of the composer, the rewind footers and the views of the table below: `Tests/CodexKitTests/Fixtures/tui-*.ansi` (`pane.read` `format: "ansi"`, 119 columns).

#### Composer On Screen

| Item | Observation |
| --- | --- |
| Box | Between two rules (`─`); first row `› ` + text, continuation rows two spaces + text; footer below (`model effort · cwd · thread title`, then hints line) |
| Empty | `› Ask Codex to do anything` (dim placeholder) |
| Newline vs soft wrap | Indistinguishable |
| Newline keys | Shift+Enter, Ctrl+J, Alt+Enter all work via `send-keys` |
| Short multi-line `send-text` | Inserted literally as rows |
| Large paste (1500 chars) | `[Pasted Content 1500 chars]` placeholder inline with typed text |
| Tall input | Composer capped (about 20 rows at this pane height); older rows scroll out of view and a `↑` shows at the right edge; visible text is incomplete then |
| Overlays | Views replace the composer (no `›` row between rules); slash popup shows rows above the composer; side panels (`/diff`, `/agents`) show a `│` column and an empty `›` composer |
| Clear | Ctrl+C with non-empty composer clears everything in one press (*source* `bottom_pane/mod.rs` `on_ctrl_c`). Fallback: Ctrl+U kills to start of the logical line, about 2 presses per row |
| Caveat | Ctrl+C on an already empty composer quits, so check emptiness before sending it |

#### Keys

| Item | Observation |
| --- | --- |
| Shift+Tab | Toggles Default and Plan collaboration mode only; footer `Plan mode (⇧tab to cycle)` |
| `thread/settings/updated` | Delivered only to subscribed connections (after `thread/resume`); carries `collaborationMode.mode` |
| Enter while running | Steer: a `userMessage` item in the running turn, visible to the client at once |
| Tab while running | Queue: screen block `• Queued follow-up inputs` / `↳ text` / `⇧← edit last queued message` |
| Queue visibility | Not visible to a second client: `thread/queue/list` returned `data:[]` while a message was queued; no `thread/queue/changed`; the queued message appears as `item/started userMessage` only when sent |
| Esc with a queued message | Interrupts and moves the queued text back into the composer |
| Keymap | `/keymap` (180 actions) and `config.toml` `[tui.keymap.<context>]`, `action = "ctrl-a"` or a list; empty list unbinds; two-stroke chords `"ctrl-x ctrl-s"`. Contexts (*source* `config/src/tui_keymap.rs`): `global`, `chat`, `composer`, `editor`, `vim_normal`, `vim_operator`, `vim_search`, `vim_text_object`, `pager`, `list`, `agents`, `approval` |
| Defaults (*source* `tui/src/keymap.rs`) | interrupt Esc; submit Enter; queue Tab; edit queued Shift+Left or Alt+Up; external editor Ctrl+G; transcript Ctrl+T; newline Ctrl+J, Shift+Enter, Alt+Enter; copy Ctrl+O; leader Ctrl+X |
| Fixed (*source* `MAIN_RESERVED_BINDINGS`) | Ctrl+C, Ctrl+D, Shift+Tab, Esc (backtrack), Alt+Left/Right (agents), `/`, `!`, `@`, `$`, Ctrl+V |
| Permission mode cycle | `chat.next_permission_mode` / `previous_permission_mode`, unbound by default |

#### TUI-Only Slash Commands (Idle, No Argument)

| Command | Result | Close |
| --- | --- | --- |
| `/status` | View replaces composer: `>_ Session status`, hint `esc close` | 1 Esc |
| `/resume` | Full view `Resume a previous session` | 1 Esc |
| `/diff` | Right side panel `Diff ×`, hint `esc close`; composer shows empty `›` | 1 Esc |
| `/agents` | Left panel `Command Center`, hint `esc back` | 1 Esc |
| `/model` | `Select Model and Effort` list replaces composer | 1 Esc |
| `/permissions` | `Update Model Permissions` list | 1 Esc |
| `/keymap` | `Keymap` view | 1 Esc |
| `/theme` | List with preview | 1 Esc |
| `/statusline` | Checkbox list | 1 Esc |
| `/config` | Settings view | 1 Esc |
| `/review` | `Select a review preset` | 1 Esc |
| `/new`, `/fork` (also with a name) | In a Git checkout: `Where should the new conversation run?` (or `forked`), `1. Use current Git worktree`, `2. Create new Git worktree`; elsewhere no view (*source* `tui/src/chatwidget/worktree_picker.rs`) | 1 Esc |
| `/mcp`, `/pwd`, `/plan` | No view: inline history output | none |

#### Ctrl+C And Ctrl+D

| Situation | Result |
| --- | --- |
| Idle, empty composer, Ctrl+C or Ctrl+D | Quits on the first press (`Disconnected. No turn is running.` / `codex resume <thread-id>`) |
| Composer with text, Ctrl+C | Clears the composer, no quit |
| Turn running, empty composer, Ctrl+C | Dialog `Task is still running`: `1. Cancel task`, `2. Run in background`, `3. Exit`; turn keeps running; Esc closes the dialog |

### Q12 App-Server Features Of 0.177.4: Verified

Lab: CLI and daemon 0.177.4, throwaway `CODEX_HOME`. The fake provider took a `tool: [<ns>.]<name> <json>` directive for scripted tool calls; a `model_catalog_json` entry (`mock-model`, copied from `gpt-5.5`) with `experimental_supported_tools:["request_user_input_async"]` and `multi_agent_version:"v2"` offered the async question and multi-agent v2 tools.

#### Async Questions (`request_user_input_async`): Verified

- The tool is offered only when `model_info.experimental_supported_tools` lists `request_user_input_async` or the older `send_user_message_async` (`core/src/tools/spec_plan.rs:1558`, *source*).
- Handler (`core/src/tools/handlers/request_user_input_async.rs`, *source*): args `{questions:[{title, options?}]}`; emits an `agentMessage` item and returns `{"accepted":true}` at once. No server request, no wait.
- Item, identical on `item/started`, `item/completed`, `thread/turns/list` (`full`), `thread/items/list` and `thread/read`: `{"type":"agentMessage","id":"<call_id>","text":"Which env?\n- Staging\n- Prod\n\nFree text q?","phase":"final_answer","delivery":"async","questions":[{"title":"Which env?","options":["Staging","Prod"]},{"title":"Free text q?","options":null}],"memoryCitation":null,"moderation":null}`.
- Subscribed client: only the two item notifications, in the running turn. `turn/completed.items` (`summary`) omits it when a later `agentMessage` ends the turn.
- Unsubscribed client: only `thread/status/changed` and `thread/readState/changed`.
- No thread-level pending state: status stays `active` with `activeFlags:[]`, then `idle`; `waitingOnUserInput` is for the sync `item/tool/requestUserInput` only; `thread/resume` and `thread/read` carry no question field.
- Pending: an `agentMessage` with `delivery:"async"` and `questions` is pending until a later `userMessage` carries a reply envelope naming its question ID; the TUI rebuilds the same way from replayed items (`tui/src/chatwidget/protocol.rs:810`, `tui/src/bottom_pane/async_questions/state.rs`, *source*).
- Question ID: compact JSON `["request_user_input_async","<agentMessage item id>",<index>]` (no spaces).
- Answer: a plain user message through `turn/start`, or `turn/steer` while a turn runs; no dedicated method. Text: `<send_user_message_question_reply>\n[{"answer":"Staging","question":"Which env?","questionItemId":"[\"request_user_input_async\",\"call_5\",0]"}]\n</send_user_message_question_reply>`; `answer` is the option or free text; `question` is the title with newlines replaced by spaces, at most 512 bytes (`context-fragments/src/answered_question.rs`; TUI parser `tui/src/async_question_reply.rs` also accepts a single object).
- Live: the envelope sent through `turn/start` came back as a `userMessage` item and reached the model unchanged; it starts a turn when the thread is idle.
- Unanswered: nothing happens (no timer, no cancellation); the 30 s `expires_at` in the TUI state drives a countdown label (*source*).

#### Turns And Status In Multi-Agent Threads (v2): Verified

- Tools in namespace `collaboration`: `spawn_agent{task_name,message,fork_turns,model,reasoning_effort}`, `send_message`, `followup_task`, `wait_agent`, `interrupt_agent`, `list_agents`.
- Spawn order: root `turn/started` R; root `subAgentActivity` `kind:"started"` (item id = tool `call_id`; `agentThreadId`, `agentPath:"/root/worker_one"`, `model`, `reasoningEffort`); root `agentMessage`, root status `idle`, `turn/completed` R; about 20 ms later child status `active` and child `turn/started` C with `rootTurnId:R` (reach a subscribed root client without resuming the child, tagged with the child `threadId`); root stays `idle` while the child runs; at the child end root `subAgentActivity` `kind:"completed"` with root `threadId` and `turnId` R (item id `subagent-completed-<childTurnId>`), an item for an already completed turn; then child status `idle` and child `turn/completed`.
- `send_message` from child to `/root`: child-turn `subAgentActivity` `kind:"interacted"`; the root does not wake.
- `thread/turns/list` of the root: turn R holds `userMessage`, `subAgentActivity started`, `agentMessage`, `subAgentActivity completed`.
- No `thread/started` for the child. Discovery: `thread/status/changed` for an unknown thread, then `thread/read`: `parentThreadId` = root, `source:{"subAgent":{"thread_spawn":{"parent_thread_id","depth":1,"agent_path","agent_nickname","agent_role"}}}`, `threadSource:"subagent"`, `canAcceptDirectInput:false`.
- Turns of one thread never overlapped; a child turn runs while its root turn is completed.
- Root wake from child mail needs feature `wake_on_agent_messages` or `trigger_turn:true` (*source* `core/src/session/turn_input.rs:1051`); completion mail uses `trigger_turn:false`; not captured.
- An active goal (`thread/goal/set` `status:"active"`) starts back-to-back turns with no `userMessage` and `rootTurnId` = own id.
- `turn/start` during a running turn joins it: response carries the running turn id; text becomes a second `userMessage`.
- Working state: root `active` status, or any `inProgress` turn whose `rootTurnId` is a root turn, or an `active` child status.
- Idle threads unload after about 10 s: `notLoaded`, then `thread/closed`, children included.

#### Queued Prompts: Verified (Server Queue), Source (TUI)

- `thread/queue/add{threadId, clientUserMessageId, input[]}`, `list`, `update{queuedSubmissionId, input}`, `delete` (`{deleted}`), `reorder{queuedSubmissionIds}`, `start{queuedSubmissionId?}` (`{turn}`; `-32600 "queue is empty"`).
- Entry `{id, input[], clientUserMessageId, responsesapiClientMetadata}`; `thread/queue/changed {threadId}` to subscribed clients only.
- The daemon drains the queue after the running turn ends, one turn per entry in list order; the turn starts with a `userMessage` whose `clientId` = `clientUserMessageId`.
- `codex queue --thread <id|name> --message <text>` calls `thread/queue/add` only (`tui/src/session_queue_commands.rs`).
- The TUI Tab queue stays in the TUI process, invisible to clients (*source*); v2 sub-agent threads reject `thread/queue/*`.

#### Slash Commands Through The App-Server

| Command | Method, params | Result | Notifications |
| --- | --- | --- | --- |
| `/review` | `review/start{threadId, target:{type:"uncommittedChanges"}, delivery:"inline"}` | `{turn, reviewThreadId}` | `enteredReviewMode`, `turn/started` (`rootTurnId` T), `userMessage`, `agentMessage`, `exitedReviewMode`, `turn/completed` |
| `/fork` | `thread/fork{threadId}` | `{thread{id, forkedFromId}}` | `thread/started` to every client |
| `/rename` | `thread/name/set{threadId, name}` | `{}` | `thread/name/updated` to every client |
| `/goal` | `thread/goal/set{threadId, objective, status}`, `get`, `clear` | `{goal}`, `{cleared}` | `thread/goal/updated`, `thread/goal/cleared` |
| `/ps`, `/stop` | `thread/backgroundTerminals/list`, `terminate{processId}`, `clean` | see below | none |
| `/mcp` | `mcpServerStatus/list{}` | `{data, nextCursor}` | none |
| `/skills` | `skills/list{cwds}` | `{data:[{cwd, skills}]}` | none |
| `/hooks` | `hooks/list{cwds}` | `{data:[{cwd, hooks, warnings, errors}]}` | none |
| `/plan`, `/model`, `/permissions` | `collaborationMode/list{}`, `permissionProfile/list{}`; changes through `thread/settings/update` | | |
| `/init` | none: prompt text in the TUI (*source*) | | |

- No method lists slash commands; the list is the static `SlashCommand` enum (`tui/src/slash_command.rs`) per version.
- `/compact`, `/review`, `/status`, `/new` sent as `turn/start` text are plain prompts to the model.
- Custom prompts (`~/.codex/prompts`): no code reads them in 0.177.4 (*source*). Skills: `turn/start` input items `{"type":"skill","name","path"}` or `{"type":"mention","name","path"}` (*schema*).

#### Background Terminals: Verified

- A command outliving `yield_time_ms` keeps running as a unified-exec process; the turn ends normally.
- Start: `item/started` `commandExecution{id, processId, source:"unifiedExecStartup", status:"inProgress", command, cwd}`; output `item/commandExecution/outputDelta` after the turn completed; end `item/completed` with `status`, `aggregatedOutput`, `exitCode`, `durationMs`, `turnId` of the starting turn.
- `thread/backgroundTerminals/list{threadId}` works unsubscribed: `{data:[{itemId, processId, command, cwd, osPid, cpuPercent, rssKb}]}`; entry gone at end; match by `itemId`.
- `terminate{threadId, processId}` returns `{terminated:true}`; item completes `failed`, `exitCode:-1`.
- `clean{threadId}` returns `{}` and closes every process of the thread (TUI `/stop`); each item completes `failed`, `exitCode:143`; the list is empty afterwards.
- `thread/turns/list` (`full`) omits a command item while its process runs after the turn completed; after the late completion the item shows in its turn with the final status.
- `thread/items/list` and `thread/read` (`includeTurns`) omit it too (2026-12-15); a client that subscribes after the start gets only `item/completed`.
- The rollout records the call while it runs: `response_item` `function_call` `exec_command` with `call_id` = item id and `internal_chat_message_metadata_passthrough.turn_id` = turn of the item; `thread/resume` returns the rollout path as `thread.path`.

#### Sub-Agent Control (v2): Verified

| Action | Result |
| --- | --- |
| `turn/start`, `turn/steer`, `thread/queue/add` on a child | `-32600 "direct app-server input is not allowed for multi-agent v2 sub-agents"` |
| `turn/interrupt{threadId: child, turnId}` | `{}`; child `turn/completed` `interrupted` |
| `thread/inject_items` with `agent_message` author `/root` to the child | accepted; delivery to the model not observed |
| `thread/turns/list` on a running child | one `inProgress` turn with `items:[]` (items persist at completion) |
| `thread/resume` on a child | works (`excludeTurns:true`) |

#### Schema 0.177.4

- `ThreadItem` types: `userMessage`, `hookPrompt`, `agentMessage`, `functionCallOutput`, `plan`, `reasoning`, `commandExecution`, `fileChange`, `mcpToolCall`, `dynamicToolCall`, `collabAgentToolCall`, `subAgentActivity`, `webSearch`, `imageView`, `sleep`, `imageGeneration`, `enteredReviewMode`, `exitedReviewMode`, `contextCompaction`.
- `SubAgentActivityKind`: `started`, `interacted`, `interrupted`, `completed`; `ThreadStatus` has `systemError`; `ThreadActiveFlag`: `waitingOnApproval`, `waitingOnUserInput`.

### Q13 TUI And Second Client On One Thread (0.177.4): Verified

Lab: session `codexlab-mix`, Codex 0.177.4, Herdr 0.9.5, throwaway `CODEX_HOME`, fake provider.

#### Async Questions

| Item | Observation |
| --- | --- |
| Screen while the turn runs | History rows `? <title>` and `• <option>`; above the composer `• Queued follow-up inputs` / `? 2 questions` / `⇧← to answer` |
| Countdown | `? 2 questions · 4s` only during the last 20 s; at expiry (30 s) only the label goes, the question stays answerable |
| Herdr `agent_status` while the turn runs | `blocked` (rule `osc_title_blocked`: title `[ . ] Action Required \| <thread name> \| work`, `.` alternating with `!`) |
| Turn end | Herdr `idle` at `turn/completed`; the TUI drops the pending box and the question can no longer be answered in the TUI |
| Client reply through `turn/steer`, one of two questions | The TUI drops that question (`? 1 question`, history `↪ Re: <title>` / `  <answer>`); Herdr stays `blocked` |
| Client reply to the last question | Pending box gone; Herdr `working` |
| Client reply through `turn/start` after the turn ended | Shown as `↪ Re: <title>` / `  <answer>`; starts a turn |
| TUI answer (`⇧←`) | One `userMessage` per question through the running turn, same envelope as a client, `clientId` a UUID (client steer: `null`) |
| TUI answer view | `1 of 2 / <title> / › 1. Staging 2. Prod 3. Other`, hints `enter submit ⌃] skip ⇧→ main prompt ⇧← next question` |
| Client batch reply (both questions in one envelope, `turn/steer`, HerdrView dev app) | The TUI drops both questions (two `↪ Re:` rows); Herdr `blocked` to `working`; no new turn |

#### Herdr Status With A Subagent

- Root turn completed, child turn running: Herdr `idle` throughout; the TUI footer shows `· Main [default]`, history `• Started /root/worker_one`.

#### Client Queue With A TUI Attached

- While a turn runs the TUI shows only its own Tab-queued messages; `thread/queue/list` returns only client entries.
- At turn end the server queue drains first: a new turn with the client `userMessage` (`clientId` = `clientUserMessageId`), then the TUI-queued message joins that turn; order client first regardless of queueing order.
- The TUI history shows its own queued message twice (local echo plus server item); `thread/turns/list` holds it once.

#### Client `thread/revert` With An Idle TUI

- Server history drops the turns from `beforeTurnId` on; notifications `notLoaded`, `thread/settings/updated`, MCP startup status, `idle`, `thread/reverted`.
- The TUI transcript stays unchanged (reverted prompts remain in scrollback), composer empty, no marker: the TUI is stale until it reloads.

#### Client `review/start` With An Idle TUI

- The TUI shows `>> Code review started: current changes <<`, the reply and `<< Code review finished >>`; no user prompt row.
- Notifications to a subscribed client (`review/start` custom instructions, HerdrView live check 2026-12-15): no `turn/started` for the outer turn (its id comes in the response), `enteredReviewMode` in the outer turn, `turn/started` of an inner turn with `rootTurnId` = outer turn on the same thread, `userMessage` and `agentMessage` in the inner turn, `exitedReviewMode` in the outer turn, then `turn/completed` of the outer turn only; the inner turn never completes. The rollout holds the inner turn under a separate review thread id (`task_started` with `parent_turn_id`).

#### `/keymap`

| Action | Text appended to `config.toml` |
| --- | --- |
| Replace with `f6` | `[tui.keymap.global]` / `clear_terminal = "f6"` |
| Add alternate `f7` | `clear_terminal = ["f6", "f7"]` |
| Chord | `clear_terminal = "f8 f9"` |

- Conflicts show a `Shortcut Conflict` view and write nothing.
- A running TUI does not reload `config.toml` keymap changes made by another program (observed 10 s); bindings apply at TUI start.

#### Ctrl+C Dialog While A Turn Runs

| Option (key `1` to `3`) | Screen | Second client | Herdr |
| --- | --- | --- | --- |
| 1 Cancel task | `■ Conversation interrupted` | `turn/completed` `interrupted`, thread `idle` | `idle` |
| 2 Run in background | TUI exits: `Disconnected from this task. Any running work continues.` | Turn runs to the end, `completed` | `idle`, then `unknown` after exit |
| 3 Exit | `Disconnected from this task. The current turn was stopped.` | `turn/completed` `interrupted` | `idle`, then `unknown` |

## 4. Design Consequences

- App client: WebSocket over the Unix socket, not line-delimited JSON; resolve `$CODEX_HOME` (default `~/.codex`) and connect to the symlink.
- History: `thread/resume` with `excludeTurns: true`, then page `thread/turns/list` with `itemsView:"full"` only; full-history resume is deprecated, and `thread/items/list` carries no turn end status (`docs/decisions.md`).
- Retry `thread/resume` until the first turn is recorded when it fails with "no rollout found", "... is empty" or "list_turns is not supported yet".
- Item reconciliation: close orphaned `item/started` on `turn/completed` (steer, interrupt); accept command items completing after their turn; treat `aggregatedOutput` as authoritative over deltas.
- Ignore `threadSource:"thread_title"` threads in all lists.
- Pending requests: drop a prompt on `serverRequest/resolved` regardless of which client answered.
- Pane mapping: Herdr `agent_session` exists only for embedded TUIs; daemon-backed TUIs need the terminal title or a directory rule (Q6).
- Placement: after `thread/revert` a thread reports `notLoaded` and comes back without `thread/started`; a later status of a known thread means loaded again (Q9).
- Read-only fallback for embedded TUIs: rollout tail at item granularity, approvals through the terminal.
- Placement on evidence: absence from `thread/loaded/list` proves nothing during a daemon restart; the rollout `source` tells an embedded TUI from a disconnected daemon thread (Q10).
- Reattach on every connection and on the next loading notification of the thread; never `thread/resume` a thread a TUI owns (Q10).

## 5. Not Verified

- 0.177.4: rewind of a middle prompt with several later turns, rewind with a pending request or pasted placeholders, and client `thread/revert` while a turn runs.
- 0.177.4: TUI-only slash commands other than those in Q11; Ctrl+D with text in the composer.
- 0.177.4: root turn started by subagent mail (`trigger_turn:true` or feature `wake_on_agent_messages`); `thread/inject_items` delivery to a subagent; v1 `collabAgentToolCall` items.
- 0.177.4: a client reply to an async question before the TUI received the question; the cause of the second `thread/queue/changed` while a client entry waits.

- `turn/steer` and `turn/interrupt` sent from the TUI side while the app watches (only the app-initiated direction).
- `review/start` presets other than custom instructions; `thread/goal/set` with an objective (`/goal <objective>`); `hooks/list` with hooks configured; skill invocation through the `skill` input item (*schema*).
- Two TUIs on one daemon in the same `cwd`; the resolver leaves such panes unresolved unless start time and detection order single out one thread (unit tests only).
- Items and requests mapped from the schema without a capture: `mcpToolCall`, `webSearch`, `collabAgentToolCall`, `plan` items, `turn/plan/updated`, `item/plan/delta`, `item/reasoning/textDelta`, `item/permissions/requestApproval`, `turn/completed` with status `failed`, the `acceptForSession` decision, `localImage` input.
- Rate limit values (no account in the lab; `account/rateLimits/updated` carried nulls).
- Behaviour against a real model or account (by design).
