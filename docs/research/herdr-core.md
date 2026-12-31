# Herdr Core Terminals

Flock uses Herdr Core (`hc`) for persistent shells and for handing a chat to the agent command-line interface (CLI).
Core manages terminal processes and exposes a flat list of terminals.
Flock stores the workspace, split, and conversation relationships.
[Herdr imports](herdr.md) use a separate server.

## Terminal Identity

| Operation | Identity | Behavior |
| --- | --- | --- |
| New shell | Address returned by `hc run --bg --keep --no-parent` | Flock saves the address as `terminalID`. |
| Discovery | Address from `hc ls --json` | Flock excludes known shell addresses and reserved handoff names. |
| Launch from a shell | Address passed to `hc get --json` | Flock reads `foreground.cwd` because the shell can change directories after launch. |
| Chat handoff | Unique name reserved before launch | Flock can find the CLI even if the launch reply never arrives. |

The `Terminal` view runs `hc attach --history 2000` in SwiftTerm.
A second viewer uses `--observe` so only the controlling viewer sends input and resizes the terminal.

## Preventing Two Writers

[SessionEngine](../../Sources/FlockKit/SessionEngine.swift) disconnects the idle chat and waits for exit before starting the CLI.
Flock saves the reserved name and endpoint environment in both catalog copies before launch.
Recovery from either copy must preserve CLI ownership.

A launch timeout can mean the CLI started and the reply was lost.
Flock checks the saved endpoint for the reserved name.
A failed listing leaves ownership with the CLI.
A successful listing without a live match lets Flock resume the chat.
With `hc ls --all --json`, Flock can report a failed exit even when the CLI finished before the first attach.

An existing Core server can inherit different agent configuration directories from the process that started the server.
[CLIResume](../../Sources/FlockKit/CLIResume.swift) explicitly sets or unsets the home paths and passes resume arguments directly to the executable.
Keep credentials out of the argument list.
