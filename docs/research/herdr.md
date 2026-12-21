# Herdr Integration Surface

Verified against `herdr` 0.9.5, API protocol 22, schema_version 1, on macOS.
Probes ran against the live server; the only mutation was a throwaway workspace (created with `--no-focus`, closed afterwards).

## 1. Socket API

| Item | Value |
| --- | --- |
| Socket path | `$HERDR_SOCKET_PATH` (exported inside Herdr panes, honoured by the CLI), else `~/.config/herdr/herdr.sock` (Unix stream, mode 0600). Named sessions: `~/.config/herdr/sessions/<name>/herdr.sock`. |
| Connection | One request per connection: the server writes the reply and closes. A second request on the same connection gets no reply (broken pipe). |
| Framing | One JSON object per line (`\n`-terminated), request and response |
| Request | `{"id":"<str>","method":"<name>","params":{...}}` |
| Success | `{"id":"<same>","result":{"type":"<kind>",...}}` |
| Error | `{"id":"<same>","error":{"code":"<str>","message":"<str>"}}`, e.g. `invalid_request` |
| Schema | `herdr api schema --json` (JSON Schema 2020-12; roots `request`, `success_response`, `error_response`, `event`, `subscription_event`) |
| Handshake | `ping` returns `{type:"pong",version,protocol,capabilities}`; capabilities include `live_handoff`, `surface_interest`, `health_check` |
| Version check | `herdr status` shows client and server version, `endpoint_compatible` |

Related sockets in the same directory: `herdr-client.sock` (binary client protocol, used by `terminal attach|session`; not documented, do not use directly), `herdr.sock.agent` (symlink to launchd listeners).

### Methods (`request` schema, `oneOf` on `method`)

`ping`, `session.snapshot`, `workspace.{list,get,create,focus,rename,close,move,move_block,report_metadata}`, `tab.{list,get,create,focus,rename,close,move}`, `pane.{list,get,current,layout,edges,neighbor,focus,focus_direction,resize,zoom,read,rename,split,swap,move,close,send_text,send_keys,send_input,input.set,clear,scroll,process_info,wait_for_output,report_agent,report_agent_session,release_agent,report_metadata,...}`, `agent.{list,get,read,send_keys,prompt,rename,focus,wait,start,explain,view.set,view.clear}`, `layout.{export,apply,set_split_ratio}`, `worktree.{list,create,open,remove}`, `notification.show`, `events.subscribe`, `events.wait`, `server.{stop,reload_config,agent_manifests,reload_agent_manifests,live_handoff}`, `integration.*`, `plugin.*`, `command.invoke`, `client.window_title.*`.

### Event subscription (verified)

