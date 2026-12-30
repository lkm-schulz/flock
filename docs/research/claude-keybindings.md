# Claude Code Keybindings

Claude Code reloads `~/.claude/keybindings.json` on change.
Flock imports a snapshot of supported shortcuts into `shortcuts.json`.
[ClaudeDefaults.swift](../../Sources/KeymapKit/ClaudeDefaults.swift) records the [Claude Code defaults](https://code.claude.com/docs/en/keybindings) for version 2.1.326.

## Binding Resolution

Each block in the `bindings` array names a context and maps key sequences to actions.
The last entry for a sequence in the same context wins.
A value of `null` removes the binding, while deleting the override restores the default.
Claude Code reserves Ctrl+C, Ctrl+D, Ctrl+M, Ctrl+[, Ctrl+I, and Ctrl+H.

Separate strokes with spaces, as in `ctrl+x ctrl+e`.
The timeout between strokes is three seconds.
`meta` means Option and `super` means Command.

## Import

Flock checks `Chat`, `Task`, then `Global`.
The first match shadows later contexts even when Flock skips the matching action.
Otherwise a terminal-only shortcut could trigger an unrelated action after import.

| Action | Claude Code default | Flock handling |
| --- | --- | --- |
| Model picker and fast mode | Option+P and Option+O | Native controls |
| Cycle permission mode | Shift+Tab | Agent mode change |
| Previous and next prompt | Up and Down | Prompt history |
| External editor | Ctrl+G or Ctrl+X Ctrl+E | Edit the Flock draft |
| Queue message | Ctrl+X Enter | Queue the draft |
| `command:<name>` | Unbound | Run `/<name>` or open the corresponding model, effort, or fast mode control |
| Background task, toggle thinking, and stop agents | Ctrl+B or Ctrl+X Ctrl+B, Option+T, and Ctrl+X Ctrl+K | Skip terminal keystrokes |
| Scroll page and jump to ends | Page Up, Page Down, Ctrl+Home, and Ctrl+End | Separate [chat key import](chat-keys.md) |

Flock skips custom sequences that begin with an editing key or contain Command.
The embedded defaults remain available even when a sequence would fail the custom shortcut check.
