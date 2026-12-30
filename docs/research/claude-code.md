# Claude Code Integration Research

Version checked: Claude Code 2.1.326 (`claude --version`).
Sources: docs at https://code.claude.com/docs/en/{hooks,statusline,commands,permission-modes}, `claude --help`, local files under `~/.claude`, PoC in `~/Code/project`.
Statements marked "Assumption" are unverified.

## 1. Transcript JSONL

### Location

| Item | Value |
| --- | --- |
| Path | `~/.claude/projects/<slug>/<session_id>.jsonl` |
| Slug | `cwd` with every non-alphanumeric character replaced by `-` (observed: `/Users/example/Code/project` becomes `-Users-example-Code-project`) |
| Authoritative path | Hook input `transcript_path` (every hook event) and statusline JSON `transcript_path`; use this instead of deriving the slug |
| Live session registry | `~/.claude/sessions/<pid>.json`: `pid`, `sessionId`, `cwd`, `startedAt`, `version`, `kind`, `entrypoint`, `name`, `status` (`idle`, ...), `updatedAt`, `messagingSocketPath` |
| Subagents | `~/.claude/projects/<slug>/<session_id>/subagents/agent-<id>.jsonl` plus `agent-<id>.meta.json` (observed locally) |
| Caveat | `transcript_path` "may lag the current turn" (hooks doc) |

Mapping a Herdr pane to a session: pane shell PID is an ancestor of the `claude` PID in `~/.claude/sessions/<pid>.json` (Assumption: `herdr pane process-info` exposes the process tree; not verified). Alternative: `SessionStart` hook writes `{session_id, transcript_path, cwd}` plus `$HERDR_PANE_ID` (Assumption: Herdr exports such a variable; not verified).
`/clear` and `/resume` create a new `session_id`, so `SessionStart` (`source`: `startup|resume|clear|compact|fork`) must re-bind.

### Record Types (observed in one 1000+ line local file)

| `type` | `subtype` | Fields (trimmed) | Use in chat render |
| --- | --- | --- | --- |
| `user` | | `uuid`, `parentUuid`, `timestamp`, `message.content` (string or block array), `promptId`, `promptSource` (`typed`), `origin.kind` (`human`), `turnOrigin`, `permissionMode`, `isSidechain`, `isMeta`, `cwd`, `gitBranch`, `version` | User bubble when content has `text` block / string; `tool_result` blocks attach to tool call by `tool_use_id` |
| `assistant` | | `uuid`, `parentUuid`, `requestId`, `message.{id,model,role,content[],stop_reason,usage}`, `effort`, `perTurnEffort`, `requestedModel`, `thinkingDurationMs`, `isSidechain` | One record per content block (same `message.id` repeats across records); blocks `text`, `thinking`, `tool_use` |
| `system` | `turn_duration` | `durationMs`, `messageCount`, `pendingBackgroundAgentCount` (only when background agents run) | Turn end marker (idle, or waiting for background agents) |
| `system` | `compact_boundary` | present (39 in local corpus) | Divider "context compacted" |
| `system` | `local_command` | `content` (`<local-command-stdout>`), `commandRun.{command,args}` (e.g. `clear`) | Slash command output |
| `system` | `local_command` | `content` (`<command-name>`, `<command-args>`), `commandRun.{command,args}` (e.g. `rename`, `model`, `diff`; 2.1.327, no user record) | Slash command line |
| `system` | `away_summary`, `informational`, `agents_killed`, `bridge_status` | `content` | Optional/hide |
| `attachment` | | `attachment.type` (e.g. `hook_success` with `hookName`, `hookEvent`, `content`) | Hide or small note |
| `permission-mode` | | `permissionMode` | Current mode (see section 3) |
| `mode` | | `mode` (`normal`) | Hide |
| `ai-title` | | `aiTitle` | Session title |
| `last-prompt` | | `leafUuid` | Hide |
| `queue-operation` | | `operation`, `content` | Prompts queued while busy |
| `pr-link` | | `prNumber`, `prRepository`, `prUrl` | Optional link |
| `cost-state` | | `totalCostUSD`, `modelUsage`, durations, lines added/removed | Cost display |
| `tools-used`, `session-owner`, `atis-latch`, `file-history-snapshot`, `file-history-delta`, `api-request`, `api-request-blob`, `api-request-shape` | | internal | Skip |

Content blocks:

| Block | Fields | Notes |
| --- | --- | --- |
| `text` | `text` | |
| `thinking` | `thinking`, `signature` | `thinking` string empty in this version (observed); only `thinkingDurationMs` on the record is usable |
| `tool_use` | `id`, `name`, `input`, `caller.type` | |
| `tool_result` | `tool_use_id`, `content` (string or block array, may hold `tool_reference`), `is_error` | Lives in a `user` record |