- `events.subscribe` with `params.subscriptions: [{"type":"<event>"}...]` replies `{"id":..,"result":{"type":"subscription_started"}}`, then the same connection streams one JSON line per event: `{"event":"<name>","data":{"type":"<name>",...payload}}`.
- Subscription types use dots, delivered event names use underscores (`workspace.created` subscribes, `workspace_created` arrives).
- Subscribable types: `workspace.{created,updated,metadata_updated,renamed,moved,reordered,closed,focused}`, `worktree.{created,opened,removed}`, `tab.{created,closed,focused,renamed,moved}`, `pane.{created,closed,updated,focused,moved,exited,agent_detected}`, `layout.updated`, plus parameterised `pane.agent_status_changed` (requires `pane_id`), `pane.scroll_changed` (requires `pane_id`), `pane.output_matched` (requires `pane_id`, `source`, `match`; optional `lines`, `strip_ansi`).
- Parameterised types without `pane_id` are rejected: `invalid_request: missing field pane_id`.
- Observed payloads: `workspace_created`/`tab_created`/`pane_created` carry the full object; `layout_updated` carries the tab layout; `workspace_renamed` carries `{workspace_id,label}`; `workspace_closed` carries `workspace` and `workspace_id`.
- `pane_updated` carries the full pane (title, cwd, revision, scroll, status, agent, agent_session); `label` is omitted when unset.
- `pane.agent_status_changed` arrives under its dotted name with `{agent, agent_status, pane_id, workspace_id}` and no `type` field. Working, done, idle and blocked transitions arrive only through it, without `pane_updated`.
- `pane_agent_detected` carries `{agent, pane_id, workspace_id}`, on release also `released: true, final_status`.
- Claude Code exit (Ctrl+C twice in an idle pane, herdr 0.9.5): `pane_updated` (agent still `claude`), then `pane_agent_detected` with `released: true, final_status: idle`, then `pane.agent_status_changed` with `agent_status: unknown` and no `agent`; `pane get` afterwards has no `agent` and no `agent_session`.
- Claude Code start in a shell pane: `pane_agent_detected {agent: claude}`, `pane_updated` without `agent_session`, `pane.agent_status_changed idle`. The session ID reported by the integration hook arrives without any event; only `pane get` or `session.snapshot` show it.
- `/clear` in a running Claude Code (herdr 0.9.5, Claude Code 2.1.326, typed in the pane and sent with `agent prompt`): one `pane_updated` (terminal title) still carrying the old `agent_session`, then 50 to 70 ms later `pane get` shows the new session; no event carries it.
- `pane.read` styles (herdr 0.9.5): `format: "ansi"` returns SGR sequences; `strip_ansi: false` alone returns plain text, although the schema still lists `strip_ansi`.
- Any line sent on a subscription connection ends the subscription; one connection per subscription list.
- Delivery order: the events of one change arrive in the order of the subscription list, not in causal order (verified by subscribing twice with reversed lists).
- No events for: `pane.rename`, layout resize (terminal or sidebar width change rewrites every layout), workspace or tab aggregate changes (`pane_count`, `agent_status`), workspace renumbering after a close (numbers stay contiguous 1..N), children of a closed tab or workspace.
- `Agent.state_change_seq` increments by one per status change; `completion_seq` equals it while status is done, else absent.
- Focus is server-wide: API focus and keyboard focus in any of two attached TUI clients all change the single `focused_*` IDs; each emits `workspace_focused`, `tab_focused`, `pane_focused`. `workspace.focus` selects the workspace's active tab and that tab's focused pane.
- Fixture of these events: `Tests/HerdrKitTests/Fixtures/herdr-session-steps.json` (throwaway named session).
- Lag: server may reply `events_lost` ("event subscription fell behind retained history; resubscribe and resync with session.snapshot"), strings in the binary. Client must resync via `session.snapshot` after reconnect or `events_lost`.

### Transport recommendation

Direct socket. Reasons: single persistent connection with push events replaces 1 s polling; one `session.snapshot` call returns the whole tree (CLI needs several process spawns); no per-call fork cost; same JSON as the CLI (the CLI wraps requests as `{"id":"cli:<group>:<cmd>","result":...}`). Keep the CLI only for `terminal session observe|control` and `agent attach` (section 3), whose streaming protocol is only exposed through the CLI. Named sessions (`herdr --session <name>`, `herdr session list --json`) run separate servers with their own sockets (section 1).

## 2. Data Model

`herdr api snapshot` (CLI) and `session.snapshot` (socket) return the same snapshot: `result.type="session_snapshot"`, `result.snapshot` with keys `version, protocol, focused_workspace_id, focused_tab_id, focused_pane_id, workspaces[], tabs[], panes[], layouts[], agents[]`.

| Entity | ID format | Fields |
| --- | --- | --- |
| Workspace | `w1` | `workspace_id, number, label, focused, pane_count, tab_count, active_tab_id, agent_status` (aggregate) |
| Tab | `w2:t21` | `tab_id, workspace_id, number, label, focused, pane_count, agent_status` |
| Pane | `w2:p21` | `pane_id, terminal_id, workspace_id, tab_id, focused, cwd, foreground_cwd, terminal_title, terminal_title_stripped, agent_status, scroll{offset_from_bottom,max_offset_from_bottom,viewport_rows}, revision`; agent panes add `agent`, `agent_session` |
| Layout | per tab | `workspace_id, tab_id, zoomed, area{x,y,width,height}, focused_pane_id, panes[{pane_id,focused,rect}], splits[]` (cell units) |
| Agent | keyed by pane | `terminal_id, agent, terminal_title(_stripped), agent_status, agent_session, workspace_id, tab_id, pane_id, focused, state_change_seq, completion_seq, cwd, foreground_cwd, revision` |

