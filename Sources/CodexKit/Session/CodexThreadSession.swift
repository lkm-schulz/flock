import AgentKit
import Foundation
import HerdrKit

/// Where a Codex thread runs, as far as the app-server and the rollout file tell.
enum CodexThreadPlacement: Sendable, Hashable {
    /// Not known yet: the first connection attempt has not ended, or the daemon has not listed its threads, or it
    /// failed without proving that no daemon runs.
    case pending
    /// Loaded in the app-server daemon: live chat.
    case daemon
    /// Runs in a TUI with its own embedded app-server (origin `.embedded`): read-only over the rollout file.
    case embedded
    /// Created through the daemon (origin `.daemon`) but not loaded in it: the daemon restarted or stopped and the TUI
    /// lost its connection. Read-only over the rollout file until a TUI loads the thread again.
    case disconnected
    /// Not loaded in the daemon and no rollout file tells its origin yet (a TUI before its first prompt): read-only.
    case unrecorded

    /// Backend that serves the placement; placements with the same backend share one stream of it. Nil while pending.
    var backend: CodexThreadBackend? {
        switch self {
        case .pending: nil
        case .daemon: .live
        case .disconnected: .rollout(endsOpenTurn: true)
        case .embedded, .unrecorded: .rollout(endsOpenTurn: false)
        }
    }
}

/// Backend of a thread placement.
enum CodexThreadBackend: Sendable, Hashable {
    /// `CodexSession` on the daemon.
    case live
    /// `RolloutSession`; `endsOpenTurn` when no app-server runs the thread, so an open turn in the rollout is over.
    case rollout(endsOpenTurn: Bool)
}

/// Which app-server created a thread, from `session_meta.source` of its rollout file.
enum CodexThreadOrigin: Sendable, Hashable {
    /// `cli` (a TUI with an embedded app-server) or `exec`: the thread never runs in the daemon.
    case embedded
    /// Any other source (`vscode` for a TUI attached to the daemon, `appServer`, custom or subagent sources).
    case daemon

    init(source: JSONValue) {
        switch source.stringValue {
        case "cli"?, "exec"?: self = .embedded
        default: self = .daemon
        }
    }
}

/// `AgentSession` of one Codex thread that follows the placement of the thread: a `CodexSession` while the daemon
/// holds it, a `RolloutSession` while it is outside the daemon (embedded, disconnected or unrecorded), neither while
/// the placement is pending.
///
/// Contract:
/// - `capabilities` and `readOnlyReason` are those of the current placement; pending has no capabilities and a reason.
///   With a Herdr transport the daemon placement has no `rewind`: every rewind goes through the TUI picker
///   (`AgentTerminalDialog.rewind`), since a server rewind (`thread/revert`) leaves the TUI transcript stale (Q13).
/// - Streams follow the placement: a move to another backend switches to the stream of that backend, whose first
///   element is a `.reset` (conversation) or the latest value (status, requests). A move to pending keeps the current
///   backend, so a reconnect does not reload the chat. A failure of the current backend ends the stream.
/// - Controls go to the backend of the current placement; while pending they throw `AgentError.unavailable`.
/// - Slash commands (capability `slashCommands`, daemon placement): `commands` lists the TUI commands
///   (`CodexCommands`) and the skills of `skills/list`; `send` runs text naming a command or skill as that command
///   (`CodexCommands.route`), since the app-server takes slash text as a plain prompt; other text goes out as a prompt.
///   Terminal routes type the command into the TUI and need a Herdr transport; they fail with `AgentError.rejected`
///   while the TUI shows no empty composer (`CodexTerminal.openDialog`) and, for commands the TUI refuses during a
///   turn (`CodexCommands.refusedDuringTurn`), while a turn runs.
/// - Terminal members (capabilities `terminalDialogs`, `terminalInput`, `cycleMode`, `terminalKeys`, daemon placement
///   with a Herdr transport only) act on the TUI in the pane through `CodexTerminal`, whatever the placement at the
///   call: a rewind makes the thread report `notLoaded` for a moment while the picker closes.
///   `terminalDraft` matches the composer against `items` and the prompts known before the latest rewind
///   (`CodexIntegration.rewoundPrompts(of:)`).
struct CodexThreadSession: AgentSession {
    let id: AgentSessionID
    let pane: PaneID
    let integration: CodexIntegration