Details:
- Harness-injected user text begins with `<`: `<command-name>`, `<command-args>`, `<local-command-stdout>`, `<system-reminder>`; skill expansions begin `Base directory for this skill:`. PoC `TranscriptParser.userText` already hides `<`-prefixed text except slash commands (`Sources/HerdrView/Transcript.swift:55-62`).
- Compaction: after `compact_boundary` a user record with `isCompactSummary: true` holds the summary (observed 2.1.326 for `/compact`; order in Queued Prompts).
- Sidechains: records with `isSidechain: true` belong to subagents; PoC skips them (`Transcript.swift:15`). Subagent transcripts live in the `subagents/` folder; `--forward-subagent-text` is for stream-json only (`claude --help`).
- Tail with a file watcher; tolerate partial last line; entries unknown to the parser must be skipped (format is internal and undocumented; no docs page found).
- Tool result linking: `toolUseResult` extra field on user records exists in some versions (Assumption, not checked).

### Subagents

Observed in local transcripts of Claude Code 2.1.326 (300 recent parent transcripts, read-only).

| Item | Value |
| --- | --- |
| Transcript | `<session_id>/subagents/agent-<agentId>.jsonl`; records carry `isSidechain: true` and `agentId` |
| Meta file | `agent-<agentId>.meta.json`, written at launch: `agentType`, `description`, `toolUseId` (parent `tool_use.id`), `requestShape`, `spawnDepth`, `parentAgentId` (nested agents); `finished: true` added at the end, missing for killed agents |
| Other files | `.forked-skill.json`, `.forked-skill.marker.json`, `workflows/` |
| Start | `tool_use` named `Agent` (older: `Task`), input `subagent_type`, `description`, `prompt`, `run_in_background` (string `"true"` in 704 calls, Boolean in 2) |
| Foreground end | `tool_result` with `toolUseResult` `{status: "completed", agentId, agentType, totalDurationMs, totalTokens, totalToolUseCount, toolStats, usage}`; the `agentId` appears only here; error result on API failure or `[Request interrupted ...` |
| Background launch | `tool_result` text `Async agent launched successfully.`, `toolUseResult` `{isAsync: true, status: "async_launched", agentId, description, outputFile: .../tasks/<agentId>.output, canContinueAgent}` |
| Background end | `<task-notification>` message, see below; `system` `agents_killed` when the user stops all agents, see Stops By The User |
| Resume | `SendMessage` input `{to: agentId, summary, message}` to a finished agent runs it again; a new notification follows |

Task notification forms:
- `attachment` record, `attachment.type` `queued_command`, `commandMode` `task-notification`, `origin` `{kind: "task-notification", producer: "session-task"}`, `usage` `{totalTokens, toolUses, durationMs}`, text in `prompt`.
- `user` record, `origin.kind` `task-notification`, `promptSource` `system`, `turnOrigin` `task_notification`, text as string content.

Notification text: `<task-notification><task-id>agentId</task-id><tool-use-id>toolu_...</tool-use-id><output-file>...</output-file><status>...</status><summary>Agent "<description>" finished</summary><note>...</note><result>...</result><usage><subagent_tokens>N</subagent_tokens><tool_uses>N</tool_uses><duration_ms>N</duration_ms></usage></task-notification>`.
- `<tool-use-id>` is missing in some notifications; `<task-id>` then matches the `agentId`.
- Status counts: `completed` 3426, `failed` 186, `killed` 37, `stopped` 6. Summaries: `finished`, `failed: <reason>`, `was stopped by Claude`.
- `<note>` states that the same task id may notify more than once.
- Background shell commands use the same tag (`Background command "..." failed with exit code 143`); orphan summaries may list several task ids.

Stops By The User, observed with Claude Code 2.1.346 (Haiku) in an isolated Herdr session with three running background agents, and in 17 `agents_killed` records of local parent transcripts (2.1.319 to 2.1.346):

| Action | Transcript |
| --- | --- |
| `x` on a selected row of the agent panel | `<task-notification>` (user form) at once: `<status>killed</status>`, `<summary>Agent "<description>" was stopped by user</summary>`; a main turn follows; the other agents keep running |
| Ctrl+C at the prompt | `system` record with subtype `agents_killed` and no further fields; every running background agent stops; no `<task-notification>` for any of them |
| Notice after Ctrl+C | Plain text without task ids, `Background agent "<description>" was stopped by the user.` or `N background agents were stopped by the user: "<description>", ...`: at once only as `queue-operation` `enqueue`, at the next prompt as `attachment` `queued_command` with `commandMode` `task-notification` |

- In all 17 records, every background agent of the main conversation without an end notification was named in the notice.
- The notice also names agents the main conversation did not launch (nested agents; 4 of 17 records).
- Not checked: `ctrl+x ctrl+k` (`stop all agents` in the panel hint; sent with `herdr pane send-keys`, the agents kept running); the effect of Ctrl+C on background shells.
- `<task-type>artifact-watch-lifecycle` notifications carry no task id.
- Tag values escape `&`, `<`, `>`, `"`, `'` as HTML entities; `<result>` may quote any text, so `<usage>` is read from the end.

### Background Shells

Observed in local parent transcripts of Claude Code 2.1.3xx (400 recent files, read-only): 1314 `Bash` calls with `run_in_background`, 19 commands moved to the background, 139 `TaskStop` calls.