- No separate "session" entity inside a snapshot: one server = one session; named sessions are separate servers (`herdr session list`).
- IDs are opaque, stable, never reused after close (tabs, panes). Moving a pane to another workspace issues a new pane ID (`pane move` returns `previous_pane_id`). Workspace IDs are not reused in the probe (`w3`, `w4` gaps; new ones `w9`, `wA`: base-36-like). `terminal_id` (`term_<hex>`) is the stable handle of the PTY; agent-level commands accept pane ID or agent name, not terminal ID.
- Display order (herdr 0.9.5, probed): workspaces by `number` (renumbered 1..N after `workspace.move`); tabs by position in the snapshot `tabs` array, where `number` stays the creation order after `tab.move` (tab numbers continue counting, e.g. 65..76); panes by the in-order walk of the layout split tree (snapshot `panes` and `layout.panes` follow `pane.swap`).
- An unlabelled tab shows the position as label (`tab.move` turned label `1` into `2`).
- Status: `agent_status` in `idle | working | blocked | done | unknown`. `unknown` = no agent or unclassified. `done` vs `idle` depends on server "seen" state (see Seen State). Workspace/tab `agent_status` aggregates children. `state_change_seq`/`completion_seq` increase monotonically per agent (use for change detection).
- Claude session ID: `agent_session = {"source":"herdr:claude","agent":"claude","kind":"id","value":"<uuid>"}` (uuid equals Claude session id; a `path` kind exists via `--agent-session-path`). Only present for agents with a reporting integration (`herdr integration list`).
- Title: `terminal_title` raw (contains glyph prefix e.g. `✳ `), `terminal_title_stripped` clean. cwd: `cwd` (pane) and `foreground_cwd` (foreground process).
- `revision` increments on pane change; usable as cache key.
- Agent kinds: pi, claude, codex, gemini, cursor, devin, agy, cline, omp, mastracode, opencode, copilot, kimi, kiro, droid, amp, grok, hermes, kilo, qodercli, qwen, letta, maki, muse (`herdr agent`).

Trimmed example:

```json
{"agents":[{"pane_id":"w2:p21","terminal_id":"term_660617b300c202a","agent":"claude",
 "agent_status":"idle","terminal_title_stripped":"CLI vs web lead-agent parity",
 "agent_session":{"source":"herdr:claude","agent":"claude","kind":"id","value":"8f5b42a2-..."},
 "cwd":"/Users/.../umbra","state_change_seq":1876,"completion_seq":1876,"revision":6}],
 "workspaces":[{"workspace_id":"w2","number":2,"label":"umbra","pane_count":10,"tab_count":10,"active_tab_id":"w2:t21","agent_status":"done"}]}
```

### Seen State (verified)

Verified on Herdr 0.9.5 in an isolated named session with no TUI client attached; agent states set with `pane report-agent --state working`, then `--state idle`.

| Case | Result |
| --- | --- |
| Agent finishes in a pane of the focused tab (focused pane or sibling) | `idle`, never `done` |
| Agent finishes in a pane outside the focused tab | `done` |
| `pane.focus` on a `done` pane (socket, `{"pane_id"}`) | `idle` in the reply and in the next snapshot; pane becomes `focused_pane_id` |
| `agent.focus` on a `done` pane (`{"target": <pane id>}`) | Same as `pane.focus` |
| `pane.focus` on a sibling of a `done` pane in the same tab | Sibling focused; the `done` pane becomes `idle` (whole tab seen) |

- Seen means "in the focused tab": focus marks every pane of the target tab seen, without any attached client.
- The focused pane never shows `done`, so re-focusing the focused pane has no case to mark seen.
- Stock Herdr 0.9.5 has no mark-seen method (`herdr api schema --json`); focus, which moves every attached client, is the only way to clear `done`. The local Herdr build adds `pane.mark_seen` (`docs/decisions.md`).
- Stock Herdr 0.9.5 answers an unknown method with `{"error":{"code":"invalid_request","message":"invalid request: unknown variant `pane.mark_seen`, expected one of ..."}}` (verified on the Homebrew binary).
- `herdr pane focus` (CLI) only takes `--direction`; focusing a pane by ID needs the socket method or `herdr agent focus <pane>`.

