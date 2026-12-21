import AgentKit
import Foundation
import HerdrKit

/// The Claude Code session an `AgentController` acts on.
public struct AgentTarget: Sendable, Hashable {
    public var pane: PaneID
    /// Needed for operations that read state back (permission mode); nil when Herdr reports no session.
    public var session: ClaudeSessionID?

    public init(pane: PaneID, session: ClaudeSessionID? = nil) {
        self.pane = pane
        self.session = session
    }
}

/// Session controls of a running Claude Code agent.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - Each method returns once the input was delivered to the pane, not once Claude Code applied it; the effect shows in
///   the transcript and status sources.
/// - Calls for the same target are delivered in call order when awaited sequentially.
/// - Errors: `HerdrError` from pane input, `ClaudeError.sessionUnknown` when the operation needs `target.session`,
///   `ClaudeError.permissionModeUnreachable` when cycling never reaches the mode.
public protocol AgentController: Sendable {
    func prompt(_ text: String, to target: AgentTarget) async throws
    /// Esc: stops the current turn.
    func interrupt(_ target: AgentTarget) async throws
    func setModel(_ model: String, for target: AgentTarget) async throws
    func setEffort(_ effort: Effort, for target: AgentTarget) async throws
    /// Claude Code has no setter: implementations press Shift+Tab and read the mode back until it matches.
    /// Throws `ClaudeError.permissionModeUnreadable` when no mode is visible, `.permissionModeUnreachable` when the
    /// cycle never reaches the mode (e.g. `bypassPermissions` not enabled for the session).
    func setPermissionMode(_ mode: PermissionMode, for target: AgentTarget) async throws
    /// Sends `keys` (the Claude Code `chat:cycleMode` binding) once and returns the mode the pane shows once it
    /// changed, unlike the other methods. Returns nil when the pane shows no mode, or the same mode until the poll gives up.
    func cyclePermissionMode(pressing keys: [PaneKey], for target: AgentTarget) async throws -> PermissionMode?
    func run(_ command: SlashCommand, on target: AgentTarget) async throws
    /// Empties the Claude Code queue of prompts typed while it works, leaving the pane input empty. `lines` is the line
    /// count of the queued prompts joined by newlines; more lines than queued are harmless.
    /// Call only with an empty pane input while Claude Code works and has queued prompts: otherwise the press recalls
    /// prompt history, which the clearing removes again.
    func discardQueuedPrompts(lines: Int, of target: AgentTarget) async throws

    /// Sends `text` to the running `subagent` of the target session, after pasting each path of `files`, like a
    /// message typed with the transcript of the subagent open in Claude Code; the target pane returns to the main
    /// conversation afterwards. Returns once Claude Code shows the main conversation again.
    /// Throws `ClaudeError.agentPanel` when the agent panel of the pane does not list the subagent or does not open its
    /// transcript; the message was not sent then. Throws `ClaudeError.subagentViewStuck` when the message was sent but
    /// the pane did not return to the main conversation.
    func prompt(_ text: String, pasting files: [String], toSubagent subagent: Subagent, on target: AgentTarget) async throws
    /// The prompt input the pane shows; nil when none shows (a dialog covers it) or the controller cannot read it.
    func input(of target: AgentTarget) async throws -> PromptInputBox?
    /// Empties the prompt input that shows `box` and returns once the pane shows it empty.
    /// Throws `ClaudeError.inputNotCleared` when text remains.
    func clearInput(_ box: PromptInputBox, of target: AgentTarget) async throws
}

/// Reads the prompt input a Claude Code pane shows.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - Returns nil when no input box shows: a dialog replaces it, or the pane runs no Claude Code prompt.
/// - Errors: `HerdrError` from reading the pane.
public protocol PromptInputReader: Sendable {
    func input(of pane: PaneID) async throws -> PromptInputBox?
}

/// `PromptInputReader` reading the visible screen through Herdr `pane.read` with ANSI styles, which tell a typed text
/// from a dimmed suggestion.
public struct PanePromptInputReader: PromptInputReader {
    public let transport: any HerdrTransport
    /// Bottom screen lines read; the input box and the footer sit at the bottom.
    public var lines = 200

    public init(transport: any HerdrTransport) {
        self.transport = transport
    }

