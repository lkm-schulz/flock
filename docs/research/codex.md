# Codex App-Server

Flock checks the server version in the `initialize` reply because the daemon and CLI can update independently.
Flock uses Codex 0.177.4 as the compatibility baseline for the terminal and app-server checks.
[LiveDaemonTests](../../Tests/CodexKitTests/LiveDaemonTests.swift) uses an isolated daemon and a [fake provider](../../scripts/fake-codex-provider.py).

## Subscription and History

Clients receive thread status changes without subscribing.
Turn and item events require a subscription through `thread/start` or `thread/resume`.
Before the first recorded turn, resume can fail because the rollout is missing or empty, or because `list_turns` is unavailable.
Flock reads settings through `thread/read` and retries the subscription.

Use `excludeTurns` on resume and page `thread/turns/list` newest first with `itemsView` set to `full`.
Summary pages omit reasoning.
A `turn/completed` summary can contain only the final message, so retain individual `item/completed` events.
For approvals and synchronous questions, the first client answer wins and `serverRequest/resolved` clears the request on every client.

## Skills and Slash Commands

`skills/list` returns skills by working directory.
The app-server has no method to list built-in slash commands.
[CodexCommands](../../Sources/CodexKit/Commands/CodexCommands.swift) follows the terminal catalog in `tui/src/slash_command.rs` and gives built-ins precedence over skills.

## Terminal Behavior

Sending `/compact` or `/review` as `turn/start` text sends a literal prompt.
Use `thread/compact/start` or `review/start` for the corresponding operation.
Commands such as `/theme` and `/keymap` open terminal views.

Terminal rewind removes the selected turn and later turns while leaving files unchanged.
After `thread/reverted`, an existing subscriber still received items but missed settings updates until another `thread/resume`.

## App-Server Behavior

The fake provider accepts `tool: collaboration.spawn_agent <json>` for models with `multi_agent_version` set to `v2`.

### Async Questions

`request_user_input_async` emits an `agentMessage` with `delivery` set to `async` and a `questions` array.
The turn continues without a `waitingOnUserInput` flag.
The terminal countdown expires without canceling the question.

The question ID is compact JSON `["request_user_input_async","<item ID>",<index>]`.
Replies travel as user text through `turn/steer` during a turn or `turn/start` afterward.
[AsyncQuestionsTests](../../Tests/CodexKitTests/AsyncQuestionsTests.swift) records the exact `<send_user_message_question_reply>` envelope and the 512-byte limit on question text.

### Queued Prompts

The terminal Tab queue stays local.
The server queue starts one turn per entry and echoes `clientUserMessageId` as `userMessage.clientId`.
After interruption, Flock restarts the queue with `thread/queue/start`.

### Subagents and Reviews

A v2 child can start after the parent turn completes and the root reports `idle`.
Track descendants by `parentThreadId` and `rootTurnId`.
A later `subAgentActivity` can update a completed parent turn.
Children accept `turn/interrupt` but reject direct input and queue operations.
Flock also recognizes v1 `collabAgentToolCall` spawns.

An inline review can start an inner turn on the same thread.
Only the outer turn receives `turn/completed`, which ends both turns for activity tracking.

### Background Terminals

A unified-exec command can outlive the starting turn.
History omits the running command until the late `item/completed` arrives with the original turn ID.
Match `thread/backgroundTerminals/list` entries by `itemId` to the rollout `exec_command` call with the same `call_id`.
The original turn ID is in `internal_chat_message_metadata_passthrough.turn_id`.
Terminate one process by `processId` or use `thread/backgroundTerminals/clean` to stop all processes in the thread.