## 3. Terminal Access

| Command | Semantics (verified unless noted) |
| --- | --- |
| `pane read <id> --source visible\|recent\|recent-unwrapped [--lines N] [--format text\|ansi]` | Plain/ANSI snapshot; no side effects, does not mark "seen". `agent read` also accepts `detection`. |
| `pane send-text <id> <text>` | Literal text, no Enter. Verified: text appeared at prompt. |
| `pane send-keys <id> <key>...` | Logical keys (`enter`, `esc`, `ctrl+c`, ...); all validated before any byte is written. Verified `enter`. |
| `pane run <id> <cmd>` | Text + Enter in one call. |
| `agent prompt <t> <text> [--wait]` | Bracketed-paste-aware submit; rejects when blocked (`agent_blocked`). |
| `agent attach <target> [--takeover]` / `terminal attach <terminal_id> [--takeover]` | Raw TTY passthrough. Detach `ctrl+b q`; literal ctrl+b is `ctrl+b ctrl+b`. |
| `terminal session observe <target> [--cols N] [--rows N]` | JSON-lines output stream; read-only. |
| `terminal session control <target> [--takeover] [--cols N] [--rows N]` | JSON-lines in and out; interactive. |

Findings (probes against a throwaway shell pane, plus observe on one live agent pane):

