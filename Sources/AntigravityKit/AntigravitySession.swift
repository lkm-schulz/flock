import AgentKit
import FileStoreKit
import Foundation
import HerdrKit
import HookBridgeKit

/// `AgentSession` of one Antigravity CLI conversation in a Herdr pane.
///
/// Sources:
/// - Conversation: `transcript_full.jsonl` of the conversation, read with `TranscriptParser`. The CLI writes whole
///   steps only, so the session has no `liveText`. Read failures show in the chat (see `conversation()`).
/// - Status: the statusline JSON that `herdr-view-statusline.sh --subdirectory antigravity` captures to
///   `<bridge>/status/<conversation>.json`.
/// - Requests: approval requests of the `PreToolUse` hook in `bridge`, of this conversation, from `requestHub` (the
///   bridge subscription the integration shares).
/// - Approval health: `health` (see `conversation()`).
///
/// Controls go through the pane: a prompt is typed and submitted with Enter, `interrupt` presses Esc, effort runs
/// `/effort <level>`, mode presses Shift+Tab. Setting changes wait until the status shows the new value and throw
/// `AgentError.rejected` when it does not within `confirmTimeout`.
struct AntigravitySession: AgentSession {
    let id: AgentSessionID
    let pane: PaneID
    let home: GeminiHome
    let bridge: FileRequestBridge
    let requestHub: SharedStream<[BridgeRequest]>
    let health: ApprovalHealth
    let input: any PaneInput
    var pollInterval: Duration = .milliseconds(500)
    var confirmTimeout: Duration = .seconds(5)
    var missingGrace: Duration = .seconds(5)

    var capabilities: AgentCapabilities { [.interrupt, .releaseRequest] }

    private var statusFile: URL { bridge.directory.appending(path: "status/\(id.value).json") }

    static let transcriptNoticeID = "problem:transcript"
    static let approvalsNoticeID = "problem:approvals"