| Item | Value |
| --- | --- |
| Start | `tool_use` `Bash`, input `command`, `description` (in 829 of 1314 calls), `run_in_background` (Boolean `true` in all observed calls; the string `"true"` is accepted as for agents) |
| Launch result | Text `Command running in background with ID: <id>. Output is being written to: <cwd-slug dir>/<session>/tasks/<id>.output. You will be notified when it completes ...`; `toolUseResult` `{stdout, stderr, interrupted, isImage, noOutputExpected, backgroundTaskId}`, sometimes `backgroundCwdHint` |
| Moved to background | Foreground `Bash` past its timeout: `Command did not complete within its 120s timeout and was moved to the background (ID: <id>). Output is being written to: ...`, `toolUseResult` adds `timedOutAfterMs`; also `Command was moved to the background (ID: <id>) after running for 180s.` and `backgroundedToDeliverMessage` |
| End | `<task-notification>` (both forms of Subagents) with `<task-id>`, `<tool-use-id>`, `<output-file>`, `<status>` `completed` or `failed`, `<summary>Background command "<description or command>" completed (exit code 0)</summary>`; failures `failed with exit code N`; a nonzero code can still read `completed (exit code 1: No matches found)` |
| Stop | `TaskStop` input `{task_id}`; result `toolUseResult` `{message: "Successfully stopped task: <id> (<command>)", task_id, task_type: "local_bash", command}`; no notification follows (49 of 49 stops). `KillShell` (`shell_id`) not observed in these files |
| Orphans | After a restart: `<status>stopped</status>`, one `<task-id>` per orphaned shell plus `__orphan_summary__:shell`, summary `N background shell command tasks didn't finish before the previous session ended` |
| Not recorded | Shell killed with the Claude Code process, or stopped from the TUI, until the orphan notification of a resume |

Task ids of shells start with `b`, of subagents with `a`; `Monitor` tasks notify with `<event>monitor-line</event>` and no status.

### Rewind And Branches

Observed with Claude Code 2.1.326 (Haiku) in an isolated Herdr session: prompts sent, then rewound through the picker (Esc Esc, pick a prompt, `Restore conversation`).

| Item | Value |
| --- | --- |
| Graph | `user`, `assistant`, `system` and `attachment` records carry `uuid` and `parentUuid`; the file is append-only |
| Rewind | Writes nothing to the transcript; the abandoned branch stays in the file |
| Next prompt after a rewind | `parentUuid` names the record before the rewound prompt (the `turn_duration` of the previous turn), so the conversation forks |
| Active branch | Chain from the last record through `parentUuid` |
| Split assistant message | One record per content block, chained; each parallel `tool_use` gets its `tool_result` record as child, so all but the last result fork off the chain (the records share `message.id`) |
| Manual compaction | `compact_boundary` has `parentUuid` null and `logicalParentUuid` naming the previous `turn_duration`; summary, `<local-command-caveat>`, `<command-name>/compact` and stdout records follow, chained |
| Lines without `uuid` | `permission-mode`, `ai-title`, `queue-operation` and other bookkeeping lines; outside the graph |
| Sidechain records | `isSidechain: true`; own chain in the subagent transcript |
| Input after `Restore conversation` | The rewound prompt fills the input box, editable; the next Enter sends it together with anything typed after it |
| Not observed | `Summarize from here`, `Summarize up to here` (picker options), rewind with code restore |

Prompt input on screen (`pane.read` with `format: "ansi"`; lines end in `\r\n`):

| Row | Rendering |
| --- | --- |
| Box | Rows between the last two rule lines (`─`, gray SGR) above the footer; in a renamed session the top rule ends in the name: `───── name ─` (2.1.327) |
| First row | `❯` + NBSP + text |
| Continuation row | Two spaces + text; a newline and a soft wrap look the same |
| Typed text | No SGR style |
| Suggestion in an empty input | Dim: `❯\xa0\x1b[2mTry "…"\x1b[0m` |
| Pasted content | `[Pasted text #N +M lines]` placeholder; the content does not show |
| Dialog (rewind picker, permission) | Replaces the box; no `❯` row between the last two rules |

Two `ctrl+u` presses per row empty a multi-row input (observed: the restored two-row prompt and a one-row typed text).

### TUI Dialogs

Observed with Claude Code 2.1.327 (Haiku) in an isolated Herdr session: each built-in sent idle without arguments, screen read every 0.5 s, then Esc.

| Command | Result |
| --- | --- |
| `/resume`, `/rewind`, `/config`, `/mcp`, `/hooks`, `/permissions`, `/plugin`, `/memory`, `/theme`, `/tasks`, `/export`, `/model`, `/effort`, `/status`, `/usage`, `/help`, `/skills`, `/add-dir` | Dialog below a `▔` line replaces the input box until Esc or a choice; `/config` needs two Esc presses (the first leaves a tab) |
| `/theme dark` | Same dialog; arguments ignored |
| `/resume <name>` | No dialog; resumes or prints `Session <name> was not found.` |
| `/diff` | Side panel right of the transcript next to a usable input (in a Git repository); outside one an inline message. Panel header `✕` and `/diff to close` on the top two screen rows, also after the transcript scrolls; `/diff` again hides it (`Diff panel hidden`), Esc does not |
| `/rename` | Names the session itself (`Session renamed to: …`), no dialog |
| `/agents` | Inline message: the wizard was removed |
| `/output-style`, `/context` | Inline output, input box stays |
| `/doctor` | Sent to the model as a prompt |
| Typed while working | Queued as prompt text (`/doctor /skills` merged into one queued prompt), no dialog |
| `/resume` choice | Herdr `agent_session` of the pane names the resumed session within 1 s |

