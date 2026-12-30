import AgentKit
import Foundation

/// Background shells of one Codex thread: unified-exec commands that outlive their turn (docs/research/codex.md Q12,
/// Background Terminals). Pure.
///
/// Contract:
/// - `record` notes the process of every `commandExecution` item that has one; only such items can become shells.
/// - A recorded item becomes a shell (`adopt`) when its turn completes while it still runs, or when the daemon lists it
///   (`listed`). A command still running inside its turn is a running tool, no shell: Codex reports no yield.
/// - Shell state follows the item: running while it runs; `completed`; `failed`; `stopped` for an interrupted or
///   declined item, and for an item that ends failed after `terminating` (Codex completes a terminated command
///   `failed`: exit code -1 after `terminate`, 143 after `clean`).
/// - A shell the daemon list omits while its item still runs is `stopped`: the daemon no longer runs its process, so
///   its item never completes.
/// - A listed process without a known item shows from the list entry (command, no start).
/// - Shells keep first-adoption order.
struct BackgroundTerminals {
    private var processes: [String: String] = [:]
    private var order: [String] = []
    /// List entries by item id, from the latest list.
    private var listed: [String: WireBackgroundTerminal] = [:]
    /// Items whose process the latest list omitted.
    private var gone: Set<String> = []
    private var terminated: Set<String> = []

    var isEmpty: Bool { order.isEmpty }

    mutating func record(itemID: String, processID: String) {
        processes[itemID] = processID
    }

    /// Makes the recorded command `itemID` a shell; no effect for an item without process.
    mutating func adopt(_ itemID: String) {
        guard processes[itemID] != nil, !order.contains(itemID) else { return }
        order.append(itemID)
    }

    /// Applies a complete `thread/backgroundTerminals/list` result.
    mutating func listed(_ terminals: [WireBackgroundTerminal]) {
        listed = Dictionary(terminals.map { ($0.itemId, $0) }, uniquingKeysWith: { $1 })
        for terminal in terminals {
            processes[terminal.itemId] = terminal.processId
            if !order.contains(terminal.itemId) { order.append(terminal.itemId) }
        }
        gone = Set(order.filter { listed[$0] == nil })
    }

    /// The user stops the shell `itemID`.
    mutating func terminating(_ itemID: String) {
        terminated.insert(itemID)
    }

    /// Process of the command item `itemID`.
    func processID(of itemID: String) -> String? { processes[itemID] }

    /// Shells in adoption order; `item` looks up conversation items by id.
    func shells(item: (String) -> ConversationItem?) -> [BackgroundShell] {
        order.compactMap { id in
            guard let found = item(id), case let .tool(tool) = found.content else {
                return listed[id].map { terminal in
                    BackgroundShell(
                        id: id, entryID: id, taskID: terminal.processId, title: BackgroundShell.title(nil, command: terminal.command),
                        command: terminal.command
                    )
                }
            }
            let run = tool.kind.command
            let command = tool.summary.isEmpty ? run?.command ?? "" : tool.summary
            let state: BackgroundShell.State = switch tool.status {
            case .running: gone.contains(id) ? .stopped : .running
            case .completed: .completed
            case .failed: terminated.contains(id) ? .stopped : .failed
            case .declined, .interrupted: .stopped
            }
            return BackgroundShell(
                id: id, entryID: id, taskID: processes[id], title: BackgroundShell.title(nil, command: command),
                command: command, state: state, started: found.timestamp, exitCode: run?.exitCode
            )
        }
    }
}