    /// Never fails. Until the transcript is read, the stream holds an incomplete reset. A transcript that cannot be read
    /// shows as the notice `problem:transcript` with the reason and is read again with backoff from `pollInterval`; a
    /// transcript missing for `missingGrace` shows as that notice too. The notice leaves once the transcript is read.
    /// While `health` reports a problem (checked on every read, at least every 2 s), the warning notice
    /// `problem:approvals` carries it.
    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        let file = home.transcript(conversation: id.value)
        let health = health
        let bridge = bridge
        let pollInterval = pollInterval
        let missingGrace = missingGrace
        return AsyncThrowingStream { continuation in
            let task = Task {
                var follower = FileFollower()
                var parser = TranscriptParser()
                var sentReset = false
                var complete = false
                var notice: String?
                var approvals: String?
                var failures = 0
                var missingSince: ContinuousClock.Instant?
                var signal: FileChangeSignal?
                func show(_ text: String?, kind: Notice.Kind = .apiError) {
                    guard text != notice else { return }
                    notice = text
                    let item = text.map {
                        ConversationItem(id: Self.transcriptNoticeID, timestamp: Date(), content: .notice(Notice(kind: kind, text: $0)))
                    }
                    if !sentReset {
                        continuation.yield(.reset(item.map { [$0] } ?? [], isComplete: false))
                        sentReset = true
                        approvals = nil
                    } else if let item {
                        continuation.yield(.upsert([item]))
                    } else {
                        continuation.yield(.remove([Self.transcriptNoticeID]))
                    }
                }
                while !Task.isCancelled {
                    do throws(FileFollowerError) {
                        if let lines = try follower.newLines(file) {
                            failures = 0
                            missingSince = nil
                            let changed = parser.consume(lines)
                            if !complete {
                                // Replaces every item, the notice included.
                                continuation.yield(.reset(parser.items, isComplete: true))
                                sentReset = true
                                complete = true
                                notice = nil
                                approvals = nil
                            } else {
                                show(nil)
                                if !changed.isEmpty { continuation.yield(.upsert(changed)) }
                            }
                            if signal == nil { signal = FileChangeSignal(url: file) }
                        } else {
                            failures = 0
                            if !sentReset {
                                continuation.yield(.reset([], isComplete: false))
                                sentReset = true
                                approvals = nil
                            }
                            let since = missingSince ?? .now
                            missingSince = since
                            if ContinuousClock.now - since >= missingGrace {
                                show(
                                    "HerdrView finds no Antigravity transcript for this conversation at \(file.path). Waiting for it.",
                                    kind: .warning
                                )
                            }
                        }
                    } catch let .io(path, reason) {
                        failures += 1
                        show("HerdrView could not read the Antigravity transcript \(path): \(reason). Retrying.")
                    }
                    let problem = health.problem(bridge: bridge.currentProblem, release: nil)
                    if sentReset, problem != approvals {
                        approvals = problem
                        if let problem {
                            let item = ConversationItem(
                                id: Self.approvalsNoticeID, timestamp: Date(),
                                content: .notice(Notice(kind: .warning, text: problem))
                            )
                            continuation.yield(.upsert([item]))
                        } else {
                            continuation.yield(.remove([Self.approvalsNoticeID]))
                        }
                    }
                    if failures > 0 {
                        try? await Task.sleep(for: pollInterval * (1 << min(failures - 1, 4)))
                    } else if let signal {
                        await signal.wait(upTo: .seconds(2))
                    } else {
                        try? await Task.sleep(for: pollInterval)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func status() -> AsyncStream<SessionStatus> {
        let file = statusFile
        let directory = file.deletingLastPathComponent()
        return AsyncStream { continuation in
            let task = Task {
                var last: JSONValue?
                var signal: FileChangeSignal?
                while !Task.isCancelled {
                    if let json = Self.readJSON(file), json != last {
                        last = json
                        let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                            .contentModificationDate ?? Date()
                        continuation.yield(StatusMapper.status(json, capturedAt: date))
                    }
                    if signal == nil, FileManager.default.fileExists(atPath: directory.path) {
                        signal = FileChangeSignal(url: directory)
                    }
                    if let signal {
                        await signal.wait(upTo: .seconds(2))
                    } else {
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func requests() -> AsyncStream<[AgentRequest]> {
        let hub = requestHub
        let id = id
        return AsyncStream { continuation in
            let task = Task {
                var last: [AgentRequest]?
                for await files in hub.stream() {
                    let requests = files.compactMap(RequestMapper.request).filter { $0.session == id }
                    if requests != last {
                        continuation.yield(requests)
                        last = requests
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        let output = try RequestMapper.output(for: response)
        do throws(BridgeError) {
            try bridge.respond(to: request, with: output)
        } catch let .io(path, reason) {
            throw AgentError.unavailable("Cannot write \(path): \(reason)")
        } catch .requestGone {
            throw AgentError.requestGone(id: request)
        }
        return .accepted
    }

    func send(_ prompt: PromptSubmission) async throws {
        let text = (prompt.files.map { $0.path + " " }.joined() + prompt.text)
        if text.contains("\n") {
            try await input.paste(text, to: pane)
        } else {
            try await input.sendText(text, to: pane)
        }
        // The CLI drops an Enter that arrives in the same write as the text (research, Herdr pane input).
        try await input.sendKeys([.enter], to: pane)
    }

    func interrupt() async throws {
        try await input.sendKeys([.escape], to: pane)
    }

    func setSetting(_ setting: AgentSettingID, to value: String) async throws {
        guard let current = Self.readJSON(statusFile) else {
            throw AgentError.unavailable("Antigravity has not reported its status yet")
        }
        switch setting {
        case .effort:
            guard StatusMapper.efforts.contains(value) else { throw AgentError.invalidResponse("Unknown effort \(value)") }
            guard current["model"]?["effort"]?.stringValue != value else { return }
            guard current["agent_state"]?.stringValue == "idle" else {
                throw AgentError.rejected("Antigravity changes the effort only while it waits for a prompt.")
            }
            try await input.sendText("/effort \(value)", to: pane)
            try await input.sendKeys([.enter], to: pane)
            guard await confirm({ $0["model"]?["effort"]?.stringValue == value }) else {
                throw AgentError.rejected("Antigravity did not switch to effort \(value); the model may not offer it.")
            }
        case .mode:
            guard StatusMapper.modes.contains(value) else { throw AgentError.invalidResponse("Unknown mode \(value)") }
            let start = StatusMapper.mode(current)
            var mode = start
            var latest = current
            // Stops once the cycle returns to the start mode: the CLI skips modes it does not offer.
            for press in StatusMapper.modes.indices where mode != value && (press == 0 || mode != start) {
                // Shift+Tab in a pending file edit dialog approves the edit; an approval can appear between presses.
                if latest["tool_confirmation_pending"]?.boolValue == true {
                    throw AgentError.rejected("Answer the pending approval before changing the mode.")
                }
                try await input.sendKeys([.shiftTab], to: pane)
                let previous = mode
                guard await confirm({ StatusMapper.mode($0) != previous }), let now = Self.readJSON(statusFile) else {
                    throw AgentError.rejected("Antigravity did not change the mode.")
                }
                latest = now
                mode = StatusMapper.mode(now)
            }
            if mode != value {
                throw AgentError.rejected("Antigravity does not offer the mode \(value) here.")
            }
        default:
            throw AgentError.unsupported("Changing \(setting.rawValue)")
        }
    }

    /// Polls the captured status until `matches` holds or `confirmTimeout` passes.
    private func confirm(_ matches: (JSONValue) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + confirmTimeout
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if let json = Self.readJSON(statusFile), matches(json) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Nil while no status was captured. The capture script replaces the file atomically and reports its own failures
    /// in the setup (statusline capture), so an unreadable file needs no second report here.
    private static func readJSON(_ url: URL) -> JSONValue? {
        (try? Data(contentsOf: url)).flatMap { try? JSONValue.parse($0) }
    }
}