## 2. Live Streaming and Hooks

`MessageDisplay` exists in 2.1.326: listed in the hooks doc and present in the binary (`strings` count 18).

MessageDisplay input (hooks doc):

| Field | Description |
| --- | --- |
| `session_id`, `transcript_path`, `cwd`, `hook_event_name` | common |
| `turn_id` | UUID of turn |
| `message_id` | assistant message |
| `index` | batch index in message |
| `final` | last batch |
| `delta` | text of batch |

Output: only `hookSpecificOutput.displayContent` (replaces displayed text; transcript unchanged). No output leaves text as is. Default timeout 10 s; batches wait for hook exit. `-p`/SDK: one call with `index 0`, `final true`. Only assistant text, no thinking or tool calls; those come from the transcript. PoC: `hooks/herdr-view-stream.py`.

Common input fields (all events): `session_id`, `prompt_id`, `transcript_path`, `cwd`, `scratchpad_dir`, `permission_mode` (`default|plan|acceptEdits|auto|dontAsk|bypassPermissions`), `effort.level` (tool-use events), `hook_event_name`; subagent events add `agent_id`, `agent_type`.

All events (hooks doc, 33):

| Event | Usefulness for app |
| --- | --- |
| `SessionStart` | High: bind pane to `session_id`/`transcript_path`; fields `source`, `model`, `session_title`, cache fields on resume |
| `SessionEnd` | High: unbind |
| `UserPromptSubmit` | High: turn start, `prompt`, `permission_mode`; can set `sessionTitle` |
| `UserPromptExpansion` | Low: typed command expands to prompt |
| `PreToolUse` | Medium: can answer `AskUserQuestion` (section 5); tool progress |
| `PermissionRequest` | High: approve/deny from app (section 5) |
| `PermissionDenied` | Low: auto-mode denial |
| `PostToolUse`, `PostToolUseFailure`, `PostToolBatch` | Medium: tool completion; ExitPlanMode `tool_response.{plan,filePath}` |
| `Notification` | High: `permission_prompt`, `idle_prompt`, `elicitation_dialog`, `agent_needs_input`, `agent_completed`, others |
| `MessageDisplay` | High: streaming text |
| `Stop` | High: turn finished (waiting for input); `StopFailure`: API error end |
| `SubagentStart/Stop`, `TaskCreated/Completed`, `TeammateIdle` | Medium: subagent activity |
| `PreCompact`, `PostCompact` | Medium: show "compacting" state (verified below) |
| `PreModelSwitch`, `PostModelSwitch` | Medium: learn model change (input schema not read; Assumption it carries model id) |
| `CwdChanged`, `DirectoryAdded`, `FileChanged`, `ConfigChange`, `InstructionsLoaded`, `WorktreeCreate/Remove`, `Elicitation/ElicitationResult`, `Setup` | Low |

Open point: input schemas of `Stop`, `PreModelSwitch`, `Notification` not read (doc page is 294k chars, 200k read); check https://code.claude.com/docs/en/hooks.md.

### Compaction Hooks

Schemas from https://code.claude.com/docs/en/hooks.md; behavior probed with Claude Code 2.1.326 in an isolated Herdr session (manual `/compact`, then a `/compact` cancelled with Esc).

| Hook | Input beyond common fields | Control |
| --- | --- | --- |
| `PreCompact` | `trigger` (`manual` or `auto`), `custom_instructions` (text after `/compact`, else null) | Exit 2 or `decision: "block"` blocks compaction; stdout becomes extra instructions for the compaction summary; Claude Code waits for the hook (screen: `Running PreCompact hooks…`) |
| `PostCompact` | `trigger`, `compact_summary` | None |

- Order (manual): `PreCompact`, screen `✽ Compacting conversation… (Ns · ↓ tokens)`, then `PostCompact` and the transcript `compact_boundary` within 5 ms of each other; probe took 6 s.
- The `/compact` command records reach the transcript file after the boundary, with a timestamp before `PreCompact`; session id unchanged.
- Herdr `agent_status` is `working` during compaction, but lags `PreCompact` (still `idle` at the first sample after the hook).
- `/compact` with too little history: `PreCompact` runs, then `Not enough messages to compact`; no `PostCompact`, no boundary, Herdr status stays `idle`.
- Esc during compaction: no `PostCompact`, no boundary; transcript gets only an `isMeta` local-command caveat record; `/compact` returns to the input; Herdr status idle within 0.5 s.

## 3. Controlling a Running Session

Input path: `herdr pane send-text`, `herdr pane send-keys`, `herdr agent prompt`, `herdr agent send-keys <TARGET> <KEY>...` (`esc` canonical for Escape), `herdr agent read` (`herdr agent --help`, `herdr pane --help`).