- Works for non-agent panes: `terminal attach term_...` and `session observe|control w9:p1` on a plain shell pane. `agent attach` needs an agent pane; `terminal attach` takes `terminal_id` for any pane. `session observe|control` accept `<target>` as pane ID (verified) or agent name.
- Attach resizes the shared terminal: PTY size of the attacher became pane `viewport_rows` (77 -> 30 -> 20 after `SIGWINCH`); resize propagates live. The server holds one size per terminal, so an attacher can change layout for the main client when the pane is visible there. Not tested against a pane visible in the TUI. Assumption (unverified): main client re-renders at its own size when the attacher detaches.
- A second attacher on the same terminal is refused with "already has an attached client; retry with --takeover" (string in binary; not exercised).
- `observe` does not disturb: on live pane `w2:p21`, viewport stayed 77 rows while observing at 120x40. Observer has its own size (`--cols/--rows`).
- `observe` output lines: `{"type":"terminal.frame","encoding":"ansi","full":true,"width":W,"height":H,"seq":N,"bytes":"<base64>"}`; ends with `{"type":"terminal.closed","reason":"detached"}`. Frames carry ANSI bytes to feed a terminal emulator (e.g. SwiftTerm); `full:true` observed on every frame (delta mode, `full:false`, not observed). Server may reject unsupported encodings ("negotiated unsupported encoding").
- Frame bytes (verified, 0.9.5): every row is placed with CUP (`ESC[r;1H`) and padded to the grid width with spaces; no LF, no autowrap, no soft-wrap information. The first full frame starts with `ESC[2J`; the full frame after `terminal.resize` repaints every row without `ESC[2J`. Delta frames (`full:false`) repaint changed cells with CUP.
- `pane.selection.read` (socket, 0.9.5 schema): `pane_id`, `anchor` and `cursor` (`{row, col}`), optional `content_revision`; returns `{type: pane_selection, pane_id, text}`. Coordinates refer to the Herdr scrollback model, not the mirror grid; not exercised.
- `control` stdin JSON lines (verified, 0.9.5): `{"type":"terminal.input","bytes":"<base64>"}` or `"text":"..."` (not both); `{"type":"terminal.resize","cols":N,"rows":N}` (changed pane `viewport_rows` to 22); `terminal.scroll`, `terminal.mouse`, `terminal.release` (detaches, `reason` `detached`). Invalid lines are ignored with an error on stderr; unknown fields are ignored silently. `control` first frame uses the requested size.
- `terminal.mouse` (verified): `action` down/up/drag/move, `button` left/right/middle (optional), `column`, `row` (0-based, u16), `modifiers` u8 (shift=1, ctrl=2, alt=4; SGR +4, +16, +8). Herdr encodes SGR (1006) per pane mode: dropped without a mouse mode; drag dropped under 1000 only; move dropped without 1003.
- `terminal.scroll` (verified): `direction` up/down, `lines` > 0, optional `column`, `row`. Mouse mode on: one wheel report (`<64`/`<65`) at the cell per message, whatever `lines`. Alternate screen without mouse mode: one cursor key per message, DECCKM-aware (`ESC O A` under `?1h`). Otherwise scrollback moves `lines` (5 then 1 gave offset 6); typing snaps back to bottom.
- `terminal.input` is raw: paste markers and cursor keys pass unchanged whatever the pane modes. No message carries paste, logical keys or focus. Frames and the socket schema carry no mode flags; only the internal client protocol (`herdr-client.sock`) has `mouse_reporting`, `sgr_pixel_mouse`, `alternate_screen_active`.
- Herdr TUI (verified in a named session): always enables mouse (1000/1002/1003/1015/1006), 2004, 1004 outward; translates per pane mode: paste markers stripped when pane has 2004 off, `Up` sent as `ESC O A` under DECCKM, focus events only with 1004, mouse dropped without a mouse mode.
- `terminal attach` (verified): renderer, not passthrough. Enables mouse, 2004 and 1049 outward; strips paste markers when pane has 2004 off; forwards mouse per pane mode; wheel scrolls scrollback 3 lines per notch; no DECCKM translation, no focus reporting (no `?1004h`), no selection or OSC 52. Attaching to a pane visible in the TUI is allowed: the pane takes the attacher PTY size (24x80) and gets its size back (39 rows) after detach.
- `pane.send_keys` encodes per DECCKM (`up` gives `ESC O A`); `pane.send_text` is raw.
- Recommended viewer design: SwiftTerm view fed by `terminal session observe` (read-only, no resize impact) for a preview; `terminal session control --cols/--rows` (or a PTY running `herdr terminal attach`) for interactive use, accepting that resize affects the pane for all clients. Test `--takeover` and TUI-visible resize interplay before shipping.
- `pane read --source recent-unwrapped` works as a fallback without a PTY.
- Hook: `herdr agent view.set|clear` (socket methods) exist; semantics not investigated.

## 4. Keybindings

Format `[keys]` in `~/.config/herdr/config.toml`: each action is a string or array of strings. `herdr --default-config` prints the full commented default file (380 lines, copy in `herdr --default-config`).

Syntax:

- Chord tokens joined by `+`: modifiers `ctrl|shift|alt|cmd|super`, keys: plain, `enter tab esc left right up down f1..f12`, named punctuation (`minus comma period backtick plus ampersand backslash`), brackets as literal `[` `]`.
- `prefix+<key>` requires prefix mode (`prefix = "ctrl+b"` default); anything without `prefix+` is a direct shortcut.
- Indexed range: `1..9` suffix, e.g. `alt+1..9`, `prefix+shift+1..9`, for `switch_tab`, `switch_workspace`, `focus_agent`.
- Legacy `[keys.indexed]`: `tabs = "ctrl"`, `workspaces = "ctrl+shift"`, `agents = "alt"` (modifier prefix for `1..9`); still parsed.
- Custom commands: `[[keys.command]]` with `key`, `type = "shell"|"pane"|"popup"`, `command`, `width`, `height`.
- Empty string = unbound.

Default actions (all `prefix+` unless noted):

