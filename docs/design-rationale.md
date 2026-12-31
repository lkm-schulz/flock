# Design Rationale

## Session Ownership and Recovery

Chat and the terminal must never write the same conversation concurrently.
Before handing a saved, idle conversation to the command-line interface (CLI), `flockd` closes the chat connection and records the terminal name in both recovery snapshots.
The CLI can start even when the launch request times out.
Across restarts, Flock resumes chat only after a successful Herdr Core listing confirms CLI exit.

A lost reply does not prove a send failed.
An agent can accept a prompt and run a command before disconnecting.
After sign-in, Flock can submit a held message once if the draft and session remain unchanged.
Flock never automatically resends a submitted message.

Draft restoration matches terminal ID first and pane ID second.
In Herdr, a workspace move could change the pane ID, and a server restart could change the terminal ID.
In Flock, the pane ID stays stable when CLI handoff changes the terminal ID.

Pasted images need separate retention because a transcript can reference an image by path alone.
Flock mirrors attachment claims in both recovery snapshots so recovery cannot turn a shared image into a deletion candidate.
An older reader must reject a newer schema before decoding the payload or attempting backup recovery.

## Agent Boundaries

### Claude Code

`claude -p` skips interactive folder trust and can run project hooks at startup.
Flock checks the resolved path, device, and inode of each approved folder so a replacement checkout requires fresh consent.
Account commands run in a private directory because Claude Code can execute a project `apiKeyHelper` and an agent can write to the temporary directory.

Claude Code can silently accept an unknown `--agent`, so Flock verifies the requested role against the initialization reply.
The reply omits the checkout path, and a `WorktreeCreate` hook can choose another location.
Flock reads the working directory of the child process before starting the conversation.

Every tool approval includes `updatedInput`, even for unchanged input.
In Claude Code 2.1.326, `ExitPlanMode` stayed open after an `allow` without the input.
Flock reuses the decision format for `can_use_tool` over standard input and output.

### Codex

Flock implements WebSocket directly over the Unix socket of the Codex daemon.
In a Network.framework probe, `NWConnection` connected but never sent the HTTP upgrade.
`URLSessionWebSocketTask` offers no Unix socket endpoint.

For history, Flock requests full items from `thread/turns/list`.
Summary pages omit reasoning, and `thread/items/list` omits turn status.
Flock asks for confirmation before sending `!` commands because Codex runs the commands outside the sandbox and records output in the thread.

Restarting the daemon to reload one thread would interrupt every client.
In Codex 0.180.0, unsubscribing left the thread loaded and reverting retained the old compaction threshold.
Flock archives and unarchives the thread before resuming.
Cancellation between requests could leave the thread archived, so the pair runs independently of caller cancellation.

### Antigravity

Antigravity activates a fork without replaying the parent history.
Flock requires both fork and load capabilities and loads the child on a fresh connection.

## Sleep and Service Updates

An agent can retry a request after sleep and read the full context again after the prompt cache expires.
`flockd` cancels idle compaction and suspends working agents while leaving child commands running.
Suspending the shared Codex daemon also pauses other clients.
The updater must pause with the daemon to prevent replacement during suspension.

When the user stops a paused turn, `flockd` writes the interrupt before resuming the process.
Otherwise the agent can issue another request first.
A failed write leaves the group suspended.
On service shutdown, `flockd` must release the shared daemon for other clients.

macOS can cache a launch constraint by job label and reject a signed service under a label previously used for an ad hoc build.
The bundle script appends the code hash to the `launchd` label for ad hoc builds.

## Windows and Terminals

### Mail-Style Shell

AppKit tracking separators keep toolbar sections aligned with split dividers during sidebar animation.
With SwiftUI toolbars, titles jumped during reveal and an empty title container intercepted clicks.

### Sidebar Hover Peek Assertion

Resize a collapsed sidebar only after `NSSplitView.isSubviewCollapsed` confirms collapse.
A synchronous resize during animation can leave the item expanded when the split view finishes collapsing.
Hovering at the window edge then triggers “Cannot peek a view that is uncollapsed.”
`ChatHarness sidebar-toggle-probe` checks both states after rapid toggles.

### Window Behavior

Without an explicit Cancel button, SwiftUI ignored Return in the close dialog despite the default action shortcut.

AppKit can discard window state after bundle replacement despite `NSQuitAlwaysKeepsWindows`.
Relaunch restores the saved layouts only when AppKit decoded no state.

Window alpha fades controls and text.
Flock applies opacity to backgrounds and uses the system blur radius because adjustable blur requires private APIs.

### Terminal Control

Terminal control follows focus so the grid fits the split receiving input.
Other views of the same Herdr Core terminal use `hc attach --observe`.
Flock waits for the previous controller to detach before transferring control.

With frame feeds (`TerminalFeed`), fitting the grid to the split avoids cropping output.
A control feed restores the previous size on close when the original size is known.
SwiftTerm prevents subclasses outside the module from overriding `draw`, so `terminal.frame.screen` measures through the run loop commit and includes more than drawing time.

## Text and Scrolling

Reading `NSTextView.layoutManager` switches prompt input to TextKit 1.
Flock measures with TextKit 2 after SwiftUI updates and outside editing transactions.
Inline predictions default to off because candidate generation coincided with two `NSRangeException` crashes during layout.
The cause remains unverified because the offscreen `prompt-stress` window never starts a prediction session.

The main transcript measures a bounded window of rows together in a `VStack`.
A tall reply skewed `LazyVStack` height estimates enough to leave the viewport blank at the reported end.
Scrolling to the end again had no effect, and batching history pages made the failure more frequent.
Flock batches only live text deltas.
`ChatHarness long-reply-probe` checks visible text after paging, appends, and streaming.

On macOS 26, scroll views draw the toolbar edge effect.
A hard top edge keeps transcript text from showing behind titles, and a soft bottom edge avoids a line above the prompt.
An opaque band hides rectangular redraw artifacts in inactive windows.
A separate empty scroll view backs the terminal toolbar because wrapping the terminal in a scroll view caused a constraint update loop.

One TextKit 2 text view allows selection across prose, code, and tables.
Separate SwiftUI text views limited selection to one block.
In the inactive offscreen harness, `NSWindow.sendEvent` misses tracking areas.
`ChatHarness hover` delivers pointer movement directly to tracking area owners so the check exercises redraw after hover.