| Control | Method | Deterministic | Source |
| --- | --- | --- | --- |
| Interrupt | `send-keys esc` | Yes (stops turn) | Observed 2.1.326; queued prompts: see Queued Prompts |
| Model | prompt `/model <alias-or-id>`; no arg opens picker. Persists as user default for new sessions | Yes | commands doc |
| Effort | prompt `/effort low\|medium\|high\|xhigh\|max\|auto`; `/effort status` prints | Yes | commands doc |
| Permission mode | Shift+Tab cycles `auto` → `default` → `acceptEdits` → `plan` → `auto` (+ `bypassPermissions` if enabled at start; `dontAsk` never). `/plan [desc]` enters plan mode | Partly: cycle until `permission-mode` record / hook `permission_mode` matches target (read back after each press); no slash command for other modes | permission-modes doc |
| Plan mode | `/plan` | Yes | commands doc |
| Compact | prompt `/compact [instructions]` | Yes | commands doc |
| Clear | prompt `/clear [name]`; new `session_id` | Yes | commands doc |
| Busy session | Commands sent while Claude responds are queued until turn end; `/status`, `/tasks`, `/usage` run immediately | | commands doc |
| Start mode | `claude --permission-mode <mode>`, `--model`, `--effort`, `--session-id <uuid>` | Yes | `claude --help` |

### Queued Prompts

Observed with Claude Code 2.1.326 (Haiku) in an isolated Herdr session; prompts sent with `herdr agent prompt`.

| Situation | Terminal | Transcript |
| --- | --- | --- |
| Prompt sent while busy | Prompt listed under the turn with `Queued · ctrl+enter to send now`; input hint `Press up to edit queued messages` | `queue-operation` `enqueue` |
| Queued during a tool run, turn continues | Prompt joins the running turn at the next tool result | `queue-operation` `remove` (`absorbed_mid_turn`), `attachment` `queued_command` with the prompt text |
| Esc while text streams, two queued | Turn stops; both queued prompts are submitted at once as the next turn; input stays empty | `[Request interrupted by user]`, `dequeue`, one `user` record per prompt |
| Esc during a tool run, one queued (short or 12-line paste) | Same: tool rejected, queued prompt submitted as the next turn | `[Request interrupted by user for tool use]`, `dequeue`, `user` record |
| Up arrow while prompts are queued | Queued prompts move back into the input for editing | none until sent |
| `/clear` sent while busy | `› /clear` with `Queued`; runs after the turn ends; Herdr `agent_session` changes to the new session | old transcript: `enqueue` and `dequeue` with content `/clear`, nothing else; new transcript starts with a meta `<local-command-caveat>` user record, the user record `<command-name>/clear</command-name>`, `system` `local_command` with empty `<local-command-stdout>` |
| `/clear` sent while idle | Runs at once, new session | Same start of the new transcript |
| `/compact` sent while busy | Queued; runs after the turn in the same session | `system` `compact_boundary`, `isCompactSummary` user record, caveat, `<command-name>/compact`, user record `<local-command-stdout>Compacted…` |
| Esc while `/clear` is queued | Turn stops (`[Request interrupted by user]`), `/clear` runs at once | New session as above |

Esc never moves queued prompts back into the input: an interrupt runs the queue (a prompt without reply is withdrawn instead, see Withdrawn Prompts).
A queued prompt therefore always lands in the transcript, as a `user` record or as a `queued_command` attachment, and an app showing a pending bubble keeps the bubble until that record arrives.
A `user` record of a prompt pasted by Herdr wraps the text in `<pasted_content id="…">` lines; an attached image adds an `[Image #N]` placeholder and an image block.
A `queued_command` `prompt` is a string, or a block array when the prompt carries an image.
A queued slash command never appears as a `queued_command` attachment; the only record of a queued `/clear` is the start of the transcript of the new session, so an app confirming a sent `/clear` follows the session change and matches there.

### Withdrawn Prompts

Observed with Claude Code 2.1.327 (Haiku) and Herdr 0.9.5 in an isolated Herdr session: prompt sent with `herdr agent prompt`, then `herdr agent send-keys esc` after a delay; input and Herdr status sampled every 0.4 s.

| Esc after the send | Reply records before Esc | Terminal | Transcript |
| --- | --- | --- | --- |
| 0.03 s, 0.1 s, 0.3 s | none | Prompt back in the input (multi-line prompt with its line breaks), gone from the feed; no `Interrupted` line | `user` record of the prompt (written at submit), `last-prompt` with `leafUuid` all zeros; nothing else, no `[Request interrupted by user]` |
| 2.7 s, max effort, `thinking with max effort` shown | none | Same as above | Same as above |
| 0.8 s, 1.5 s | `assistant` text record (0.85 s after the `user` record) | Turn stops, `Interrupted · What should Claude do instead?`, input empty | `[Request interrupted by user]` |

