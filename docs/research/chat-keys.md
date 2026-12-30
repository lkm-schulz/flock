# Chat Keys per Harness

Evidence behind Settings › Chat Keys (import from and write to the key settings of each agent terminal app) and the exit keys of each agent terminal.

## Summary

| Harness | Config | Chat actions bound | Interrupt and exit | Exit keys (idle, empty prompt) |
| --- | --- | --- | --- | --- |
| Claude Code | `~/.claude/keybindings.json`, context `Scroll` | line, half page, page, top, bottom (8) | reserved (`ctrl+c`, `ctrl+d`), not configurable | Ctrl+C twice, Ctrl+D twice |
| Codex 0.167.0, 0.174.0 | `$CODEX_HOME/config.toml`, `[tui.keymap.pager]` | line, half page, page, top, bottom (8) | not configurable | Ctrl+C once, Ctrl+D once |
| Antigravity CLI 1.5.24 | `<gemini home>/antigravity-cli/keybindings.json`, `navigation.*` | half page, page, top, bottom (6) | `cli.exit`, `cli.escape` protected | Ctrl+C twice, Ctrl+D once |

## Claude Code

- Format and syntax: `docs/research/claude-keybindings.md`.
- Actions `scroll:lineUp`, `scroll:lineDown`, `scroll:halfPageUp`, `scroll:halfPageDown`, `scroll:pageUp`, `scroll:pageDown`, `scroll:top`, `scroll:bottom` share the names of the chat actions.
- `scroll:fullPageUp` and `scroll:fullPageDown` have no chat action; the chat scrolls a page the same way.
- Defaults bind PageUp, PageDown, Ctrl+Home and Ctrl+End only.
- Unbinding a default requires an entry with value `null`; removing the entry restores the default.
- The last block of a context that binds a sequence decides the sequence.
- Lab (Claude Code 2.1.337, isolated Herdr session): `herdr pane send-keys <pane> ctrl+c ctrl+c` (two keys in one call) quits from an idle, empty prompt, as does `ctrl+d ctrl+d`; one Ctrl+C does not quit. Through the dev app, a single Ctrl+C or Ctrl+D leaves Claude Code running, and a double press quits it.

## Codex

Source: `openai/codex` at commit `2d42293` (tag of 0.174.0).

- `codex-rs/config/src/tui_keymap.rs`: `TuiKeymap` with per-context tables; `pager` holds `scroll_up`, `scroll_down`, `half_page_up`, `half_page_down`, `page_up`, `page_down`, `jump_top`, `jump_bottom`.
- Values: one key string or an array; `[]` unbinds; an absent field keeps the default.
- Key syntax (`normalize`): dash-joined modifiers `ctrl`, `alt`, `shift`, `super` before the key, at most 2 strokes separated by a space; `leader` is not supported.
- `codex-rs/tui/src/keymap.rs:2168`: pager defaults: line Up/`k`, Down/`j`; page PageUp/Shift+Space/Ctrl+B, PageDown/Space/Ctrl+F; half page Ctrl+U, Ctrl+D; top Home; bottom End.
- Letters and Space edit text in the chat prompt, so import leaves them out and write keeps them.
- `codex-rs/tui/src/bottom_pane/mod.rs:264`: `DOUBLE_PRESS_QUIT_SHORTCUT_ENABLED = false`; Ctrl+C on an idle, empty prompt and Ctrl+D quit on the first press.
- Quit and interrupt have no keymap field.

### Lab

Isolated Herdr session, throwaway `CODEX_HOME` with the daemon updater and the CLI update check off, model calls answered by `scripts/fake-codex-provider.py` (`docs/research/test-isolation.md`).
Keys sent with `herdr pane send-keys` to a TUI idle with an empty composer.

| TUI | App-server | Ctrl+C once | Ctrl+D once |
| --- | --- | --- | --- |
| 0.167.0 | daemon 0.174.0 (rollout `source` `vscode`, `cli_version` 0.174.0) | quits ("Disconnected from this task") | quits |
| 0.167.0 `--no-daemon` | embedded | quits (prints session id) | quits |
| 0.174.0 | daemon 0.174.0 | quits | quits |
| 0.174.0 `--no-daemon` | embedded | quits | quits |

- Codex 0.167.0 with `[tui.keymap.pager]` `scroll_up = "alt-k"`, `scroll_down = "alt-j"`: starts without error or warning; `/keymap` lists both as customized Pager bindings (`* Scroll Up alt-k`) and the other six pager fields with the 0.174.0 defaults above, so write needs no version gate.
- Daemon 0.174.0 started from the same `config.toml` without error.
- Dev app on the lab session (Codex 0.167.0 attached to the 0.174.0 daemon): a single Ctrl+C or Ctrl+D in the chat shows "Press ^C again to exit" and leaves Codex running; the double press quits Codex with one key sent, and the shell shows no stray `^C`.

## Antigravity CLI

Sources: keybinding reference of the CLI (`agy` 1.5.24) and strings of the binary.

- File: one JSON object, action name to an array of keys; `[]` disables; an absent action keeps its default.
- Key syntax: Bubble Tea names, single keys only (`shift+up`, `pgup`, `pgdown`, `ctrl+home`).
- Actions and defaults: `navigation.half_page_up` (`shift+up`), `navigation.half_page_down` (`shift+down`), `navigation.page_up` (`pgup`), `navigation.page_down` (`pgdown`), `navigation.go_to_top` (`ctrl+home`), `navigation.go_to_bottom` (`ctrl+end`, assumed from the binary strings).
- `navigation.up` and `navigation.down` move a selection, not the transcript: no line scroll.
- `cli.exit` and `cli.escape` are protected and cannot be rebound.
- Ctrl+C on an idle prompt asks for a second press; Ctrl+D exits on the first press.
- Not verified in a lab session: the trust prompt of the CLI writes to the gemini home of the user.
- Modifier order in written keys (`ctrl+alt+shift+<key>`) is assumed; the reference shows no multi-modifier example.
