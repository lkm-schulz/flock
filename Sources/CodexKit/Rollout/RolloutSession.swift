import AgentKit
import Foundation
import HerdrKit

/// Read-only `AgentSession` of a Codex TUI that runs its own embedded app-server, so the daemon does not hold its
/// thread. Follows the rollout file of the thread.
///
/// Contract:
/// - Capability `subagents` only; `send`, `interrupt` and `setSetting` throw `AgentError.unsupported` with a hint to
///   use the terminal.
/// - `conversation()` yields the whole rollout file, then appended items, polling every `pollInterval`. Fails with
///   `AgentError.unavailable` and the reason when no rollout file of the thread exists after the first lookup window,
///   or when the file cannot be opened or read.
/// - With `endsOpenTurn` (no app-server holds the thread, so nothing runs its turn), a turn the rollout leaves open is
///   followed by a `disconnected` notice, kept last while items arrive and removed once the rollout ends the turn.
/// - `status()` carries token counts and the directory from the rollout; `requests()` stays empty (approvals appear in
///   the terminal only).
/// - Subagents come from the rollout (`RolloutParser`): `.subagents` after each read that changes them, starting tools
///   updated in place. `subagentConversation` and `subagentProgress` follow the rollout of the subagent thread like
///   `conversation()`, without the `disconnected` notice; the subagent thread has no rollout before its first turn.
struct RolloutSession: AgentSession {
    let id: AgentSessionID
    let pane: PaneID
    let codexHome: URL
    var pollInterval: Duration = .seconds(1)
    var endsOpenTurn = false

    static let capabilities: AgentCapabilities = [.subagents]

    var capabilities: AgentCapabilities { Self.capabilities }