- Rule: Esc withdraws the prompt until the first `assistant` record of the turn; afterwards Esc interrupts.
- Herdr `agent_status`: `working` at the first sample (0.1 s after Esc) in every trial, `idle` within 0.9 s after Esc.
- Next prompt after a withdrawal: `parentUuid` names the record before the withdrawn prompt (as after a rewind), so the withdrawn prompt leaves the active branch.
- Withdrawn root prompt (no record before the prompt, as in a session without `SessionStart` hook output): the next prompt is again a root (`parentUuid` null), so the withdrawn prompt also leaves the active branch (observed with `--setting-sources project,local`).
- With a hook that writes a record before the first prompt (a `hook_success` attachment), the withdrawn first prompt behaves like any later one.
- Terminal: neither the live session nor `claude --resume` of a session with a withdrawn first prompt shows the withdrawn prompt; the rewind picker lists only prompts on the active branch.
- Model context: asked to list every received user message, the model listed none of the withdrawn prompts.
- An earlier probe saw the next prompt name the last `attachment` record of a withdrawn first prompt as parent; later trials did not reproduce that shape.
- Not checked: Esc after a `tool_use` record without text, a withdrawn prompt with an image, Ctrl+C in the window, Esc while waiting for background agents.

### Waiting For Background Agents

Observed with Claude Code 2.1.326 (Haiku) and Herdr 0.9.5 in an isolated Herdr session: a prompt launched one background `Agent` running a 75 s (then 90 s) sleep and ended its turn; Herdr status and screen sampled every second.

| Situation | Terminal | Herdr `agent_status` | Transcript |
| --- | --- | --- | --- |
| Main turn ends, agent still runs | Closing text, then `✻ Waiting for 1 background agent to finish` instead of the spinner line; input box empty and active | `working` throughout | `system` `turn_duration` with `pendingBackgroundAgentCount: 1` |
| Prompt sent while waiting | Runs at once (`✢ Working…`, reply), no `Queued`; afterwards the waiting line again | `working` | `user` prompt record, reply, `turn_duration` with `pendingBackgroundAgentCount: 1` |
| Esc while waiting | Agent keeps running | `working` | none |
| Ctrl+C while waiting | Agent row `stopped`; `Press Ctrl-C again to exit` | `idle` within 0.4 s | `system` `agents_killed`; the kill notification is only enqueued (`queue-operation`) |
| Agent finishes | Notification delivered; here a peer message from the agent had already run a main turn, and no further turn followed the notification | `idle` about 1 s after the last record | `<task-notification>` after the last `turn_duration` |

- `pendingBackgroundAgentCount` is omitted when no background agent runs: 1784 of 3751 local `turn_duration` records (versions 2.1.319 to 2.1.326) carry it, values 1 to 14, never 0.
- A notification recorded after the `turn_duration` counts its agent out, though the record keeps the old count.
- Not checked: background shell commands (`run_in_background` Bash) alone after the turn end; the rewind picker (Esc Esc) while waiting; the screen after Esc (the pane view was scrolled away from the waiting line).

### Messaging Subagents

Observed with Claude Code 2.1.326 (Haiku) in an isolated Herdr session, keys sent with `herdr pane send-keys`.

| Item | Observation |
| --- | --- |
| Agent panel | While agents run, rows below the prompt box: `main`, then one row per agent; hint line above the rows (`↓ to manage`, `enter to view tasks`, `↑/↓ to select · enter to view`, `enter to view · x to stop · …`) |
| Row marks | `❯` = keyboard selection; `⏺` = agent whose transcript the prompt shows, `◯` = other rows; in the main view the main row reads `⏺ main` |
| Row text | Waiting agent: `<type>  waiting on 1 shell · <description> · since 4:42 PM`, cut at the pane edge with `…`; working agent: `<type>  <summary of the current work>` (e.g. `Running 25-second delay command`), no description |
| Keys | Down in an empty prompt enters the panel (first a footer item such as `2 shells` when listed, then the rows); Up/Down move; Enter opens the transcript of the selected row; Up on the first row returns to the prompt |
| Subagent view | Top border of the prompt box carries the description (`──── Busy E ─`); placeholder `Message @general-purpose…`; a prompt sent there goes to that subagent |
| Danger keys | Esc in the subagent view with an empty prompt and no selection stops the subagent; `x` on a selected row stops it |
| Up in the prompt | Recalls history (`History 2/2`) when the panel holds no selection, e.g. after the agents finished |
| Screen lag | `pane read` right after a key often returns the previous frame; a driver polls until the change shows |
| Working agent receives | `attachment` `queued_command` with `prompt`, `origin.kind` `human`, no `commandMode`; row shows `· 1 queued` until the next tool result absorbs the message |
| Waiting agent receives | `user` record with `isMeta: true`, `origin.kind` `human`, text `The user sent a new message while you were working:\n<text>\n\nThis is how Claude Code surfaces messages …`; the agent resumes (`meta.json` `revivedAt`) and the parent receives a task notification `was resumed by the user` |
| Waiting on a shell | A background agent whose shell runs in the background has ended its turn (`meta.json` `finished: true`) while the panel still lists it; `SubagentTracker` counts the agent as finished, so the app offers no prompt for it |

Shift+Tab key name for Herdr `send-keys` not verified (Assumption: `shift+tab`; run `herdr pane send-keys --help`).

Reading current state:

