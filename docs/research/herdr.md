# Herdr Import

Flock reads a Herdr session through `session.snapshot` and attaches to an existing terminal through `herdr terminal attach`.
The observations below come from Herdr 0.9.5 on macOS, API protocol 22.
[Herdr Core](herdr-core.md) runs new Flock terminals.

## Identity and Ownership

[Catalog.legacy](../../Sources/FlockKit/Catalog.swift) orders workspaces by number, tabs by snapshot array position, and panes by split tree order.
Moving a tab leaves the tab number unchanged.
Moving a pane across workspaces changes the pane ID but preserves the terminal ID.

| Identifier | Use |
| --- | --- |
| Pane ID | Locate the source in a fresh snapshot. |
| Terminal ID | Attach to the running terminal, including a plain shell. |
| Provider and agent session ID | Identify the saved conversation across applications. |

[SessionEngine](../../Sources/FlockKit/SessionEngine.swift) checks the source again before import, including the directory and all three identities.
Importing a shell starts a new terminal in the same directory.
Saving an agent to the Library leaves the conversation archived.
Exit the original agent in Herdr before resuming in Flock.
Flock refuses to resume a newly saved session while Herdr still reports the same conversation or Flock cannot verify release.

## Snapshot Timing

[HerdrSocketTransport](../../Sources/HerdrKit/SocketTransport.swift) reads `HERDR_SOCKET_PATH` and falls back to the default session when the variable is missing or empty.
Herdr accepts one newline-delimited JSON request per socket connection.
A subscription keeps the connection open until the client sends another line or disconnects.
Subscription order determines delivery order for events from the same change.

Agent detection can precede the session ID by about 300 ms on Claude Code.
The integration can report the ID without triggering another event.
After `/clear` on Claude Code 2.1.326, the title event still carried the old ID and a fresh pane read showed the replacement 50 to 70 ms later.
Read a fresh snapshot before trusting a cached ID.

## Shared Effects

- Attaching changes the terminal size for other clients until detach.
- Focusing a pane marks every completed pane in the tab as seen, even without an attached client.
- The local Herdr extension `pane.mark_seen` clears one completion without moving focus.
- The local extension `notification.claim` suppresses agent sounds and toasts server-wide while the claim connection stays open.
- Stock Herdr 0.9.5 rejects both extensions with `invalid_request` and an unknown variant message.

Use a [named test session](../testing.md#named-herdr-session) for live checks.