    private var placement: CodexThreadPlacement { integration.placement(of: id.value) }

    var capabilities: AgentCapabilities {
        switch placement {
        case .pending: return []
        case .embedded, .disconnected, .unrecorded: return RolloutSession.capabilities
        case .daemon: break
        }
        guard integration.terminal != nil else { return CodexSession.liveCapabilities }
        return CodexSession.liveCapabilities.subtracting(.rewind).union(CodexTerminal.capabilities)
    }

    var readOnlyReason: String? {
        switch placement {
        case .daemon: nil
        case .embedded: CodexIntegration.embeddedReason
        case .disconnected: CodexIntegration.disconnectedReason(thread: id.value)
        case .unrecorded: CodexIntegration.unrecordedReason
        case .pending: integration.pendingReason
        }
    }

    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> { follow { $0.conversation() } }
    func status() -> AsyncStream<SessionStatus> { follow { $0.status().throwing() }.nonThrowing() }
    func requests() -> AsyncStream<[AgentRequest]> { follow { $0.requests().throwing() }.nonThrowing() }

    func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        try await backend().respond(to: request, with: response)
    }

    func send(_ prompt: PromptSubmission) async throws {
        if prompt.files.isEmpty, placement == .daemon, let command = SlashCommand(parsing: prompt.text) {
            let core = integration.liveSession(id: id, pane: pane).core
            let route = try await core.route(command)
            if route != .prompt { return try await execute(route, command: command, core: core, clientID: prompt.clientID) }
        }
        try await backend().send(prompt)
    }
    /// A slash command that does not route to a prompt runs as `send` runs it, after the queue went out.
    func sendNow(_ prompt: PromptSubmission?) async throws {
        if let prompt, prompt.files.isEmpty, placement == .daemon, let command = SlashCommand(parsing: prompt.text) {
            let core = integration.liveSession(id: id, pane: pane).core
            let route = try await core.route(command)
            if route != .prompt {
                try await backend().sendNow(nil)
                return try await execute(route, command: command, core: core, clientID: prompt.clientID)
            }
        }
        try await backend().sendNow(prompt)
    }
    func interrupt() async throws { try await backend().interrupt() }
    func discardQueuedPrompts(_ prompts: [String]) async throws { try await backend().discardQueuedPrompts(prompts) }
    func setSetting(_ setting: AgentSettingID, to value: String) async throws { try await backend().setSetting(setting, to: value) }
    func rewind(beforePrompt promptID: String) async throws { try await backend().rewind(beforePrompt: promptID) }
    func compact() async throws { try await backend().compact() }
    func stopBackgroundShell(_ id: BackgroundShell.ID) async throws { try await backend().stopBackgroundShell(id) }
    func stopBackgroundShells() async throws { try await backend().stopBackgroundShells() }

    func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        follow { $0.subagentConversation(subagent) }
    }

    func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        follow { $0.subagentProgress(subagent) }
    }

    func interrupt(subagent: Subagent) async throws { try await backend().interrupt(subagent: subagent) }

    // MARK: Slash Commands

    func commands(projectDirectory: URL?) async -> [SlashCommandInfo] {
        guard placement == .daemon else { return [] }
        // Without the skill list the completions offer the built-ins; the core logged the failure.
        let skills = (try? await integration.liveSession(id: id, pane: pane).core.skills(directory: projectDirectory?.path)) ?? []
        return CodexCommands.completions(skills: skills, terminal: integration.terminal != nil)
    }

    func run(_ command: SlashCommand) async throws {
        guard placement == .daemon else { throw AgentError.unsupported("Slash commands") }
        let core = integration.liveSession(id: id, pane: pane).core
        let route = try await core.route(command)
        guard route != .prompt else {
            throw AgentError.invalidResponse("Unrecognized command '/\(command.name)'. Type \"/\" for a list of supported commands.")
        }
        try await execute(route, command: command, core: core, clientID: UUID().uuidString)
    }

    /// Runs a recognized command: in the TUI for terminal routes (recorded as an app-only item, since the TUI records
    /// none, with a note for commands without a view, whose messages show in the terminal only), otherwise through the
    /// app-server.
    private func execute(_ route: CodexCommandRoute, command: SlashCommand, core: CodexThreadCore, clientID: String) async throws {
        guard route.isTerminal else { return try await core.run(route, command: command, clientID: clientID) }
        guard let terminal = integration.terminal else {
            throw AgentError.unsupported("\(command.text) outside the terminal")
        }
        if core.activeTurnID != nil, CodexCommands.refusedDuringTurn(command) {
            throw AgentError.rejected("Codex runs /\(command.name) only between turns. Wait until Codex finishes, then send it again.")
        }
        let recorded = core.recordCommand(command, output: route == .terminal ? CodexCommandOutput.inTerminal : nil)
        do {
            try await terminal.openDialog(.command(command), in: pane)
        } catch {
            core.removeCommand(recorded)
            if let error = error as? CodexTerminalError { throw AgentError.rejected(error.localizedDescription) }
            throw error
        }
    }

    /// Whitespace runs collapsed; a leading skill mention `$name` reads as `/name`, the text the chat sent for it.
    func normalizedPromptText(_ text: String) -> String {
        CodexThreadCore.normalizedPromptText(text)
    }

    // MARK: Terminal

    func opensTerminalDialog(_ command: SlashCommand) -> Bool { CodexCommands.opensView(command) }

    func openTerminalDialog(_ dialog: AgentTerminalDialog) async throws {
        if dialog == .rewind { integration.noteRewind(of: id.value) }
        try await terminal("Terminal dialogs").openDialog(dialog, in: pane)
    }

    func terminalDialogShows(_ dialog: AgentTerminalDialog, screen: String) -> Bool {
        CodexTerminal.dialogShows(dialog, screen: CodexScreen(ansi: screen))
    }

    func terminalDialogIsOpen(_ dialog: AgentTerminalDialog) async throws -> Bool {
        try await terminal("Terminal dialogs").dialogIsOpen(dialog, in: pane)
    }

    func terminalDraft(items: [ConversationItem]) async throws -> TerminalDraft? {
        guard let terminal = integration.terminal else { return nil }
        let shown = items.compactMap { item -> (id: String, text: String)? in
            guard case let .userPrompt(prompt) = item.content, !prompt.hasAttachments else { return nil }
            return (item.id, prompt.text)
        }
        do {
            return try await terminal.draft(in: pane, prompts: integration.rewoundPrompts(of: id.value) + shown)
        } catch let error as CodexTerminalError {
            throw AgentError.rejected(error.localizedDescription)
        }
    }

    func clearTerminalDraft(_ draft: TerminalDraft) async throws {
        do {
            try await terminal("Terminal input").clear(pane)
        } catch let error as CodexTerminalError {
            throw AgentError.rejected(error.localizedDescription)
        }
    }

    func cycleMode(pressing keys: [PaneKey]) async throws -> String? {
        try await terminal("Mode cycling").cycleMode(pressing: keys, in: pane)
    }

    private func terminal(_ feature: String) throws -> CodexTerminal {
        guard let terminal = integration.terminal else { throw AgentError.unsupported(feature) }
        return terminal
    }

    private func backend() throws -> any AgentSession {
        guard let backend = integration.backend(placement, id: id, pane: pane) else {
            throw AgentError.unavailable(integration.pendingReason)
        }
        return backend
    }

    /// Elements of `open` applied to the backend of each placement; pending keeps the backend before it, and a move
    /// between placements of the same backend (`CodexThreadPlacement.backend`) keeps it too.
    private func follow<Element: Sendable>(
        _ open: @escaping @Sendable (any AgentSession) -> AsyncThrowingStream<Element, Error>
    ) -> AsyncThrowingStream<Element, Error> {
        let placements = integration.placements(of: id.value)
        let integration = integration, id = id, pane = pane
        return AsyncThrowingStream { continuation in
            let task = Task {
                var current: (backend: CodexThreadBackend, task: Task<Void, Never>)?
                for await placement in placements {
                    guard let kind = placement.backend, kind != current?.backend else { continue }
                    if let previous = current?.task {
                        previous.cancel()
                        await previous.value
                    }
                    guard let backend = integration.backend(placement, id: id, pane: pane) else { continue }
                    let stream = open(backend)
                    current = (kind, Task {
                        do {
                            for try await element in stream { continuation.yield(element) }
                        } catch {
                            if !Task.isCancelled { continuation.finish(throwing: error) }
                        }
                    })
                }
                current?.task.cancel()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