| State | Source |
| --- | --- |
| Model | assistant record `message.model` / `requestedModel`; statusline `model.id`; `SessionStart.model`; `PostModelSwitch` |
| Effort | assistant record `effort` / `perTurnEffort` (observed `medium`); statusline `effort.level`; hook `effort.level` on tool-use events |
| Permission mode | transcript record `{"type":"permission-mode","permissionMode":"auto"}` (observed) and `permissionMode` on `user` records; hook `permission_mode`; statusline refreshes on mode change |
| Busy/idle | `~/.claude/sessions/<pid>.json` `status`; `Stop`/`UserPromptSubmit` hooks; `system/turn_duration` |

Slash command discovery:

| Source | Location |
| --- | --- |
| Built-in | https://code.claude.com/docs/en/commands (list is static per version; no machine-readable list found) |
| Skills | `~/.claude/skills/<name>/SKILL.md` (exists locally), `<project>/.claude/skills/` |
| Custom commands | `~/.claude/commands/*.md`, `<project>/.claude/commands/*.md` (user dir absent locally) |
| Plugins | `~/.claude/plugins/cache/<marketplace>/<plugin>/<version>/` (commands, skills, agents); `/plugin:name` namespacing (Assumption) |
| Skill frontmatter | `name`, `description` for picker labels |

## 4. Statusline

Configured: `~/.claude/settings.json:175-179` `statusLine: {type: command, command: "ccstatusline", padding: 0, refreshInterval: 10}`.
Input JSON on stdin (statusline doc): `cwd`, `session_id`, `session_name`, `prompt_id`, `transcript_path`, `model.{id,display_name}`, `workspace.{current_dir,project_dir,added_dirs,git_worktree,repo}`, `version`, `output_style.name`, `cost.{total_cost_usd,total_duration_ms,total_api_duration_ms,total_lines_added,total_lines_removed}`, `context_window.{total_input_tokens,total_output_tokens,context_window_size,used_percentage,remaining_percentage,current_usage.*}`, `exceeds_200k_tokens`, `prompt_cache.{warm,ttl,expires_at,hit_ratio,...}`, `fast_mode`, `effort.level`, `thinking.enabled`, `rate_limits.{five_hour,seven_day,spend_limit}.{used_percentage,resets_at}`, `vim.mode`, `agent.name`, `pr.{number,url,review_state}`, `worktree.*`. Some fields absent. No `permission_mode` field in the documented schema; get mode from transcript/hooks.
Runs on events (permission mode change etc.) plus `refreshInterval` seconds; hidden during permission prompts.

Configured widgets (`~/.config/ccstatusline/settings.json`, one line): `model`, `custom-text " ("`, `thinking-effort`, `custom-symbol`, `separator`, `context-length`, `separator`, `git-branch`, `custom-symbol`, `git-status`, `separator`, `cache-timer` (ttl 3600), `separator`, `session-clock`.

Test: piping a reconstructed minimal JSON into `ccstatusline` printed `Opus (high) | 15.5k | no git | n/a | <1m` (ANSI colored), so the binary runs standalone. `git-*` derive from `cwd`; `cache-timer`/`session-clock` likely read `transcript_path` (Assumption).

Options:

| Option | Gain | Cost |
| --- | --- | --- |
| A. Wrapper statusLine command: `tee` stdin to `~/Library/Application Support/HerdrView/status/<session_id>.json`, then exec `ccstatusline` | Exact JSON (cost, context %, rate limits, effort); terminal unchanged; app can render natively or run `ccstatusline` with the captured file | Edit `settings.json` statusLine; updates only on events/10 s |
| B. App reconstructs JSON from transcript | No settings change | Misses `cost`, `rate_limits`, `context_window.used_percentage`; brittle |
| C. Reimplement widgets natively | Native look | Drift from ccstatusline config; 7 widgets, small |

Recommendation: **A, then render natively from the captured JSON** (model, effort, context, git, cache timer, session clock are trivial from the fields above); fall back to running `ccstatusline < file` for custom widgets and strip ANSI. Capture atomically (write temp, rename).

## 5. AskUserQuestion and PermissionRequest

PermissionRequest input: common fields + `tool_name`, `tool_input` (as PreToolUse, no `tool_use_id`), optional `permission_suggestions` (e.g. `{type: addRules, rules: [{toolName, ruleContent}], behavior: allow, destination: localSettings}`), `mcp_server` for MCP.

Output:

```json
{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedInput":{},"updatedPermissions":[]}}}
{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"why","interrupt":false}}}
```

| Field | Applies to | Effect |
| --- | --- | --- |
| `behavior` | both | `allow` or `deny`; deny/ask rules still apply |
| `updatedInput` | allow | replaces whole input; re-checked against rules |
| `updatedPermissions` | allow | entries such as `addRules`, `setMode` (apply a `permission_suggestions` item for "always allow") |
| `message` | deny | reason for Claude |
| `interrupt` | deny | `true` stops Claude |

Exit 2 without `decision` leaves the normal dialog; empty/`{}` output also (PoC relies on this: terminal dialog and app answer in parallel, first wins; `hooks/herdr-view-hook.py`). PermissionRequest does not honor exit-2 denial.

### Safety Checks Ignore Hook Approval

