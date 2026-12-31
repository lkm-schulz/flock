# Testing in Isolation

Never send input to personal sessions or launch the installed Flock app.
Use [ChatHarness](../Sources/ChatHarness/main.swift) first.
The harness uses fake agents and terminals without activating Flock.

## Offscreen Checks

Run from the repository root on macOS.
The width probe measures how much space chat views and controls need in a split.
The subshell keeps the temporary environment out of later commands.

```sh
(
  set -eu
  swift build --disable-keychain --disable-netrc --force-resolved-versions --product ChatHarness
  harness="$(swift build --disable-keychain --disable-netrc --show-bin-path)/ChatHarness"
  root="$(mktemp -d /tmp/flock.XXXXXXXX)"
  mkdir "$root/home" "$root/state" "$root/codex" "$root/shots"
  printf '%s\n' "$root"
  env -i PATH=/usr/bin:/bin HOME="$root/home" \
    FLOCK_STATE_DIR="$root/state" CODEX_HOME="$root/codex" \
    FLOCK_SERVICE="dev.flock.test.$(uuidgen)" \
    HERDR_SOCKET_PATH="$root/unused.sock" \
    "$harness" width-probe
)
```

For screenshots, give the terminal Screen Recording permission and replace `width-probe` with `shots "$root/shots"` or `toolbar-shots "$root/shots"`.
Check that the printed paths contain nonempty PNGs.
If `screencapture` reports `could not create image from window`, the harness can still print a filename and exit successfully.

## Live Checks

The harness starts no test service.
Before sending any input, verify every endpoint in the test client, service, and agent processes.

| Resource | Required isolation |
| --- | --- |
| Flock storage | Set a nonempty `FLOCK_STATE_DIR` under a fresh temporary directory. |
| Flock service | Register a separate test Mach service and set `FLOCK_SERVICE` to the same unique name in client and service. |
| Working directory | Use a disposable directory for each test workspace. Agents can run project hooks and modify files in the selected directory. |
| Agent state | Use disposable `HOME`, `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, and `GEMINI_CLI_HOME` directories, including in terminal panes. Set [`HERDR_VIEW_GEMINI_HOME`](../Sources/AntigravityKit/GeminiHome.swift) to the disposable Gemini configuration directory for Flock. |
| Herdr Core | Use a unique `HC_SESSION` and temporary `XDG_CONFIG_HOME`, `XDG_STATE_HOME`, and `XDG_RUNTIME_DIR`. |

[FlockIPC](../Sources/FlockKit/IPC.swift) uses the service of the installed build unless `FLOCK_SERVICE` overrides the service name.
Setting `FLOCK_STATE_DIR` alone leaves the service connection unchanged.
Stop if a separate service is unavailable.

Avoid the `flock` launcher and bare agent commands that Flock shell aliases route through the launcher.
After a successful service request, the launcher opens the app by bundle ID even when `FLOCK_SERVICE` points to a test service.

## Named Herdr Session

On Herdr 0.9.5, each named session runs a separate server.
Start `herdr --session "$name" server` with a fresh name, a disposable home, and no inherited `HERDR_*` variables.
Set `HERDR_SOCKET_PATH` explicitly to the named socket printed by the server.
A shell inside Herdr can inherit the personal socket.
Pass the disposable agent homes to the server and each agent pane as well as the client.
Verify the named socket and empty workspace list before creating a test workspace.
At teardown, clear `HERDR_SOCKET_PATH` and stop only the named server with `herdr session stop "$name"` in the same disposable home.