    public func input(of pane: PaneID) async throws -> PromptInputBox? {
        let result = try await transport.request(method: "pane.read", params: [
            "pane_id": .string(pane.rawValue), "source": "visible", "lines": .int(lines), "format": "ansi",
        ])
        return PromptInputBox.parse(screen: result["read"]?["text"]?.stringValue ?? "")
    }
}

/// Reads the permission mode a Claude Code pane shows.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - Returns nil when the pane shows no mode: a dialog covers the footer, or the pane runs no Claude Code prompt.
/// - Errors: `HerdrError` from reading the pane.
public protocol PermissionModeProbe: Sendable {
    func permissionMode(of pane: PaneID) async throws -> PermissionMode?
}

/// `PermissionModeProbe` reading the Claude Code footer through Herdr `pane.read`.
/// Claude Code reports a mode change nowhere else while idle: the transcript records it only with the next prompt,
/// and neither the statusline JSON nor the hooks carry it (verified with Claude Code 2.1.326).
public struct PaneFooterModeProbe: PermissionModeProbe {
    public let transport: any HerdrTransport

    public init(transport: any HerdrTransport) {
        self.transport = transport
    }

    public func permissionMode(of pane: PaneID) async throws -> PermissionMode? {
        let result = try await transport.request(method: "pane.read", params: [
            "pane_id": .string(pane.rawValue), "source": "visible", "lines": 6, "strip_ansi": true,
        ])
        return Self.mode(footer: result["read"]?["text"]?.stringValue ?? "")
    }

    /// Mode named in the last lines of the visible pane text: `⏸ manual mode on`, `⏵⏵ accept edits on`,
    /// `⏸ plan mode on`, `⏵⏵ bypass permissions on`, `⏵⏵ auto mode on`, each optionally followed by hints.
    /// Only lines starting with the mode glyph count, so conversation text quoting a footer is ignored.
    public static func mode(footer text: String) -> PermissionMode? {
        let labels: [(String, PermissionMode)] = [
            ("manual mode on", .default), ("accept edits on", .acceptEdits), ("plan mode on", .plan),
            ("bypass permissions on", .bypassPermissions), ("auto mode on", .auto), ("don't ask mode on", .dontAsk),
        ]
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines.suffix(3).reversed() where line.hasPrefix("⏸") || line.hasPrefix("⏵") {
            if let match = labels.first(where: { line.contains($0.0) }) { return match.1 }
        }
        return nil
    }
}

/// `AgentController` typing into the pane through `PaneInput`.
public struct PaneAgentController: AgentController {
    public let input: any PaneInput
    /// Reads the mode back while cycling; without one, `setPermissionMode` throws `ClaudeError.notImplemented`.
    public let modeProbe: (any PermissionModeProbe)?
    /// Reads the prompt input; without one, `input(of:)` returns nil and `clearInput` throws `ClaudeError.notImplemented`.
    public let inputReader: (any PromptInputReader)?
    /// Interval between footer reads while waiting for a Shift+Tab to take effect.
    public var pollInterval: Duration = .milliseconds(100)
    /// Footer reads per Shift+Tab before the press counts as without effect.
    public var pollAttempts = 15
    /// Reads the agent panel to message subagents; without one, `prompt(_:pasting:toSubagent:on:)` throws
    /// `ClaudeError.notImplemented`.
    public let screens: (any PaneScreenReader)?

    public init(
        input: any PaneInput, modeProbe: (any PermissionModeProbe)? = nil, inputReader: (any PromptInputReader)? = nil,
        screens: (any PaneScreenReader)? = nil
    ) {
        self.input = input
        self.modeProbe = modeProbe
        self.inputReader = inputReader
        self.screens = screens
    }

    public func prompt(_ text: String, to target: AgentTarget) async throws {
        try await input.prompt(text, to: target.pane)
    }

    public func interrupt(_ target: AgentTarget) async throws {
        try await input.sendKeys([.escape], to: target.pane)
    }

    public func setModel(_ model: String, for target: AgentTarget) async throws {
        try await run(SlashCommand("model", arguments: model), on: target)
    }

    public func setEffort(_ effort: Effort, for target: AgentTarget) async throws {
        try await run(SlashCommand("effort", arguments: effort.rawValue), on: target)
    }