Claude Code 2.1.327 ignores a hook `allow` for actions no permission mode approves (PreToolUse doc: "`allow` skips the permission prompt, except for actions no mode auto-approves").
Observed live in an isolated Herdr session, auto mode: `cd frames && rm -f *` opens "Dangerous rm operation on statically-unresolvable target" (options Yes and No, auto-block countdown).
The PermissionRequest hook fires and prints the `allow` output; the hook exits, the request file disappears, the terminal dialog stays and the file is not removed.
`allow` with `updatedPermissions` (`addRules` plus `setMode` `bypassPermissions`) is ignored too; `deny` is honored.
The transcript records the terminal answer as `permissionDecision` with `source: user_temporary`, `reasonCode: safetyCheck`, `circuitBreaker: dangerousRemoval`.
The hook input carries no marker for these dialogs; `permission_suggestions` is empty, as for other prompts without a rule to suggest.
Herdr agent status after the reply: an honored `allow` moved the pane from `blocked` to `working` within about 0.5 s (one sample); an ignored one left the pane `blocked` for 15 s and more, until the terminal answer.
The app therefore checks the agent status after an approving reply (`ApprovalCheck`, 2 s grace) and shows the dialog in the terminal when the pane stays `blocked`.
Other dialogs of this class per the doc (Monitor commands, MCP tools with `requiresUserInteraction`) were not probed.

AskUserQuestion (hooks doc, via PreToolUse): return `permissionDecision: "allow"` with `updatedInput` = original `questions` plus `answers` mapping question text to chosen label; multi-select labels joined with commas:

```json
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"questions":[{"question":"Which framework?","header":"Framework","options":[{"label":"React","description":"..."}],"multiSelect":false}],"answers":{"Which framework?":"React"}}}}
```

| Item | Status |
| --- | --- |
| `multiSelect` | question field; answer = labels joined by `,` (doc) |
| "Other" free text | Not documented in the pages read. Assumption: put the typed text as the answer value in `answers`. Verify by experiment. |
| Via `PermissionRequest` instead of `PreToolUse` | PoC does it that way (`Pending.swift`); doc excerpt shows only the PreToolUse form. Verify which hook carries `AskUserQuestion` in 2.1.326 |
| `ExitPlanMode` | Hook input carries `plan` and `planFilePath` (read from plan file); PostToolUse `tool_response.{plan,filePath}`. Approval dialog options: auto mode (or "auto-accept edits"), manually approve edits, keep planning (permission-modes doc). Allow via `behavior: allow` plus `updatedPermissions` `setMode` to choose target mode (Assumption: exact `setMode` shape unverified); deny with `message` = feedback for "keep planning" |
| Fallback | Send keys to the pane (`1`/`2`/arrows + Enter) when no hook path works |

## 6. Background Sessions

Observed with Claude Code 2.1.346 in an isolated Herdr 0.9.5 session.
Every file below `~/.claude` in this section is undocumented; the Claude Code docs call the job files unstable.

| Item | Value |
| --- | --- |
| Processes | A background session (`/fork`, `claude --bg`) runs in a worker of the Claude Code daemon (`claude daemon run`). A terminal shows a background session through an attach client: `claude attach <id>`, or `/resume` inside interactive `claude`. |
| `/resume` of a background session | The interactive process moves its own conversation to a new background job and serves as attach client. `SessionStart` runs for the moved conversation, never for the shown session. |
| `~/.claude/sessions/<pid>.json` | One file per process: `sessionId`, `kind` (`interactive`, `bg`), `name`. Attach client after `/resume`: `parkedJobId` (the job of the moved conversation). Worker: `unwatched: true` while no terminal shows the session; the key disappears on attach and returns on detach. A client started with `claude attach <id>` has no file. |
| Hooks and statusline | Run in the worker with the environment of the daemon: `CLAUDE_JOB_DIR` set (documented), `HERDR_PANE_ID` and `HERDR_SOCKET_PATH` of the pane that started the daemon, whichever pane shows the session. |
| Hooks on attach | None in the pane. |
| Screen of an attach client | Session name at the right end of the top border of the prompt box, the line above the prompt line (`❯` in the first column): `──── <name> ─`. A name wider than the terminal is cut at the end with `…` and loses the leading rule (` <start of name>… ─`). A terminal too short for the draft scrolls the prompt line out (`─── ↑ 2 more  <name>… ─`). Draft lines after the first are indented by two columns. No empty line below the footer. |
| `claude agents --json` | `id`, `kind`, `name`, `sessionId`, `cwd`; no field naming a watching terminal. |
| Herdr | `agent_session` stays the session of the interactive client after `/resume`; no `agent_session` at all for `claude attach <id>` from a shell. `pane.report_agent_session` with another Claude session returns `ok` but changes nothing unless `session_start_source` is `clear`, `resume`, or `compact`. |

Dead ends:

- Matching an attach client to its worker by socket: the client connects only to `control.sock` of the daemon.
- `claude attach <id>` from a shell: no process file and no Herdr session, so nothing links the pane to a Claude process file.
- A background session without a name in the border, or two watched background sessions of one name: ambiguous.

## Infeasible or Unverified

- Deterministic permission-mode set: no command; only cycle-and-verify.
- Thinking text: transcript `thinking` is empty here; only duration available.
- Exact "Other" answer format, hook schemas for `Stop`/`PreModelSwitch`, Herdr pane-to-session binding: unverified (see above).
