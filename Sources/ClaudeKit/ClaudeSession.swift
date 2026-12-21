import AgentKit
import Foundation
import HerdrKit
import HookBridgeKit

/// `AgentSession` of one Claude Code session in a Herdr pane: transcript, live stream, compaction events and
/// statusline for the streams (`ClaudeSessionModel`), the hook bridge for requests, and pane input for controls.
///
/// Contract, beyond `AgentSession`:
/// - Capabilities: everything but `sendNow` (the chat sends the `chat:sendNow` keys) and `rewind`; Claude Code rewinds only through its terminal picker
///   (`AgentTerminalDialog.rewind`).
/// - `send` pastes each file path before the text, as a terminal drop does; Claude Code turns image paths into
///   attachments.
/// - `respond` with an approving answer returns once Claude Code left its dialog, or `.needsTerminal` when it ignored
///   the answer (`ApprovalCheck`).
/// - `setSetting(.mode)` and `cycleMode` update the shown mode from the footer read, as the transcript records a mode
///   change only with the next prompt.
/// - `message(_:toSubagent:)` throws `AgentError.deliveredWithProblem` when the message went out but the pane stayed on
///   the subagent.
/// - `clearTerminalDraft` of a draft that restores a recorded prompt hides that prompt and every later item until the
///   next transcript record, as Claude Code shows the conversation after a rewind.
public struct ClaudeSession: AgentSession {
    public let id: AgentSessionID
    public let pane: PaneID
    public let claudeSession: ClaudeSessionID
    public var capabilities: AgentCapabilities {
        [
            .interrupt, .queuedPrompts, .imagesInPrompt, .liveText, .slashCommands, .subagents, .subagentMessages,
            .backgroundShells, .compaction, .releaseRequest, .terminalDialogs, .terminalInput, .cycleMode, .terminalKeys,
        ]
    }

    let services: ClaudeIntegration.Services
    private var target: AgentTarget { AgentTarget(pane: pane, session: claudeSession) }

    init(_ session: ClaudeSessionID, pane: PaneID, services: ClaudeIntegration.Services) {
        id = AgentSessionID(kind: .claude, value: session.rawValue)
        self.pane = pane
        claudeSession = session
        self.services = services
    }

    // MARK: Streams