    var readOnlyReason: String? { CodexIntegration.embeddedReason }

    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        conversation(of: id.value, endsOpenTurn: endsOpenTurn)
    }

    func subagentConversation(_ subagent: Subagent) -> AsyncThrowingStream<ConversationUpdate, Error> {
        guard let thread = subagent.agentID else { return AsyncThrowingStream { _ in } }
        return conversation(of: thread, endsOpenTurn: false)
    }

    func subagentProgress(_ subagent: Subagent) -> AsyncThrowingStream<SubagentProgress, Error> {
        guard let thread = subagent.agentID else { return AsyncThrowingStream { $0.finish() } }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var last: SubagentProgress?
                await follow(thread) { parser, _, _ in
                    let tools = parser.items.compactMap(\.tool)
                    let progress = SubagentProgress(
                        toolCount: tools.count,
                        lastTool: tools.last.map(SubagentProgress.Tool.init),
                        contextTokens: parser.status.contextTokens
                    )
                    guard progress != last else { return }
                    last = progress
                    continuation.yield(progress)
                } failed: { reason in
                    continuation.finish(throwing: AgentError.unavailable(reason))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Items of the rollout of `thread`; see the type contract.
    private func conversation(of thread: String, endsOpenTurn: Bool) -> AsyncThrowingStream<ConversationUpdate, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var shown: ConversationItem?
                var items: [ConversationItem] = []
                var subagents: [Subagent] = []
                await follow(thread) { parser, added, isFirst in
                    let marker = endsOpenTurn ? parser.openTurn.map { Self.disconnected(after: parser.items.last?.id ?? $0) } : nil
                    let current = parser.conversation
                    // Items only append; a changed earlier item is a starting tool whose subagent changed.
                    let changed = zip(items, current.items).compactMap { old, new in old == new ? nil : new }
                    let appended = current.items.dropFirst(items.count)
                    items = current.items
                    if isFirst {
                        continuation.yield(.reset(items + [marker].compactMap(\.self), isComplete: true))
                    } else if !added.isEmpty || !changed.isEmpty || marker != shown {
                        // The new marker goes in before the old one goes out, so the turn never shows running between.
                        let upserted = changed + appended + [marker].compactMap(\.self)
                        if !upserted.isEmpty { continuation.yield(.upsert(upserted)) }
                        if let shown, shown.id != marker?.id { continuation.yield(.remove([shown.id])) }
                    }
                    if current.subagents != subagents {
                        subagents = current.subagents
                        continuation.yield(.subagents(subagents))
                    }
                    shown = marker
                } failed: { reason in
                    continuation.finish(throwing: AgentError.unavailable(reason))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func status() -> AsyncStream<SessionStatus> {
        AsyncStream { continuation in
            let task = Task {
                var last: SessionStatus?
                await follow(id.value) { parser, _, _ in
                    var status = parser.status
                    if let last { status.capturedAt = last.capturedAt }
                    guard status != last else { return }
                    status.capturedAt = Date()
                    last = status
                    continuation.yield(status)
                } failed: { _ in }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func requests() -> AsyncStream<[AgentRequest]> {
        AsyncStream { continuation in continuation.yield([]) }
    }

    func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        throw AgentError.requestGone(id: request)
    }

    func send(_ prompt: PromptSubmission) async throws { throw Self.terminalOnly("Prompts") }
    func interrupt() async throws { throw Self.terminalOnly("Interrupting") }
    func setSetting(_ setting: AgentSettingID, to value: String) async throws { throw Self.terminalOnly("Settings") }

    /// Notice that ends an open turn; its id names the item it follows, so a later marker has another id.
    private static func disconnected(after itemID: String) -> ConversationItem {
        ConversationItem(id: "disconnected:\(itemID)", content: .notice(Notice(kind: .disconnected, text: disconnectedText)))
    }

    static let disconnectedText = "Disconnected: the Codex app-server restarted or stopped during this turn."

    private static func terminalOnly(_ feature: String) -> AgentError {
        .unsupported("\(feature) for a Codex TUI outside the Codex app-server (use the terminal)")
    }

    /// Calls `update` after each read until cancelled; `isFirst` marks the read of the whole file. Calls `failed` with
    /// the reason and returns when the file is missing or cannot be read.
    private func follow(
        _ thread: String, _ update: (RolloutParser, [ConversationItem], Bool) -> Void, failed: (String) -> Void
    ) async {
        var file: URL?
        for _ in 0..<5 where file == nil {
            file = Self.rolloutFile(thread: thread, codexHome: codexHome)
            if file == nil { try? await Task.sleep(for: pollInterval) }
            if Task.isCancelled { return }
        }
        guard let file else {
            failed("No rollout file of Codex thread \(thread) in \(codexHome.path)/sessions")
            return
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch {
            failed("Cannot open \(file.path): \(error.localizedDescription)")
            return
        }
        defer { try? handle.close() }
        var parser = RolloutParser()
        var isFirst = true
        while !Task.isCancelled {
            let data: Data
            do {
                data = try handle.readToEnd() ?? Data()
            } catch {
                failed("Cannot read \(file.path): \(error.localizedDescription)")
                return
            }
            let added = parser.consume(data)
            update(parser, added, isFirst)
            isFirst = false
            try? await Task.sleep(for: pollInterval)
        }
    }

    /// The newest `rollout-*-<thread>.jsonl` below `sessions`.
    static func rolloutFile(thread: String, codexHome: URL) -> URL? {
        newestRollout(codexHome: codexHome) { $0 == thread }?.url
    }

    /// Origin of `thread` from `session_meta.source` in the first line of its newest rollout file; nil without a
    /// rollout file or a readable first line.
    static func origin(thread: String, codexHome: URL) -> CodexThreadOrigin? {
        guard let url = rolloutFile(thread: thread, codexHome: codexHome), let line = firstLine(of: url) else { return nil }
        guard let meta = try? JSONValue.parse(line), meta["type"]?.stringValue == "session_meta",
              let source = meta["payload"]?["source"] else { return nil }
        return CodexThreadOrigin(source: source)
    }

    /// The first line of `url` without its newline; nil when unreadable or longer than `maxHeader`.
    private static func firstLine(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var data = Data()
        while data.count < maxHeader {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { return nil }
            if let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                return data + chunk[..<newline]
            }
            data += chunk
        }
        return nil
    }

    /// `session_meta` carries the base instructions, tens of kilobytes; a longer first line is no rollout header.
    private static let maxHeader = 4 * 1024 * 1024

    /// Thread ids of all rollout files below `sessions`.
    static func threadIDs(codexHome: URL) -> Set<String> {
        var ids: Set<String> = []
        rollouts(codexHome: codexHome) { _, thread in ids.insert(thread) }
        return ids
    }

    /// Rollout files are named `rollout-<timestamp>-<thread>.jsonl`; the thread id is the trailing UUID (36 characters).
    private static func newestRollout(codexHome: URL, matching: (String) -> Bool) -> (url: URL, thread: String)? {
        var best: (url: URL, thread: String, date: Date)?
        rollouts(codexHome: codexHome) { url, thread in
            guard matching(thread) else { return }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if best == nil || date > best!.date { best = (url, thread, date) }
        }
        return best.map { ($0.url, $0.thread) }
    }

    private static func rollouts(codexHome: URL, _ visit: (URL, String) -> Void) {
        let sessions = codexHome.appending(path: "sessions")
        guard let enumerator = FileManager.default.enumerator(
            at: sessions, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { continue }
            visit(url, String(name.dropLast(".jsonl".count).suffix(36)))
        }
    }
}