    /// Presses Shift+Tab until the footer shows `mode`. The cycle (Claude Code 2.1.326) is
    /// default, acceptEdits, plan, then bypassPermissions and auto where enabled, so six presses cover it.
    /// Returns once the footer shows the mode, unlike the other methods.
    public func setPermissionMode(_ mode: PermissionMode, for target: AgentTarget) async throws {
        guard let modeProbe else { throw ClaudeError.notImplemented("permission mode read-back without PermissionModeProbe") }
        guard var current = try await modeProbe.permissionMode(of: target.pane) else {
            throw ClaudeError.permissionModeUnreadable
        }
        for _ in 0..<6 {
            if current == mode { return }
            guard let next = try await press([.shiftTab], on: target.pane, from: current, probe: modeProbe) else {
                throw ClaudeError.permissionModeUnreadable
            }
            current = next
        }
        if current != mode { throw ClaudeError.permissionModeUnreachable(mode) }
    }

    public func cyclePermissionMode(pressing keys: [PaneKey], for target: AgentTarget) async throws -> PermissionMode? {
        guard let modeProbe, let current = try await modeProbe.permissionMode(of: target.pane) else {
            try await input.sendKeys(keys, to: target.pane)
            return nil
        }
        return try await press(keys, on: target.pane, from: current, probe: modeProbe)
    }

    /// Sends `keys` and polls the footer until it shows a mode other than `current`; returns the last read, nil when
    /// the footer shows no mode.
    private func press(
        _ keys: [PaneKey], on pane: PaneID, from current: PermissionMode, probe: any PermissionModeProbe
    ) async throws -> PermissionMode? {
        try await input.sendKeys(keys, to: pane)
        var next = current
        for _ in 0..<pollAttempts where next == current {
            try await Task.sleep(for: pollInterval)
            guard let read = try await probe.permissionMode(of: pane) else { return nil }
            next = read
        }
        return next
    }

    public func run(_ command: SlashCommand, on target: AgentTarget) async throws {
        try await input.prompt(command.text, to: target.pane)
    }

    /// Up moves the queued prompts into the input (Claude Code 2.1.326); Claude Code has no key that clears a
    /// multi-line input, so Ctrl+U deletes it: one press empties a line, the next joins it to the line above.
    public func discardQueuedPrompts(lines: Int, of target: AgentTarget) async throws {
        try await input.sendKeys(["up"] + Array(repeating: "ctrl+u", count: 2 * max(lines, 1)), to: target.pane)
    }

    public func input(of target: AgentTarget) async throws -> PromptInputBox? {
        try await inputReader?.input(of: target.pane)
    }

    /// Ctrl+U as in `discardQueuedPrompts`, two presses per row; it deletes before the cursor, which Claude Code leaves
    /// at the end of restored text. Rows that remain (cursor elsewhere) get another round after a read-back.
    public func clearInput(_ box: PromptInputBox, of target: AgentTarget) async throws {
        guard let inputReader else { throw ClaudeError.notImplemented("clearing the prompt input without PromptInputReader") }
        var rows = box.rows.count
        for _ in 0..<3 {
            try await input.sendKeys(Array(repeating: "ctrl+u", count: 2 * max(rows, 1)), to: target.pane)
            // Claude Code redraws within one poll interval; three reads cover a slow redraw.
            for _ in 0..<3 {
                try await Task.sleep(for: pollInterval)
                guard let read = try await inputReader.input(of: target.pane) else { throw ClaudeError.inputNotCleared }
                if read.isEmpty { return }
                rows = read.rows.count
            }
        }
        throw ClaudeError.inputNotCleared
    }

    /// Drives the agent panel the way a user does (`footer:down`, `footer:openSelected`), reading the screen after
    /// every key, as Claude Code offers no other way to address a subagent (verified with Claude Code 2.1.326).
    /// Escape is never sent: with the transcript of a subagent open and nothing selected, Escape stops the subagent.
    public func prompt(_ text: String, pasting files: [String], toSubagent subagent: Subagent, on target: AgentTarget) async throws {
        guard let screens else { throw ClaudeError.notImplemented("subagent messages without PaneScreenReader") }
        let panel = Panel(input: input, screens: screens, pane: target.pane, pollInterval: pollInterval, pollAttempts: pollAttempts)
        let candidates = try await panel.read().candidates(forAgent: subagent.description, type: subagent.agentType)
        let opened: Bool
        do {
            opened = try await panel.open(subagent.description, trying: candidates)
        } catch {
            try? await panel.returnToMain()
            throw error
        }
        guard opened else {
            try await panel.returnToMain()
            throw ClaudeError.agentPanel("Claude Code lists no running agent \(subagent.description).")
        }
        do {
            for file in files { try await input.paste(file + " ", to: target.pane) }
            try await input.prompt(text, to: target.pane)
        } catch {
            try? await panel.returnToMain()
            throw error
        }
        do {
            try await panel.returnToMain()
        } catch {
            throw ClaudeError.subagentViewStuck
        }
    }
}

