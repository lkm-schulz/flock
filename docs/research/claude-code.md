# Claude Code

Flock uses `claude -p` with `stream-json` for live sessions and reads saved transcripts to restore history.
The transcript observations below come from Claude Code 2.1.326 through 2.1.346.
The format is internal, so `TranscriptParser` skips unknown records and blocks.

## Transcript Records

Claude Code appends JSON lines to `~/.claude/projects/<slug>/<session_id>.jsonl`.

| Record | Interpretation |
| --- | --- |
| `user` | `message.content` can hold text or blocks, including `tool_result` linked by `tool_use_id` |
| `assistant` | One record per content block, with a shared `message.id` across text, thinking, and parallel tool calls |
| `system` | `turn_duration` marks a turn boundary even when `pendingBackgroundAgentCount` is positive |
| `attachment` | A `queued_command` can carry a prompt or a task notification |
| `permission-mode`, `ai-title` | Metadata outside the conversation graph |

### Rewind and Branches

Restoring a conversation in the terminal returns the selected prompt to the editor and leaves the transcript unchanged.
The next prompt links to the predecessor of the selected prompt.
[TranscriptBranch](../../Sources/ClaudeKit/TranscriptBranch.swift) follows `parentUuid` from the newest node to recover the active branch.
Parallel tool results can fall outside that chain because each result links to the corresponding call.
Flock retains assistant records sharing an active message ID and results whose parents remain active.

### Subagents and Background Shells

The file `<session_id>/subagents/agent-<id>.meta.json` links the agent to the parent `toolUseId` before the first result.
The adjacent JSONL file contains the subagent history.
A killed agent can lack a `finished` flag.

A `Bash` result with `toolUseResult.backgroundTaskId` identifies a background shell even when the command started in the foreground.
Both agents and shells can finish through a `<task-notification>` in a user record or queued attachment.
Some notifications omit `<tool-use-id>`, repeat a task ID, or list several orphaned tasks.
Stopping all agents produced a single `agents_killed` record without individual notifications.
In 49 observed shell stops, the successful `TaskStop` result was the final record for the task.

## Terminal Prompt History

### Queued Prompts

An `enqueue` record alone does not establish delivery.
Claude Code can absorb a prompt mid-turn as a `queued_command` attachment or start the next turn with a `user` record.
For `/compact`, the `compact_boundary` and `isCompactSummary` records precede the command and output.
The boundary links to earlier history through `logicalParentUuid` when `parentUuid` is null.

### Withdrawn Prompts

In 2.1.327, Escape before the first assistant record restored the prompt to the editor, even during extended thinking.
The next prompt skipped the withdrawn record or started a new root after withdrawal of the first prompt.
Escape after assistant text left an interruption record instead.

## Live Requests

Flock answers `can_use_tool` control requests over standard input.
For `AskUserQuestion`, `updatedInput.answers` maps question text to selected labels.
Duplicate question text makes answers ambiguous.
Flock preserves the original questions and joins multiple answers with commas.

## Statusline

[StatusSnapshot](../../Sources/ClaudeKit/StatusSnapshot.swift) decodes optional fields from Claude Code [statusline input](https://code.claude.com/docs/en/statusline).
`context_window.current_usage` counts input, cache creation, and cache read tokens for current context.
`total_input_tokens` and `total_output_tokens` are cumulative.
`rate_limits` reset times can be Unix seconds or ISO 8601 strings.
Permission mode comes from the transcript or runtime.
