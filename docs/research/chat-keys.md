# Chat Keys

Flock imports scrolling shortcuts from agent terminals into `shortcuts.json` and leaves the terminal files unchanged.
Import skips Command shortcuts and keys that edit prompt text, including the Codex pager defaults `j`, `k`, and Space.
If every candidate for an action fails those checks, Flock keeps the existing shortcut.
An explicit empty list clears the action.

| Agent | File | Scroll bindings |
| --- | --- | --- |
| [Claude Code](claude-keybindings.md) | `~/.claude/keybindings.json` | `Scroll` context, eight actions, `null` to unbind a sequence |
| Codex | `$CODEX_HOME/config.toml` | `[tui.keymap.pager]`, eight actions, one string or an array, `[]` to unbind |
| Antigravity CLI | `~/.gemini/antigravity-cli/keybindings.json` | `navigation.*`, six actions, arrays of single keys, `[]` to unbind |

All three support page, half page, top, and bottom.
Claude Code and Codex also support line scrolling.
Antigravity uses `navigation.up` and `navigation.down` to move a selection.

Codex accepts up to two strokes such as `ctrl-x ctrl-s`.
Flock skips `leader` sequences during pager import.
In Codex 0.177.4, external keymap edits took effect on restart.
Antigravity uses Bubble Tea names such as `shift+up` and `pgup`.
The Antigravity 1.5.24 reference lacks an example with multiple modifiers, so the order `ctrl+alt+shift` remains unverified.

## Exit Keys

The terminal exit sequences below apply to an idle agent with an empty prompt.
Flock excludes interrupt and exit from import.

| Agent | Ctrl+C | Ctrl+D | Evidence |
| --- | --- | --- | --- |
| Claude Code 2.1.337 | Twice | Twice | Isolated terminal test, both keys reserved |
| Codex 0.177.4 | Once | Once | Isolated terminal test, no quit setting |
| Antigravity CLI 1.5.24 | Twice | Once | CLI reference and binary strings only, protected `cli.exit` and `cli.escape` |
