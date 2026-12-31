# Architecture

The macOS app and the `flock` command communicate with the same background service, `flockd`, over XPC.
The service owns the running sessions, so agents can keep working when the app quits.

## Components

```mermaid
flowchart TB
    app["Flock app"] <--> core["Herdr Core"]
    app <--> service["flockd"]
    cli["flock command"] --> service
    service --> core
    service <--> agents["Coding agents"]
    service <--> catalog[("Session catalog")]
```

| Component | Responsibility |
| --- | --- |
| [Flock](../Sources/Flock) | Displays workspaces and conversations in SwiftUI and saves window layouts and unsent drafts. |
| [flockd](../Sources/flockd) | Runs the session engine and the menu bar item. |
| [FlockKit](../Sources/FlockKit) | Defines the XPC protocol for the app, command, and service. The session engine tracks workspaces and sessions, routes commands, and saves the catalog. |
| [Agent runtimes](../Sources/FlockKit/Runtime.swift) | Translate events from Claude Code, Codex, and Antigravity into [conversation items](../Sources/AgentKit/Conversation.swift) that the app can display across providers. |
| [Herdr Core](research/herdr-core.md) | Runs terminals independently of app windows. The service starts terminals, and the app attaches directly to Herdr Core. |

## Session Lifecycle

- **Open**. The [session engine](../Sources/FlockKit/SessionEngine.swift) records the working directory and provider in the catalog. The runtime starts a new conversation or resumes an existing conversation by provider session ID.
- **Send**. The app sends a prompt to the service. When the agent is busy, the available actions depend on whether the provider supports queuing a follow-up or steering the current turn.
- **Display**. The runtime reports new messages, tool activity, and requests for input. The app reads conversation updates and session status from the service.
- **Reconnect**. Reopening the app loads the current catalog from the running service. After a service restart, the engine reads the saved catalog, marks interrupted turns, and reconnects eligible sessions.
- **Archive**. Once work stops, the service can remove a session from the active list while keeping the record available for reopening.