/// Agent panel of one pane, driven with single key presses; each press waits until the panel shows its effect.
private struct Panel {
    let input: any PaneInput
    let screens: any PaneScreenReader
    let pane: PaneID
    let pollInterval: Duration
    let pollAttempts: Int

    static let down: PaneKey = "down"
    static let up: PaneKey = "up"

    func read() async throws -> AgentPanel {
        AgentPanel(screen: try await screens.visibleText(of: pane, lines: 60))
    }

    /// Presses Down or Up until the row `target` finds is selected. Down from the prompt first selects any footer
    /// item above the rows (`2 shells`), which no row marks; Up is pressed only while a row is selected, as Up in the
    /// prompt recalls history.
    func select(_ target: (AgentPanel) throws -> Int?, named name: String) async throws -> AgentPanel {
        var state = try await read()
        for _ in 0..<(state.rows.count + 4) {
            guard let index = try target(state) else {
                throw ClaudeError.agentPanel("Claude Code lists no running agent \(name).")
            }
            if state.selectedIndex == index { return state }
            let selected = state.selectedIndex
            let key = selected.map { $0 < index } ?? true ? Self.down : Self.up
            let next = try await press(key, after: state)
            if selected == nil, next.focus == state.focus {
                throw ClaudeError.agentPanel("Down does not reach the agent panel; the prompt in the pane may hold text.")
            }
            state = next
        }
        throw ClaudeError.agentPanel("Claude Code did not select \(name) in the agent panel.")
    }

    /// Opens the rows at `candidates` in turn until the prompt shows the transcript of the agent with `description`;
    /// returns false when none does. Opening a row only shows its transcript.
    func open(_ description: String, trying candidates: [Int]) async throws -> Bool {
        for index in candidates {
            let target = { (state: AgentPanel) in state.rows.indices.contains(index) ? index : nil }
            var state = try await select(target, named: description)
            state = try await press(.enter, after: state) { $0.viewedIndex == index && $0.viewedTitle != nil }
            if state.viewedIndex == index, state.shows(agent: description) { return true }
        }
        return false
    }

    /// Sends `key` and reads until `done` holds; without `done`, until the focus of the panel changes.
    /// Returns the last read when the poll gives up.
    func press(_ key: PaneKey, after before: AgentPanel, until done: ((AgentPanel) -> Bool)? = nil) async throws -> AgentPanel {
        try await input.sendKeys([key], to: pane)
        var state = before
        for _ in 0..<pollAttempts {
            try await Task.sleep(for: pollInterval)
            state = try await read()
            if done?(state) ?? (state.focus != before.focus) { break }
        }
        return state
    }

    /// Opens the main row and moves the keyboard back up into the prompt.
    func returnToMain() async throws {
        var state = try await read()
        if !state.showsMain {
            state = try await select({ $0.rows.firstIndex(where: \.isMain) }, named: "main")
            state = try await press(.enter, after: state) { $0.showsMain }
            guard state.showsMain else {
                throw ClaudeError.agentPanel("Claude Code still shows the transcript of a subagent; select main below the prompt in the Terminal view.")
            }
        }
        for _ in 0..<(state.rows.count + 2) {
            guard state.isFocused else { return }
            state = try await press(Self.up, after: state)
        }
    }
}

/// Permission mode a chat shows. Claude Code records a mode change in the transcript only with the next prompt, so a
/// mode read from the pane footer after the app changed it is shown until the transcript records a different mode.
/// Pure.
public struct ShownPermissionMode: Sendable, Hashable {
    private var footer: PermissionMode?
    private var transcriptAtRead: PermissionMode?

    public init() {}

    /// Records `mode` read from the footer while the transcript reported `transcript`.
    public mutating func footerRead(_ mode: PermissionMode, transcript: PermissionMode?) {
        footer = mode
        transcriptAtRead = transcript
    }

    /// The mode to show while the transcript reports `transcript`.
    public func mode(transcript: PermissionMode?) -> PermissionMode? {
        guard let footer, transcript == transcriptAtRead else { return transcript }
        return footer
    }
}
