import AgentKit
import Foundation
import HerdrKit
import Observation
import ShellKit

/// A terminal dialog of the agent the chat cannot show, so the split shows the terminal while the dialog is open.
enum TerminalDialog: Hashable {
    /// The rewind picker (`AgentTerminalDialog.rewind`).
    case rewind
    /// A slash command that opens a dialog (`AgentSession.opensTerminalDialog`).
    case command(SlashCommand)
    /// A request dialog that stayed open after an approval from the chat (`RequestOutcome.needsTerminal`); already
    /// open, so nothing is sent.
    case ignoredApproval

    var agentDialog: AgentTerminalDialog {
        switch self {
        case .rewind: .rewind
        case let .command(command): .command(command)
        case .ignoredApproval: .pendingRequest
        }
    }

    /// Name in error messages.
    var title: String {
        switch self {
        case .rewind: "rewind"
        case let .command(command): command.text
        case .ignoredApproval: "permission dialog"
        }
    }

    /// Text of the strip above the terminal while the terminal shows the dialog; `agent` is the product name.
    func notice(agent: String) -> String? {
        switch self {
        case .ignoredApproval:
            "Couldn't approve from the chat: \(agent) takes approvals for safety checks, such as removing files "
                + "matched by a wildcard, only in the terminal. Answer the dialog there."
        case .rewind, .command: nil
        }
    }
}

/// Shows a terminal dialog of the agent for a chat split.
///
/// Contract:
/// - `present(_:pane:in:)` opens `dialog` in `pane`, shown in split `split`; failures land in the window error banner.
/// - `isPresenting(_:)` is true from `present` until the split returns to chat; the split then offers a Back to Chat
///   control that calls `returnToChat(_:)`.
/// - `notice(_:)` is the `TerminalDialog.notice(agent:)` of the dialog presented in the split, until the split returns to chat.
@MainActor
protocol TerminalDialogPresenter: AnyObject {
    func present(_ dialog: TerminalDialog, pane: PaneID, in split: UUID)
    func isPresenting(_ split: UUID) -> Bool
    func notice(_ split: UUID) -> String?
    func returnToChat(_ split: UUID)
}

/// Opens the dialog through the `AgentSession` of the pane, switches the split to terminal mode and switches back once
/// `DialogWatch` sees the dialog close (`AgentSession.terminalDialogIsOpen`). When no dialog shows, or a read fails,
/// the terminal stays with the Back to Chat control; an ignored approval returns to chat instead, since the dialog may
/// have closed before the first read.
@MainActor @Observable
final class PaneTerminalDialogPresenter: TerminalDialogPresenter {
    private var presenting: Set<UUID> = []
    private var notices: [UUID: String] = [:]
    @ObservationIgnored private var watches: [UUID: Task<Void, Never>] = [:]
    /// Agent session in a pane and the product name of its agent.
    typealias Resolver = @MainActor (PaneID) -> (session: any AgentSession, name: String)?
    @ObservationIgnored private let sessions: Resolver
    @ObservationIgnored weak var model: WindowModel?
    private static let pollInterval: Duration = .milliseconds(300)

    init(sessions: @escaping Resolver) {
        self.sessions = sessions
    }

    func present(_ dialog: TerminalDialog, pane: PaneID, in split: UUID) {
        watches[split]?.cancel()
        guard let (session, name) = sessions(pane) else {
            model?.commandError = "Couldn't open \(dialog.title): no agent session in this pane."
            return
        }
        presenting.insert(split)
        notices[split] = dialog.notice(agent: name)
        watches[split] = Task { [weak self] in await self?.watch(dialog, session: session, split: split) }
    }

    func isPresenting(_ split: UUID) -> Bool { presenting.contains(split) }

    func notice(_ split: UUID) -> String? { notices[split] }

    func returnToChat(_ split: UUID) {
        end(split)
        model?.layout.setMode(.chat, of: split)
    }

    /// Ends tracking of splits the user moved back to chat or to another pane meanwhile.
    func layoutChanged(_ layout: SplitLayout) {
        for split in presenting where layout.splits.first(where: { $0.id == split })?.mode != .terminal { end(split) }
    }

    private func end(_ split: UUID) {
        watches.removeValue(forKey: split)?.cancel()
        presenting.remove(split)
        notices[split] = nil
    }

    private func watch(_ dialog: TerminalDialog, session: any AgentSession, split: UUID) async {
        model?.layout.setMode(.terminal, of: split)
        do {
            try await session.openTerminalDialog(dialog.agentDialog)
        } catch {
            model?.commandError = "Couldn't open \(dialog.title): \(error.localizedDescription)"
            returnToChat(split)
            return
        }
        var watch = DialogWatch()
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.pollInterval)
            guard !Task.isCancelled else { return }
            let shows: Bool
            do {
                shows = try await session.terminalDialogIsOpen(dialog.agentDialog)
            } catch {
                return
            }
            switch watch.observe(dialogShows: shows) {
            case .closed:
                returnToChat(split)
                return
            case .unknown:
                if dialog == .ignoredApproval { returnToChat(split) }
                return
            case .opening, .open: continue
            }
        }
    }
}
