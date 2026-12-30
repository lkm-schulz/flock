# Flock

Flock is a keyboard-first macOS 26+ app for working with several coding agents at once.
Developers can launch Codex, Claude Code, and Antigravity side by side, read streaming replies, and queue follow-ups with the same shortcuts across providers.
The background service (`flockd`) keeps sessions running when the app closes or restarts.

## Engineering Principles

- Give each piece of state one owner. Define the behavior, failure modes, and lifetime of each interface. Introduce an abstraction when callers need a stable contract or an implementation detail needs to stay private.
- Translate provider events into shared session behavior at the integration boundary. Check runtime capabilities there. Keep provider payloads and workarounds out of views.
- Share protocol types between the app and service. Validate external data at the boundary. Preserve saved sessions across upgrades and test migrations when formats change.
- Preserve prompts, drafts, and message order through interruption, reconnect, and replay. Restored history must never trigger a second send or a new completion notification.
- Show the cause of a failure and what the user can do next. Distinguish cancellation, retry, recovery, and failure.
- Use native macOS controls and commands. Route keyboard input only to the visible, focused pane. Preserve focus, selection, and reading position as content changes.
- Keep parsing and blocking work off the main thread. Update only changed content during streaming. Measure performance changes on long conversations before and after the change.

## Verification

- Reproduce logic bugs with a failing test before fixing them. Cover new behavior through public interfaces, including relevant failure paths and state transitions. Use Swift Testing.
- Check that replay and incremental updates produce equivalent conversations. Include delayed, repeated, or missing events when changing provider handling.
- Test logic independently of layout and copy. Verify visual changes in the running development build and report the scenarios checked.
- Run live integration tests only against disposable sessions. Never send test input to a user's session or modify a user's agent settings.

## Workflow

- Follow `Development.md` for setup and checks. Use the `commit-and-pr` skill for commits and pull requests.
- Install only on explicit request. Use `scripts/install-flock.sh` from a clean, up-to-date `main` checkout. Confirm the helper is idle before replacing the helper. Treat unknown activity as busy.