    public func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        services.models.conversation(claudeSession)
    }

    public func status() -> AsyncStream<SessionStatus> {
        services.models.status(claudeSession)
    }

    public func requests() -> AsyncStream<[AgentRequest]> {
        let session = claudeSession
        let hub = services.requests
        return AsyncStream { continuation in
            let task = Task {
                var last: [AgentRequest]?
                for await all in hub.stream() {
                    let requests = all.filter { $0.sessionID == session }.map(ClaudeRequests.request)
                    if requests != last { continuation.yield(requests) }
                    last = requests
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Requests

    public func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        guard let hook = await services.requests.current().first(where: { $0.id == request }) else {
            throw AgentError.requestGone(id: request)
        }
        let decision = try ClaudeRequests.decision(for: response, to: hook)
        try await services.hooks.respond(to: hook, with: decision)
        guard decision.approves else { return .accepted }
        var check = ApprovalCheck(sent: .now)
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            let status = await services.agentStatus(pane)
            let others = services.requests.latest.count { $0.sessionID == hook.sessionID && $0.id != hook.id }
            switch check.observe(agentStatus: status, otherRequests: others, at: .now) {
            case .pending: continue
            case .accepted: return .accepted
            case .ignored: return .needsTerminal
            }
        }
        return .accepted
    }

    // MARK: Controls

    public func send(_ prompt: PromptSubmission) async throws {
        for file in prompt.files { try await services.input.paste(file.path + " ", to: pane) }
        try await services.controller.prompt(prompt.text, to: target)
    }

    public func interrupt() async throws {
        try await services.controller.interrupt(target)
    }

    public func setSetting(_ setting: AgentSettingID, to value: String) async throws {
        switch setting {
        case .model:
            try await services.controller.setModel(value, for: target)
        case .effort:
            guard let effort = Effort(rawValue: value) else { throw AgentError.invalidResponse("Unknown effort \(value)") }
            try await services.controller.setEffort(effort, for: target)
        case .mode:
            guard let mode = PermissionMode(rawValue: value) else { throw AgentError.invalidResponse("Unknown mode \(value)") }
            try await services.controller.setPermissionMode(mode, for: target)
            await services.models.existing(claudeSession)?.footerRead(mode)
        default:
            throw AgentError.unsupported("Setting \(setting.rawValue)")
        }
    }

    public func commands(projectDirectory: URL?) async -> [SlashCommandInfo] {
        await services.slashCommands.commands(projectDirectory: projectDirectory)
    }

    public func run(_ command: SlashCommand) async throws {
        try await services.controller.run(command, on: target)
    }

    public func discardQueuedPrompts(_ prompts: [String]) async throws {
        let lines = prompts.joined(separator: "\n").split(separator: "\n", omittingEmptySubsequences: false).count
        try await services.controller.discardQueuedPrompts(lines: lines, of: target)
    }

    /// Claude Code compacts with `/compact`.
    public func compact() async throws {
        try await services.controller.run(SlashCommand("compact"), on: target)
    }

    public func cycleMode(pressing keys: [PaneKey]) async throws -> String? {
        guard let mode = try await services.controller.cyclePermissionMode(pressing: keys, for: target) else { return nil }
        await services.models.existing(claudeSession)?.footerRead(mode)
        return mode.rawValue
    }

    // MARK: Subagents

    public func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        let source = services.subagents.transcript(of: reference(subagent))
        return AsyncThrowingStream { continuation in
            let task = Task {
                var transcript = Transcript()
                var items: [ConversationItem] = []
                do {
                    for try await update in source {
                        transcript.apply(update)
                        let new = ClaudeConversation.items(transcript.entries)
                        if case let .snapshot(_, complete) = update {
                            continuation.yield(.reset(new, isComplete: complete))
                        } else {
                            for change in ConversationDiff.updates(from: items, to: new) { continuation.yield(change) }
                        }
                        items = new
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        let source = services.subagents.activity(of: reference(subagent))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await activity in source {
                        continuation.yield(SubagentProgress(
                            toolCount: activity.toolCount,
                            lastTool: activity.lastTool.map { SubagentProgress.Tool(name: $0.name, summary: $0.summary) },
                            contextTokens: activity.contextTokens
                        ))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func message(_ prompt: PromptSubmission, toSubagent subagent: Subagent) async throws {
        do {
            try await services.controller.prompt(prompt.text, pasting: prompt.files.map(\.path), toSubagent: subagent, on: target)
        } catch ClaudeError.subagentViewStuck {
            throw AgentError.deliveredWithProblem(ClaudeError.subagentViewStuck.localizedDescription)
        }
    }

    private func reference(_ subagent: Subagent) -> SubagentReference {
        SubagentReference(session: claudeSession, toolUseID: subagent.id, agentID: subagent.agentID)
    }

    // MARK: Terminal

    public func opensTerminalDialog(_ command: SlashCommand) -> Bool { command.opensTUIDialog }

    /// Esc Esc opens the rewind picker.
    public func openTerminalDialog(_ dialog: AgentTerminalDialog) async throws {
        switch dialog {
        case .rewind: try await services.input.sendKeys(["esc", "esc"], to: pane)
        case let .command(command): try await services.controller.run(command, on: AgentTarget(pane: pane))
        case .pendingRequest: break
        }
    }

    /// The `/diff` panel shows its close hint; every other dialog replaces the prompt input box.
    public func terminalDialogShows(_ dialog: AgentTerminalDialog, screen: String) -> Bool {
        if case let .command(command) = dialog, command.opensDiffPanel { return DiffPanel.shows(screen: screen) }
        return PromptInputBox.parse(screen: screen) == nil
    }

    public func terminalDialogIsOpen(_ dialog: AgentTerminalDialog) async throws -> Bool {
        if case let .command(command) = dialog, command.opensDiffPanel {
            return DiffPanel.shows(screen: try await services.screens.visibleText(of: pane, lines: Self.diffPanelLines))
        }
        return try await services.controller.input(of: AgentTarget(pane: pane)) == nil
    }

    /// Bottom screen lines read for the `/diff` panel; more than a screen has, since the panel header sits on the top
    /// rows.
    static let diffPanelLines = 500

    public func terminalDraft(items: [ConversationItem]) async throws -> TerminalDraft? {
        guard let box = try await services.controller.input(of: target), let taken = try box.takeover(items: items)
        else { return nil }
        return TerminalDraft(text: taken.text, promptID: taken.promptID, rows: box.rows)
    }

    /// Claude Code wraps a paste in `pasted_content` tags and records image placeholders (`PromptText.normalized`).
    public func normalizedPromptText(_ text: String) -> String { PromptText.normalized(text) }

    public func clearTerminalDraft(_ draft: TerminalDraft) async throws {
        try await services.controller.clearInput(PromptInputBox(rows: draft.rows), of: target)
        if let prompt = draft.promptID { await services.models.existing(claudeSession)?.rewind(before: prompt) }
    }
}
