@testable import AntigravityKit
import AgentKit
import Foundation
import HerdrKit
import HookBridgeKit
import Synchronization
import Testing

struct NoInput: PaneInput {
    func prompt(_ text: String, to pane: PaneID) async throws {}
    func sendText(_ text: String, to pane: PaneID) async throws {}
    func sendKeys(_ keys: [PaneKey], to pane: PaneID) async throws {}
}

@Suite(.timeLimit(.minutes(1))) struct SessionTests {
    static let conversation = "00000000-0000-4000-8000-000000000003"
    let root = FileManager.default.temporaryDirectory.appending(path: "agy-session-\(UUID().uuidString)")
    var home: GeminiHome { GeminiHome(url: root.appending(path: ".gemini")) }
    var transcript: URL { home.transcript(conversation: Self.conversation) }

    var session: AntigravitySession {
        let bridge = FileRequestBridge(directory: root.appending(path: "app/antigravity"))
        var session = AntigravitySession(
            id: AgentSessionID(kind: .antigravity, value: Self.conversation), pane: PaneID(rawValue: "p"), home: home,
            bridge: bridge, requestHub: SharedStream(initial: []) { bridge.requests() },
            health: ApprovalHealth(directory: bridge.directory), input: NoInput()
        )
        session.pollInterval = .milliseconds(20)
        session.missingGrace = .milliseconds(100)
        return session
    }

    func writeTranscript() throws {
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: fixtureURL("transcript_full", "jsonl")).write(to: transcript)
    }

    func notice(_ update: ConversationUpdate?, id: String) -> Notice? {
        let items: [ConversationItem] = switch update {
        case let .upsert(items)?, let .reset(items, _)?: items
        default: []
        }
        guard case let .notice(notice)? = items.first(where: { $0.id == id })?.content else { return nil }
        return notice
    }

    @Test func missingTranscriptLoadsThenFollowsItsCreation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var updates = session.conversation().makeAsyncIterator()
        #expect(try await updates.next() == .reset([], isComplete: false))
        let missing = try await updates.next()
        #expect(notice(missing, id: "problem:transcript")?.text.contains(transcript.path) == true)
        try writeTranscript()
        guard case let .reset(items, isComplete: true)? = try await updates.next() else {
            Issue.record("no complete reset after the transcript appeared")
            return
        }
        #expect(items.first?.id == "step-0")
        #expect(!items.contains { $0.id == "problem:transcript" })
    }

    @Test func unreadableTranscriptShowsReasonAndRetries() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try writeTranscript()
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: transcript.path)
        var updates = session.conversation().makeAsyncIterator()
        let first = try await updates.next()
        guard case .reset(_, isComplete: false)? = first else {
            Issue.record("first update \(String(describing: first))")
            return
        }
        let text = try #require(notice(first, id: "problem:transcript")?.text)
        #expect(text.contains("ermission denied"))
        #expect(text.contains("Retrying"))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: transcript.path)
        guard case let .reset(items, isComplete: true)? = try await updates.next() else {
            Issue.record("no complete reset after the transcript became readable")
            return
        }
        #expect(items.first?.id == "step-0")
        #expect(!items.contains { $0.id == "problem:transcript" })
    }

    @Test func hookFailureShowsAsNoticeUntilResolved() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try writeTranscript()
        let log = root.appending(path: "app/antigravity/logs/hook.log")
        try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("2026-12-04T10:00:01+0100 failure No statusline captured for this conversation\n".utf8).write(to: log)
        var updates = session.conversation().makeAsyncIterator()
        var text: String?
        while text == nil, let update = try await updates.next() {
            text = notice(update, id: "problem:approvals")?.text
        }
        #expect(text == "Approvals go to the terminal: No statusline captured for this conversation")
        try Data("2026-12-04T10:00:02+0100 ok Approvals reach HerdrView again.\n".utf8).write(to: log)
        var removed = false
        while !removed, let update = try await updates.next() {
            if case let .remove(ids) = update, ids.contains("problem:approvals") { removed = true }
        }
        #expect(removed)
    }

    @Test func unmappableRequestIsReleased() async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let integration = AntigravityIntegration(
            geminiHome: home.url, bridge: root.appending(path: "app"), input: NoInput(), scripts: [:], herdr: { _ in "" }
        )
        let requests = root.appending(path: "app/antigravity/requests")
        try fm.createDirectory(at: requests, withIntermediateDirectories: true)
        let body: JSONValue = [
            "id": "r1", "created": .double(Date().timeIntervalSince1970),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier)), "hook": ["hookEventName": "PreToolUse"],
        ]
        try body.data().write(to: requests.appending(path: "r1.json"))
        var pending = integration.pendingRequests().makeAsyncIterator()
        #expect(await pending.next() == [])
        let response = root.appending(path: "app/antigravity/responses/r1.json")
        let deadline = Date().addingTimeInterval(5)
        while !fm.fileExists(atPath: response.path), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try JSONValue.parse(Data(contentsOf: response)) == ["decision": "ask"])
    }
}

/// Records pane input and lets a test play the CLI by changing the captured status in reaction.
final class RecordingInput: PaneInput {
    enum Sent: Equatable, Sendable {
        case text(String)
        case keys([PaneKey])
    }

    private let state = Mutex<[Sent]>([])
    private let react: @Sendable (Sent) -> Void

    init(react: @escaping @Sendable (Sent) -> Void = { _ in }) {
        self.react = react
    }

    var sent: [Sent] { state.withLock { $0 } }

