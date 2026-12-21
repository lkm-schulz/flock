import AgentKit
import Foundation
import HerdrKit

/// The Codex TUI of a daemon thread in its Herdr pane: dialogs the chat opens in the terminal, the composer text the
/// chat draft takes over, and the collaboration mode cycle (docs/research/codex.md, Q11).
///
/// Contract:
/// - Screens are read with ANSI styles (`pane.read` `format: "ansi"`), since only the style tells the composer
///   placeholder from typed text.
/// - `openDialog(.rewind)` sends as many Esc presses as the screen needs to show the rewind picker: none while it shows,
///   one while primed, two otherwise. `.command` submits the command (`agent.prompt`), also for commands without a view
///   (`CodexCommandRoute.terminal`), only while a fresh read shows an empty composer outside the rewind picker; else it
///   sends nothing and throws `CodexTerminalError.composerHidden` or `.composerNotEmpty`. `.pendingRequest` sends
///   nothing.
/// - `dialogShows`: the rewind picker shows while the footer reads `Browsing transcript`; every other dialog while no
///   composer shows (a view replaces it, or a side panel splits the screen).
/// - `clear` sends one Ctrl+C, and only while a fresh read shows text in the composer: Ctrl+C on an empty composer quits
///   Codex. Returns once the composer reads empty; throws `CodexTerminalError.composerNotCleared` otherwise.
/// - `cycleMode` sends the keys once and returns the collaboration mode the footer shows once it changed (nil when no
///   composer shows or nothing changed within `settleTimeout`).
/// - Errors: `HerdrError` from the pane; `HerdrError.decoding` for a `pane.read` reply without screen text, before any
///   key is sent.
struct CodexTerminal: Sendable {
    let transport: any HerdrTransport
    /// Bottom screen lines read; the composer and footer sit at the bottom.
    var lines = 200
    var pollInterval: Duration = .milliseconds(100)
    var settleTimeout: Duration = .seconds(1)

    /// Capabilities a daemon session gains from the terminal.
    static let capabilities: AgentCapabilities = [.terminalDialogs, .terminalInput, .cycleMode, .terminalKeys]

    func screen(of pane: PaneID) async throws -> CodexScreen {
        let result = try await transport.request(method: "pane.read", params: [
            "pane_id": .string(pane.rawValue), "source": "visible", "lines": .int(lines), "format": "ansi",
        ])
        guard let text = result["read"]?["text"]?.stringValue else {
            throw HerdrError.decoding("pane.read returned no screen text")
        }
        return CodexScreen(ansi: text)
    }

    func openDialog(_ dialog: AgentTerminalDialog, in pane: PaneID) async throws {
        let input = HerdrClient(transport: transport)
        switch dialog {
        case .rewind:
            let screen = try await screen(of: pane)
            guard !screen.isBrowsingTranscript else { return }
            try await input.sendKeys(screen.isRewindPrimed ? [.escape] : [.escape, .escape], to: pane)
        case let .command(command):
            let screen = try await screen(of: pane)
            guard let composer = screen.composer, !screen.isBrowsingTranscript else { throw CodexTerminalError.composerHidden }
            guard composer.isEmpty else { throw CodexTerminalError.composerNotEmpty }
            try await input.prompt(command.text, to: pane)
        case .pendingRequest:
            break
        }
    }

    static func dialogShows(_ dialog: AgentTerminalDialog, screen: CodexScreen) -> Bool {
        switch dialog {
        case .rewind: screen.isBrowsingTranscript
        case .command, .pendingRequest: screen.composer == nil
        }
    }

    func dialogIsOpen(_ dialog: AgentTerminalDialog, in pane: PaneID) async throws -> Bool {
        Self.dialogShows(dialog, screen: try await screen(of: pane))
    }

    /// The composer text for the chat draft, matched against `prompts` (item id and text, oldest first).
    func draft(in pane: PaneID, prompts: [(id: String, text: String)]) async throws -> TerminalDraft? {
        guard let composer = try await screen(of: pane).composer, let taken = try composer.takeover(prompts: prompts)
        else { return nil }
        return TerminalDraft(text: taken.text, rows: composer.rows)
    }

    func clear(_ pane: PaneID) async throws {
        guard let composer = try await screen(of: pane).composer, !composer.isEmpty else { return }
        try await HerdrClient(transport: transport).sendKeys([.ctrlC], to: pane)
        let clock = ContinuousClock()
        let deadline = clock.now + settleTimeout
        while true {
            try await Task.sleep(for: pollInterval)
            if try await screen(of: pane).composer?.isEmpty == true { return }
            if clock.now >= deadline { throw CodexTerminalError.composerNotCleared }
        }
    }

    func cycleMode(pressing keys: [PaneKey], in pane: PaneID) async throws -> String? {
        let before = try await screen(of: pane).collaborationMode
        try await HerdrClient(transport: transport).sendKeys(keys, to: pane)
        let clock = ContinuousClock()
        let deadline = clock.now + settleTimeout
        while clock.now < deadline {
            try await Task.sleep(for: pollInterval)
            if let mode = try await screen(of: pane).collaborationMode, mode != before { return mode }
        }
        return nil
    }
}
