# Claude Code Keybindings Research

Claude Code 2.1.326 (`claude --version`). Sources: https://code.claude.com/docs/en/keybindings, https://code.claude.com/docs/en/checkpointing, https://code.claude.com/docs/en/commands, experiment in a throwaway Herdr workspace (closed afterwards).

## File Format

- Path `~/.claude/keybindings.json`, hot-reloaded, created by `/keybindings`.
- Local example (`~/.claude/keybindings.json`): one block `context: Scroll` with `alt+k`: `scroll:lineUp` etc.
- Shape: `{"$schema", "$docs", "bindings": [{"context": "Chat", "bindings": {"ctrl+e": "chat:externalEditor", "ctrl+s": null}}]}`.
- `null` unbinds a default. User bindings merge over defaults per context.
- Action name `namespace:action`; `command:<name>` runs `/<name>` (e.g. `"meta+g": "command:compact"` in `Chat`).
- Keystroke: modifiers `ctrl|control`, `shift`, `alt|opt|option|meta`, `cmd|command|super|win` joined by `+`; keys `escape|esc enter|return tab space up down left right pageup pagedown home end backspace delete wheelup wheeldown`; case-insensitive.
- Chord: space-separated keystrokes, 3 s timeout (`ctrl+x ctrl+e`).
- Reserved (not rebindable): Ctrl+C, Ctrl+D, Ctrl+M, Ctrl+[, Ctrl+I, Ctrl+H.
- Contexts: Global, Chat, Autocomplete, Settings, Confirmation, Tabs, Help, Transcript, HistorySearch, Task, ThemePicker, Attachments, Footer, MessageSelector, DiffDialog, DiffPanel, ModelPicker, EffortSlider, Select, Plugin, AbovePrompt*, Pane*, Agents, Scroll.
- Invalid entries: warning in debug log (`--debug`), binding skipped, default stays.

## Defaults Relevant to Prompt and Chat

| Context | Action | Default | Class |
| :- | :- | :- | :- |
| Global | `app:interrupt` | Ctrl+C | App chat keymap (`chat-keys.json`), not routed from this file: native while working (interrupt) or with a draft (clear draft); idle with empty draft: app holds the press and shows "Press Ctrl+C again to exit" for 800 ms; a second press sends `ctrl+c` twice (`ExitKeyPress`) |
| Global | `app:exit` | Ctrl+D (twice) | App chat keymap: with a draft, text view (delete forward); empty draft: same hold and double press as Ctrl+C, then `ctrl+d` twice |
| Global | `app:toggleTodos` | Ctrl+T | Native: app renders todos from transcript (TodoWrite); no key needed |
| Global | `app:toggleTranscript` | Ctrl+O | Native: app is the transcript view; do not forward |
| Global | `app:redraw` | unbound | n/a |
| History | `history:search` | Ctrl+R | Native: app prompt history (own data); forwarding opens TUI dialog the user cannot see |
| History | `history:previous/next` | Up / Down | Native: prompt bar history from transcript; Up in an empty prompt first takes back queued prompts (see Queued Prompts) |
| Chat | `chat:cancel` | Escape | Forward `esc` (interrupt turn) |
| Chat | `chat:clearInput`, `chat:clearScreen` | Ctrl+L, Cmd+K | Redraw only; ignore |
| Chat | `chat:killAgents` | Ctrl+X Ctrl+K | Forward chord (rare) |
| Chat | `chat:cycleMode` | Shift+Tab | Forward `shift+tab` (no setter; read result from footer or `permission-mode` record) |
| Chat | `chat:modelPicker` | Meta+P | Native: own picker + `/model <name>` |
| Chat | `chat:fastMode` | Meta+O | Native: `/fast on\|off` (argument form exists) |
| Chat | `chat:thinkingToggle` | Meta+T | Forward `alt+t` (no slash argument found); Assumption (unverified) |
| Chat | `chat:submit` | Enter | Native: `agent prompt` |
| Chat | `chat:queueSubmit` | Ctrl+X Enter | Native: submit while busy queues anyway (commands doc: queued mid-turn) |
| Chat | `chat:sendNow` | Ctrl+Enter, Ctrl+X Ctrl+S | Forward chord `ctrl+x ctrl+s` |
| Chat | `chat:newline` | Ctrl+J | Native: prompt bar editor |
| Chat | `chat:undo` | Ctrl+_ | Native: text view undo |
| Chat | `chat:externalEditor` | Ctrl+G, Ctrl+X Ctrl+E | Native: prompt bar is the editor; do not forward (opens `$EDITOR` in the pane, invisible) |
| Chat | `chat:stash` | Ctrl+S | Native possible (app-side stash of draft); forwarding stashes TUI input, which is empty |
| Chat | `chat:imagePaste` | Ctrl+V | Native: app attaches image; sending needs a file path in the prompt or forward `ctrl+v` (TUI reads the clipboard of the machine running Claude Code) |
| Chat | `command:<name>` | unbound | Native: `agent prompt "/<name>"` |
| Chat | `abovePrompt:*`, `voice:pushToTalk` | various | Ignore |
| Task | `task:background` | Ctrl+B, Ctrl+X Ctrl+B | Forward `ctrl+b` |
| Autocomplete | accept/dismiss/previous/next | Tab, Esc, Up, Down | Native: app has own slash and file completion |
| Confirmation | `confirm:yes/no/next/previous/toggle/cycleMode` | Enter, Esc, Down, Up, Space, Shift+Tab | Native: request cards via hooks; forward keys as fallback |
| Transcript | `transcript:exit`, `toggleShowAll` | q/Esc, Ctrl+E | Not applicable |
| HistorySearch | next, accept, cancel, execute, cycleScope | Ctrl+R, Esc/Tab, Ctrl+C, Enter, Ctrl+S | Not applicable (see `history:search`) |
| ModelPicker | decrease/increaseEffort, thisSessionOnly | Left, Right, s | Native: `/effort <level>` |
| EffortSlider | decrease/increase, toggleUltracode, thisSessionOnly | Left, Right, Tab, s | Native: `/effort <level\|auto\|status>` |
| Select | next, previous, pageUp/Down, first, last, accept, cancel | Down/J/Ctrl+N, Up/K/Ctrl+P, PageUp/Down, Home, End, Enter, Esc | Forward only when driving a TUI dialog |
| MessageSelector | uses Select actions; Home/End jump to ends | see Select | Rewind picker; see Rewind |
| Scroll | `scroll:*`, `selection:*` | PageUp, PageDown, Ctrl+Home, Ctrl+End (`scroll:pageUp`, `pageDown`, `top`, `bottom`); other scroll actions unbound | App chat keymap (defaults embedded in `ClaudeDefaults`); Settings › Chat Keys imports and writes the `Scroll` context (`docs/research/chat-keys.md`) |
| Footer | next/previous/up/down/openSelected/clearSelection/close | Right, Left, Up/Ctrl+P, Down/Ctrl+N, Enter, Esc, x | Native: Down, Up, Enter, Esc on the subagent tray; Forward `down`, `up`, `enter` (never `esc`, never `x`) to message a subagent, see `claude-code.md` §3 Messaging Subagents |

Classification legend: Native = app does it with own UI plus slash command or data it already has; Forward = only by sending the key to the pane.
Sends via Herdr key names (`herdr agent send-keys <TARGET> <KEY>...`, `esc` canonical; `up`, `down`, `enter`, `ctrl+c` verified accepted in the experiment; `alt+t`, `ctrl+x` chords not tested).

## Queued Prompts

Experiment in a throwaway Herdr session, Claude Code 2.1.326: two prompts (`queued alpha`, `queued beta`) sent with `herdr agent prompt` while a turn generated text.

- While prompts are queued, the transcript view lists each as `› <text>` with `Queued · ctrl+enter to send now`, and the empty input shows the placeholder `Press up to edit queued messages`.
- Up in the empty input moves all queued prompts into the input at once, oldest first, joined by newlines (`queued alpha` / `queued beta` on two lines), and removes them from the queue: the `Queued` rows disappear and the turn ends without submitting them.
- Further Up and Down presses move the cursor inside the multi-line input; history recall does not start. The text stays in the input after the turn ends.
- With an empty queue, Up recalls history (`History 7/7` header above the input).
- Ctrl+L does not clear the input. Ctrl+U deletes the text before the cursor on the current line; on an empty line it deletes the newline before it, so two presses per line empty a multi-line input (`ctrl+y to paste deleted text` hint); on an empty input it does nothing.
- Queued prompts reach the transcript only when Claude Code takes them from the queue (`queued_command` attachment), so the pending bubbles of the app are exactly the queue, as far as the app sent them.
- Not verified: prompts with image attachments in the queue (presumably restored as image chips, which Ctrl+U does not remove).

### Mirroring

Up in the empty prompt bar while Claude works and the app shows queued bubbles: the bubbles move into the prompt bar, joined by newlines, and the app sends `up` plus Ctrl+U twice per line to the pane (`AgentController.discardQueuedPrompts`), so the queue in Claude Code and the pane input are empty again. The app does not read the pane input back: the queued text is known from the sent prompts, and reading the TUI input box is fragile. Queues with attached files keep history recall, since their image chips would stay in the pane input.

## Rewind

### Behavior

- Open: `/rewind` (aliases `/checkpoint`, `/undo`) or Esc Esc on an empty prompt (non-empty prompt: double Esc clears the text instead). Source: checkpointing doc.
- `/rewind` takes no argument (commands doc row `/rewind`, no argument listed). `claude --help` has no rewind flag (`grep -i rewind` empty); only `--fork-session` for resume.
- Checkpoint = one per prompt that starts a turn; file snapshots for the last 100; saved with the conversation.
- Actions after choosing a message: Restore code and conversation, Restore conversation, Restore code (two code options only when tracked file changes exist), Summarize from here, Summarize up to here, Never mind. Restored conversation puts the original prompt back into the input field.
- Limits: Bash-only changes, subagent edits, external edits, symlinks and hard links not restored; mid-turn typed messages can be marked "No code restore"; snapshots expire after about 30 days.
- Non-interactive paths: none found. `/branch [name]` forks at the current point only; `claude --continue --fork-session` forks whole sessions. Hooks cannot trigger rewind (assumption, unverified: no hook output field found in docs read). Checkpoint file format not researched.

### Observed TUI (experiment, Claude Code 2.1.326, 3 prompts)

- Esc Esc (`herdr pane send-keys esc esc`) opened a "Rewind" list: one entry per prompt in transcript order, oldest first, each with "No code changes" or a file count, and a final `❯ (current)` row, selected initially.
- `up up enter` selected the second prompt from the end ("reply only: two") and opened the action list: `1. Restore conversation`, `2. Summarize from here`, `3. Summarize up to here`, `4. Never mind` (no code options since no code changes).
- One Esc from the action list returned to the message list (inferred from the dialog still showing after the second Esc earlier; the final state was the empty prompt after further Esc); two Esc in total were sufficient to cancel in the test.
- The picker rows are labeled with the full prompt text; count of Up presses from the initial row = (number of user prompts after the target) + 1 for target index N of M: presses = M - N + 1.

### Driving Reliably

1. Compute the target position from the transcript: M = count of rewindable prompts, N = target index. Rewindable = prompts that start a turn; the picker excludes tool results, slash command output and (assumption, unverified) some commands; queued mid-turn messages appear marked. Mismatch with the transcript count is the main risk.
2. Require the pane idle with an empty prompt; Esc Esc during a turn interrupts instead of opening the picker; non-empty input is cleared.
3. Send `esc esc`, then `herdr pane read` and verify the "Rewind" header and the row count (parse the rows).
4. Send `up` x presses (or `home` then `down`; `select:first/last` default Home/End, "Home and End jump to either end" per doc), read, and verify the highlighted row text equals the target prompt before `enter`.
5. Choose the action by number key (docs: number key selects immediately) after verifying the action list text; read back after.
6. On any mismatch send `esc` until the prompt is empty and surface the reason.

Failure modes:
- Picker has fewer or more rows than the transcript (compacted history, `/clear` adds a `/resume <session-id> (previous session)` entry at the top, 100-checkpoint cap, sidechain or hook-injected prompts).
- Duplicate prompt text makes text verification ambiguous; use position plus text.
- User typed in the pane meanwhile; turn running; terminal narrower than rows (wrapped or truncated prompt text).
- Custom `keybindings.json` rebinding Select or `MessageSelector` keys (app must read the file) or `chat:cancel`.
- Restore code fails ("No files were restored", skipped symlinks) shows only as a TUI message.
- Race between sends: send keys in one `send-keys` call with all keys, or read between steps.

### Recommendation

Do not build message-targeted rewind as blind key counting. Offer it as a verified drive: `esc esc`, read and match picker rows against transcript user prompts, move with Up, verify the highlighted text, then `enter` plus number key for the action; abort with `esc` on any mismatch. For a first version, forward `esc esc` and show the TUI picker (the app already mirrors the pane), and add the guided drive afterwards. Exposing "restore code" choices requires reading the action list from the pane because option availability depends on tracked changes.

## Mirroring Plan

- Parse `~/.claude/keybindings.json` over embedded defaults (as `KeymapKit` does for Herdr), resolve per context, and expose only the Chat and Global actions classified above.
- Chords: translate to a `send-keys` sequence; unknown key names to Herdr yield an error to show the user.
- Refresh the embedded default table with the Claude Code version (docs table above lists 2.1.326-era defaults).