| Action | Default |
| --- | --- |
| prefix | `ctrl+b` |
| help / settings / detach / reload_config | `?` / `s` / `q` / `shift+r` |
| open_notification_target | `o` |
| workspace_picker / goto | `w` / `g` |
| new_workspace / rename_workspace / close_workspace | `shift+n` / `shift+w` / `shift+d` |
| new_worktree | `shift+g` |
| previous_workspace, next_workspace, previous_agent, next_agent, focus_agent, open_worktree, remove_worktree, switch_workspace, last_pane, clear_pane, move_tab_*, resize_pane_* | unbound |
| remote_image_paste | `ctrl+v` (direct) |
| new_tab / rename_tab / close_tab | `c` / `shift+t` / `shift+x` |
| previous_tab / next_tab | `p` / `n` |
| switch_tab | `1..9` |
| rename_pane / edit_scrollback | `shift+p` / `e` |
| focus_pane_left/down/up/right | `h` / `j` / `k` / `l` |
| cycle_pane_next / previous | `tab` / `shift+tab` |
| split_vertical / split_horizontal / close_pane | `v` / `minus` / `x` |
| zoom (alias fullscreen) / resize_mode | `z` / `r` |
| toggle_sidebar | `b` |
| navigate_workspace_up/down | `up` / `down` (direct, navigate mode) |
| navigate_pane_left/down/up/right | `h j k l` (navigate mode) |

Local overrides in `~/.config/herdr/config.toml`: `focus_agent = "alt+1..9"`, `previous_agent = "alt+h"`, `next_agent = "alt+l"`, `zoom = ["f9","ctrl+shift+enter"]`, several `ctrl+shift+...` alternates, `[keys.indexed] tabs = "ctrl+shift"`.

`herdr server reload-config` (socket `server.reload_config`): reloads `config.toml` in the running server; verified reply `{"result":{"diagnostics":[],"status":"applied","type":"config_reload"}}`. `diagnostics` lists parse problems. `herdr config reset-keys` backs up config and removes custom keys. Server-side only: keybindings belong to the TUI client; they do not affect the socket API or a native viewer. A viewer wanting Herdr-compatible shortcuts must parse `[keys]` itself (TOML) and merge with the defaults table above.

## 5. Mutations

All via socket methods and CLI (`--no-focus` avoids stealing user focus; creation responses return new IDs: `workspace create` -> `.result.{workspace,tab,root_pane}`, `tab create` -> `.result.{tab,root_pane}`, `pane split` -> `.result.pane`).

| Operation | CLI | Socket method |
| --- | --- | --- |
| Create workspace | `workspace create [--cwd] [--label] [--env K=V] [--focus\|--no-focus]` | `workspace.create` |
| Close / rename / focus workspace | `workspace close <id> [--group]`, `rename`, `focus` | `workspace.close/rename/focus` |
| Move workspace | (socket only) | `workspace.move`, `workspace.move_block` |
| Create / close / rename / focus tab | `tab create [--workspace] [--cwd] [--label]`, `close`, `rename`, `focus` | `tab.*` |

`tab.create` without `cwd` starts the root pane in the current directory of the active pane of the target workspace, not of the focused pane of the session (observed 0.9.5: focused pane in `/etc` of workspace 1, new tab in workspace 2 started in `/usr`, then in `/var` after `cd /var` in the workspace 2 pane).

| Split pane | `pane split [<id>\|--current] --direction right\|down [--ratio] [--cwd] [--env] [--no-focus]` | `pane.split` |
| Close / rename / focus / zoom / resize / swap / move pane | `pane close\|rename\|focus --direction\|zoom\|resize\|swap\|move` | `pane.*` |
| Set split ratio / apply layout | (socket only) | `layout.set_split_ratio`, `layout.apply`, `layout.export` |
| Start agent in existing shell pane | `agent start <name> --kind K --pane ID [--timeout] [-- args]` | `agent.start` |
| Agent input | `agent prompt`, `agent send-keys`, `agent rename`, `agent focus`, `agent wait` | `agent.*` |
| Worktree | `worktree list\|create\|open\|remove` (`--trust-repository` for Git trust) | `worktree.*` |
| Notification toast | `notification show <title> [--body] [--position top-left\|top-right\|bottom-left\|bottom-right] [--sound none\|done\|request]` | `notification.show` |
| Outer window title | `terminal title set\|clear` | `client.window_title.set/clear` |
| Report external state | `pane report-agent`, `report-agent-session`, `release-agent`, `report-metadata`, `workspace report-metadata` | `pane.report_*`, `workspace.report_metadata` |
| Server | `server stop` (kills all pane processes; never call), `server reload-config` | `server.*` |

