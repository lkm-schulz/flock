# herdr-core vs Herdr 0.9.5

Researched 2026-11-17 from clones of `herdrdev/herdr-core` (0.1.21 schema, master) and `herdrdev/herdr-app` (CHANGELOG 0.1.16, 2026-11-14).
No `hc` command was run; the running server was untouched.

## Verdict

Adopt later (spike, not migration).
HerdrView is built on the Herdr 1 model (workspaces, tabs, panes, layouts, agent sessions, TUI keymap).
Core has none of that model; it is a flat terminal runtime, and the layout lives in the Herdr 2 desktop app.

## Relationship

| Item | Fact | Evidence |
| --- | --- | --- |
| herdr 0.9.5 (`herdrdev/herdr`) | "Herdr 1": own server, TUI, socket API; not built on core | `herdr-core/AGENTS.md`: "Fresh code. Do not copy from Herdr 1 (herdrdev/herdr)"; local `ps`: `herdr server` pid 5780, no `herdr-core` process |
| herdr-core (`hc`) | Terminal runtime: runs programs, keeps them alive, relays raw bytes, reads status; "draws nothing"; "not a multiplexer: if a feature only makes sense with a layout or a workspace, it does not belong here" | `AGENTS.md` "The rule" |
| herdr-app | "Herdr 2 desktop app: a native GPUI client of herdr-core" (Rust, mods in JS); installer also installs core | `herdr-app/AGENTS.md:3`, `README.md:37` |
| TUI moving onto core? | No signal. The successor is a GUI app (herdr-app), not the TUI. Herdr 1: last release v0.9.5 2026-10-14, commits still on 2026-10-29, not archived; no deprecation notice found in README | `gh api repos/herdrdev/herdr/releases`; Assumption (unverified): Herdr 1 gets wound down as Herdr 2 matures |
| User's machine | `hc` 0.1.20 and `herdr-app` installed (`~/.local/bin`, symlinks dated Nov 11); running server is still Herdr 1 (`~/.local/bin/herdr`, 0.9.5) | `ls -la ~/.local/bin`, `hc --version` |

The running herdr does not use core.

## Core client API

| Topic | Fact |
| --- | --- |
| Transport | Unix socket (named pipe on Windows); JSON-RPC 2.0, newline-delimited ("plain mode"), `hello {framed:true}` switches to binary framing; multiple calls in parallel on one connection. Schema: `schema/hc.openrpc.json` (35 methods), protocol generation 1, "preview, version 0.x", additive-only guarantee enforced by a test against `released.openrpc.json` |
| Embedding | No C ABI, no Swift/Rust client library. Crate `herdr-core` has `lib.rs` with `pub mod`s but workspace `publish = false`; Rust-internal. "Use it from your own app" means speak the socket protocol from any language |
| Methods | `terminal.run/list/get/kill/keep/label/read/attach/send/keys/interrupt/wait`, `file.*`, `machine.*` (SSH cores), `doc.get/set`, `events.subscribe` |
| Terminal state | Not exposed as cells. `terminal.read` returns screen plus history as text. `terminal.attach` gives a raw byte stream: first paint (screen, history, status, title, `CSI ?9001`), then program output. The viewer runs its own VT emulator (herdr-app: libghostty-vt via `ghostty-sys`, `src/vt.rs`; SwiftTerm would fill that role) |
| Input modes | Viewer owns them: it parses DECSET (bracketed paste 2004, DECCKM, mouse 1000-1006, focus 1004) from the stream and encodes keys and mouse itself. Core "never encodes keys". `terminal.keys` is the only core-side encoder, "for the program's current keyboard modes" |
| Attach and size | Many viewers per terminal. Frames: RESIZE (viewer size), FOCUS, FACTS (colors, cell size), CREDIT flow control (256 KiB, repaint if 4 MiB behind). "The last active viewer sets the size" (attached, typed, resized, focused). `observe` viewers never type or resize; with `resize_notifications` they get RESIZE plus authoritative repaint on grid change |
| Events | `events.subscribe`: snapshot then ordered `created/lost/restarted/keep/finished/removed/status/turn/title/labels/size/foreground/doc`, `seq`, 15 s heartbeat, `missed` plus snapshot. `size` event exists (closes our "no layout resize events" gap for terminal grid size) |
| Agent status | OSC 7501 only (`idle/working/done/blocked/error`), reported by the program. "No screen detection, no agent registry, no vendor-specific logic." No Claude session id, no `agent_session`; needs a status reporter in Claude Code (hooks) |
| Workspaces, tabs, splits | Not in core. Herdr 2 keeps them in an opaque doc named `herdr-app` (`doc.get`; `mirror.rs` `Document { spaces: [SharedSpace{id,name,folder,tabs}] }`), app-private and unversioned as API. Core only has terminals, labels, parent/child |

## How herdr-app renders

- Connects to core (`src/hc.rs`, `USES` = `terminal.run/list/kill/label/attach/keep`, `doc.get/set`, `events.subscribe`).
- Feeds attach bytes into libghostty-vt (`src/vt.rs`), reads frames back to draw with GPUI, and uses the emulator to encode keys and mouse.
- HerdrView can take the same path with a raw-byte attach: SwiftTerm `feed(byteArray:)` already tracks 2004, DECCKM, mouse and focus modes from the stream.

## Gains vs current gaps (herdr 0.9.5 integration)

| Gap in `docs/decisions.md` | With core |
| --- | --- |
| Input modes: bracketed paste forced on, no DECCKM, no focus events | Fixed: emulator sees mode sequences in raw stream |
| Pane resize conflicts (control session resizes pane for all clients, 1 s TIOCGWINSZ poll) | Better: per-viewer size, last-active wins; `observe` never resizes; `size` events replace the poll. Still one PTY size, so TUI viewers reflow when HerdrView is active |
| `herdr` CLI subprocess per terminal | Fixed: attach is a channel on one socket connection |
| No layout resize events | Partially: terminal `size` events yes; sidebar and split geometry is app-private doc |
| Mouse/scroll translation by server | Lost: viewer encodes mouse and wheel itself (SwiftTerm does) |

## Costs

- Rewrite `HerdrKit` (model, store, reducer, commands): no workspaces, tabs, panes, `session.snapshot`, focus, rename, `agent_session`, `pane.read` footer probe (`terminal.read` replaces it).
- Spaces and tabs must come from the herdr-app doc (unstable schema) or HerdrView must own layout; then HerdrView is a second Herdr 2 client, not a viewer of the user's current TUI.
- User must switch Herdr 1 TUI to Herdr 2 (herdr-app) with a core, losing the TUI keymap (`config.toml [keys]`) that `KeymapKit` mirrors. Herdr 2 uses `keys.json`.
- Claude status needs OSC 7501 reporting set up; Herdr 1 integration hooks do not apply.
- Preview protocol (0.x), core releases roughly weekly (0.1.20 to 0.1.21).

## Open points

- Whether Herdr 2 reads or migrates Herdr 1 workspaces: not found in docs. Assumption (unverified): none.
- Whether Claude Code emits OSC 7501 out of the box or via the herdr-app integration: not checked.
- Wire sanity checks (attach framing against a throwaway `HC_SESSION`) not run.

## Suggested next step

Spike in a throwaway `HC_SESSION` (scratch XDG paths, never the real core): Swift framed-mode client, attach to a test terminal, feed SwiftTerm, check 2004, DECCKM and mouse.
Keep `HerdrTransport`/`TerminalFeed` protocol boundaries so a core-backed `TerminalFeedFactory` can drop in beside the Herdr 1 one.
