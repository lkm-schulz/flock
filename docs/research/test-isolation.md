# Test Isolation With A Named Herdr Session

Verified on Herdr 0.9.5. A named session is a separate headless server process with its own sockets and state directory.

## Recipe

```sh
# 1. Start headless named server (no TUI). Strip inherited HERDR_* when run from inside a Herdr pane.
cd /tmp && env -u HERDR_SOCKET_PATH -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
  herdr --session e2etest server &
# prints: api socket ~/.config/herdr/sessions/e2etest/herdr.sock

# 2. Target it
export HERDR_SOCKET_PATH=$HOME/.config/herdr/sessions/e2etest/herdr.sock   # for the app and the CLI
#    CLI alternative: herdr --session e2etest <subcommand>

# 3. Create workspace with shell pane, list
herdr workspace create --cwd /tmp --label e2e     # root pane w1:p1 runs login shell
herdr workspace list; herdr pane list
herdr pane run w1:p1 'echo hi'; herdr pane read w1:p1

# 4. Isolate app data and Codex: throwaway HERDR_VIEW_DIR and CODEX_HOME for the app and for every agent pane
export HERDR_VIEW_DIR=$(mktemp -d)/view CODEX_HOME=$(mktemp -d)/codex
mkdir -p "$HERDR_VIEW_DIR" "$CODEX_HOME"
open -g -n --env "HERDR_SOCKET_PATH=$HERDR_SOCKET_PATH" --env "HERDR_VIEW_DIR=$HERDR_VIEW_DIR" \
  --env "CODEX_HOME=$CODEX_HOME" --env HERDR_VIEW_OFFSCREEN=1 "build/dev/HerdrView Dev.app"
herdr pane run w1:p1 "export HERDR_VIEW_DIR='$HERDR_VIEW_DIR' CODEX_HOME='$CODEX_HOME'; codex"

# 5. Stop only this session, after quitting the app and stopping the Codex daemon of the throwaway CODEX_HOME
codex app-server daemon stop                       # only when $CODEX_HOME/app-server-daemon exists
unset HERDR_SOCKET_PATH
herdr session stop e2etest
herdr session delete e2etest                       # optional, removes stopped session
```

## Offscreen App Windows

Verified on macOS 27.2.1 with two side-by-side displays.
Live checks keep the dev app out of sight of the user: first verify through ChatHarness offscreen renders (`swift run ChatHarness shots`); a live dev-app check runs with the offscreen flag and quits the app afterwards.

```sh
scripts/bundle.sh                                  # dev channel only; the flag is ignored by release builds
scripts/e2e-session.sh start
scripts/e2e-session.sh app                         # dev builds hide windows by default (E2E_OFFSCREEN=0 shows windows)
eval "$(scripts/e2e-session.sh env)"               # HERDR_SOCKET_PATH, HERDR_VIEW_DIR, CODEX_HOME of the copy
herdr pane run w1:p1 "export HERDR_VIEW_DIR='$HERDR_VIEW_DIR' CODEX_HOME='$CODEX_HOME'; codex"   # agent pane, isolated
swift scripts/dev-windows.swift                    # id, bundle id, layer, bounds, visible area, title of each dev window
scripts/shot.sh <window-id|title-substring> out.png
swift scripts/dev-command.swift selectAgent 1        # shell command in every offscreen dev window (list: DevCommand)
DEV_COMMAND_TARGET=dev.herdrview.HerdrView.dev.e2e.<session> swift scripts/dev-command.swift toggleSidebar  # windows of that copy only
scripts/e2e-session.sh stop                        # quits the app
```

| Behavior of a dev build (default; `HERDR_VIEW_OFFSCREEN=0` disables) | Mechanism |
| --- | --- |
| Every app window (main windows, Settings, their sheets) sits below the desktop picture | `OffscreenWindows` sets window level `kCGDesktopWindowLevel - 1` when the window joins its first view |
| Windows sit below all screens, except the title bar strip AppKit keeps on the lowest screen edge | Origin from `OffscreenPlacement.parkingOrigin`; reapplied on every move, resize and screen change |
| App stays inactive | `NSApp.deactivate()` on every activation; `open -g` launch |
| Capture by window ID shows real, live content | `screencapture -l <id>` renders the window backing store regardless of level and position |
| Terminal mirrors keep drawing | The window is always occluded (`occlusionState` without `.visible`) and SwiftTerm pauses drawing in occluded windows; `\.drawsWhileOccluded`, set by `offscreenWindow`, turns off `suspendsRenderingWhenNotVisible` |
| Input reaches the inactive app as commands, not keys | `scripts/dev-command.swift` posts a distributed notification; `DevCommandReceiver`, turned on by `OffscreenWindows` only, performs the command (shell commands, `dockSeconds` to slow the split dock opening for frame captures, `appearance light\|dark`, `chatSend <text>` and `pressKey <chord>` for the prompt of the focused chat, `answerQuestions <a>|<b>` for its questions card) |

- Live check: main window at layer `-2147483624`, bounds `-2560,1388,1100,800` (52 pt strip on the left screen, behind the wallpaper), app inactive; capture showed the sidebar and terminal, and a second capture showed output of a command sent to the pane after launch.
- `dev-windows.swift` lists windows of bundle ids with prefix `dev.herdrview.HerdrView.dev` only; `kCGWindowListExcludeDesktopElements` would hide the parked windows.
- Capture and window titles need the Screen Recording permission of the calling terminal.
- Not verified: Settings window and sheets in offscreen mode, Mission Control, popovers and menus (these open above the desktop picture and stay visible).

## Evidence

- `herdr session list` showed `e2etest running` with its own socket path next to `default`.
- `workspace list` against the e2etest socket returned only workspace `e2e`; default returned its six real workspaces.
- `herdr --session e2etest workspace list` and `HERDR_SOCKET_PATH=<sock> herdr workspace list` both hit the named server.
- After `session stop e2etest`, default stayed `running` with workspaces intact.

## Caveats

- `HERDR_SOCKET_PATH` is inherited inside every Herdr pane (the default socket here). Always set it explicitly, or the app and CLI target the real server.
- Claude Code hooks in `~/.claude/settings.json` (herdr-view-hook.py, herdr-view-stream.py, statusline, herdr-agent-state.sh) are global. A Claude run inside a test pane fires them and writes to `~/Library/Application Support/HerdrView` unless `HERDR_VIEW_DIR` points at a temp dir for the app and for that pane. Shell-only panes do not fire hooks.
- The Codex adapter connects to the app-server daemon of `CODEX_HOME` (default `~/.codex`), and a `codex` TUI starts that daemon. An app or pane without a throwaway `CODEX_HOME` attaches to the daemon, threads and credentials of the user. `scripts/e2e-session.sh app` launches the copy with `CODEX_HOME` set to `$E2E_CODEX_HOME`, else `codex/` in the state directory; `stop` stops the daemon of that `CODEX_HOME`. A Codex pane needs the same `CODEX_HOME`, since the Herdr server passes on its own environment, not the one of the app. Model calls go to `scripts/fake-codex-provider.py` (provider config in its header, `docs/research/codex.md`).
- Not verified: whether panes in the named session export `HERDR_SOCKET_PATH` (my `env | grep` output was garbled).
- Named session keeps its config.toml path under the default config dir (shared global `config.toml`; not checked).
- Stopping the headless server: the backgrounded `herdr server` process exits after `session stop` (not separately checked).