Reorder semantics (herdr 0.9.5, probed in an isolated session):

| Method | Params | Effect | Reply and events |
| --- | --- | --- | --- |
| `workspace.move` | `workspace_id, insert_index` | `insert_index` is a slot in the order before the move, 0...count (count appends; count+1 fails with `workspace_move_failed`, "out of bounds"); workspaces renumbered 1..N; focus unchanged | Reply `workspace_list`; event `workspace_moved {insert_index, workspace_id, workspaces[]}`, then re-emitted focus events |
| `workspace.move_block` | `workspace_ids[], before_workspace_id` (null appends) | Moves the block before the given workspace | Event `workspace_reordered` |
| `tab.move` | `tab_id, insert_index` | Same slot counting within the workspace of the tab (count+1 fails with `tab_move_failed`); no workspace parameter, so no move to another workspace; `number` unchanged; new tabs append | Reply `tab_list` in new order; event `tab_moved {insert_index, tab_id, tabs[]}` |
| `pane.swap` | `source_pane_id, target_pane_id` (or `pane_id, direction`) | Exchanges the two places in the split tree; sizes stay with the places | Reply `pane_swap {changed, layout}`; event `layout_updated` only |
| `pane.move` | `pane_id, destination {type: tab, tab_id, split, target_pane_id?, ratio?} \| {type: new_tab, workspace_id?, label?} \| {type: new_workspace, label?, tab_label?}, focus` | Moves a pane into a tab, a new tab or a new workspace; pane ID kept within the workspace, new ID across workspaces; emptied source tab closes | Events `tab_closed` (emptied tab), `pane_moved`, `layout_updated` |

Notes: `agent start` never creates or splits panes; the pane must sit at an idle shell prompt. CLI/API closes skip the TUI last-pane confirmation. Verified in probe: `workspace create`, `workspace rename`, `workspace close`.

## 6. Theme

No socket/CLI method returns the resolved theme (assumption: none found in `request` methods list; `server.agent_manifests` is detection data). Theme is config-only, read from `config.toml`:

| Key | Meaning |
| --- | --- |
| `[theme] name` | Built-ins: catppuccin, terminal, tokyo-night, dracula, nord, gruvbox, one-dark, solarized, kanagawa, rose-pine, vesper (local: `vesper`) |
| `[theme] auto_switch`, `dark_name`, `light_name` | Follow host light/dark; `light_name` default shown as `catppuccin-latte` |
| `[theme.custom]` tokens | `sidebar_bg, active_row_bg, selection_bg, panel_bg ("reset" allowed), accent, red, green, text, ...`; values hex, named, or `rgb(r,g,b)` |
| `[theme.custom.light]`, `[theme.custom.dark]` | Per-appearance overrides |
| `[ui] accent`, `status_indicators = "dots"\|"symbols"` | Accent color and status glyph style (local: `symbols`) |
| `[ui.sidebar.agents] rows`, `[ui.sidebar.spaces] rows` | Which tokens the sidebar shows (`state_icon, state_text, workspace, tab, pane, agent, terminal_title(_stripped), branch, git_status`) |
| `[ui.toast] delivery`, `[ui.sound]` | `off\|herdr\|terminal\|system`; sound files under `~/.config/herdr/sounds` |
| `[server] headless_cols/rows` | Virtual terminal size when no client attached (default 120x40) |

For a native app: read `config.toml` directly for `theme.name` / `theme.custom` / `ui.status_indicators` and map the 11 built-in names to own palettes (the built-in palette hex values are not exposed by the CLI; open point). Terminal content colors come from the ANSI frames, not the Herdr theme.

## Open Points

- Behavior of `--takeover` against a pane currently visible in the main TUI client: not tested.
- `herdr-client.sock` protocol not documented.
- `client_shell.surface.set {active}` ("controls pane presentation"): undocumented, not exercised.
- Aggregate order of blocked versus done: not observed together in one tab.
- Built-in theme palette hex values not available from CLI.