    private func record(_ sent: Sent) {
        state.withLock { $0.append(sent) }
        react(sent)
    }

    func prompt(_ text: String, to pane: PaneID) async throws { record(.text(text)) }
    func sendText(_ text: String, to pane: PaneID) async throws { record(.text(text)) }
    func sendKeys(_ keys: [PaneKey], to pane: PaneID) async throws { record(.keys(keys)) }
}

@Suite(.timeLimit(.minutes(1))) struct SessionControlTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "agy-control-\(UUID().uuidString)")
    var statusFile: URL { root.appending(path: "app/antigravity/status/\(SessionTests.conversation).json") }

    func session(_ input: RecordingInput) -> AntigravitySession {
        let bridge = FileRequestBridge(directory: root.appending(path: "app/antigravity"))
        var session = AntigravitySession(
            id: AgentSessionID(kind: .antigravity, value: SessionTests.conversation), pane: PaneID(rawValue: "p"),
            home: GeminiHome(url: root.appending(path: ".gemini")), bridge: bridge,
            requestHub: SharedStream(initial: []) { bridge.requests() },
            health: ApprovalHealth(directory: bridge.directory), input: input
        )
        session.confirmTimeout = .milliseconds(300)
        return session
    }

    static func write(_ status: JSONValue, to file: URL) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? status.data().write(to: file)
    }

    func status(mode: String?, pending: Bool = false) -> JSONValue {
        var object: [String: JSONValue] = ["agent_state": "idle", "model": ["effort": "low"]]
        if let mode { object["cycle_mode"] = .string(mode) }
        if pending { object["tool_confirmation_pending"] = true }
        return .object(object)
    }

    /// Input that plays the Shift+Tab cycle of the CLI over `cycle`, optionally marking an approval pending.
    func cycling(_ cycle: [String], pendingAfter presses: Int? = nil) -> RecordingInput {
        let file = statusFile
        let count = Mutex(0)
        return RecordingInput { sent in
            guard sent == .keys([.shiftTab]) else { return }
            let pressed = count.withLock { count in
                count += 1
                return count
            }
            let mode = cycle[pressed % cycle.count]
            var object: [String: JSONValue] = ["agent_state": "idle", "cycle_mode": .string(mode)]
            if let presses, pressed >= presses { object["tool_confirmation_pending"] = true }
            Self.write(.object(object), to: file)
        }
    }

    @Test func sendTypesTextThenEnterAndPastesMultiline() async throws {
        let input = RecordingInput()
        let session = session(input)
        try await session.send(PromptSubmission(text: "hi"))
        try await session.send(PromptSubmission(text: "a\nb"))
        try await session.interrupt()
        #expect(input.sent == [
            .text("hi"), .keys([.enter]), .text("\u{1b}[200~a\nb\u{1b}[201~"), .keys([.enter]), .keys([.escape]),
        ])
    }

    @Test func effortRunsCommandAndWaitsForTheStatus() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = statusFile
        Self.write(status(mode: nil), to: file)
        let input = RecordingInput { sent in
            if sent == .keys([.enter]) { Self.write(["agent_state": "idle", "model": ["effort": "high"]], to: file) }
        }
        try await session(input).setSetting(.effort, to: "high")
        #expect(input.sent == [.text("/effort high"), .keys([.enter])])

        Self.write(status(mode: nil), to: file)
        let ignored = RecordingInput()
        await #expect(throws: AgentError.self) { try await session(ignored).setSetting(.effort, to: "max") }

        Self.write(["agent_state": "working", "model": ["effort": "low"]], to: file)
        let busy = RecordingInput()
        await #expect(throws: AgentError.self) { try await session(busy).setSetting(.effort, to: "high") }
        #expect(busy.sent.isEmpty)
    }

    @Test func modePressesShiftTabUntilTheStatusShowsTheTarget() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        Self.write(status(mode: nil), to: statusFile)
        let input = cycling(StatusMapper.modes)
        try await session(input).setSetting(.mode, to: "auto")
        #expect(input.sent == [.keys([.shiftTab]), .keys([.shiftTab])])
    }

    @Test func modeMissingFromTheCycleStopsAtTheStart() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        Self.write(status(mode: nil), to: statusFile)
        let input = cycling(["default", "accept-edits", "plan"])
        let error = await #expect(throws: AgentError.self) { try await session(input).setSetting(.mode, to: "auto") }
        #expect(error?.localizedDescription.contains("does not offer") == true)
        #expect(input.sent.count == 3)
    }

    @Test func modeNeverPressesShiftTabWhileAnApprovalIsPending() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        Self.write(status(mode: nil, pending: true), to: statusFile)
        let before = RecordingInput()
        await #expect(throws: AgentError.self) { try await session(before).setSetting(.mode, to: "plan") }
        #expect(before.sent.isEmpty)
        // An approval that appears during the cycle stops it before the next press.
        Self.write(status(mode: nil), to: statusFile)
        let during = cycling(StatusMapper.modes, pendingAfter: 1)
        await #expect(throws: AgentError.self) { try await session(during).setSetting(.mode, to: "plan") }
        #expect(during.sent == [.keys([.shiftTab])])
    }

    @Test func statusMapsTheCapturedStatusline() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        Self.write(status(mode: "plan"), to: statusFile)
        var statuses = session(RecordingInput()).status().makeAsyncIterator()
        let status = await statuses.next()
        #expect(status?.setting(.mode)?.current == "plan")
        #expect(status?.setting(.effort)?.current == "low")
    }
}
