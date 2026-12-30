import AgentKit
import FileStoreKit
import Foundation
import HerdrKit
import PerfKit

/// Identifies one transcript file: a session, or a subagent of it.
public struct TranscriptID: Sendable, Hashable {
    public var session: ClaudeSessionID
    /// `agent_id` of a subagent; its transcript lives in `<session>/subagents/agent-<id>.jsonl`.
    public var subagent: String?

    public init(session: ClaudeSessionID, subagent: String? = nil) {
        self.session = session
        self.subagent = subagent
    }
}

/// One element of a `TranscriptSource` stream.
public enum TranscriptUpdate: Sendable, Hashable {
    /// Lines that replace every line delivered before, in file order.
    /// `complete` false: only the lines at the end of the transcript (its tail); a complete snapshot follows.
    case snapshot([TranscriptLine], complete: Bool)
    /// Lines appended after the lines delivered before, in file order.
    case appended([TranscriptLine])

    public var lines: [TranscriptLine] {
        switch self {
        case let .snapshot(lines, _), let .appended(lines): lines
        }
    }
}

/// Source of transcript lines for one session.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; call from any context.
/// - `lines(_:)` returns a new, independent stream per call.
/// - The first element is a snapshot. A complete snapshot holds every line already in the transcript; it is empty
///   when the transcript has no lines or does not exist yet (a new session before its first prompt). An implementation
///   may first deliver an incomplete snapshot of the tail of a long transcript, so the latest content shows before the
///   whole transcript is parsed; the complete snapshot then follows before any `appended` element.
///   Each later element appends newly written lines, in file order.
///   Only lines with a node or with records are delivered; `appended` elements are never empty.
///   A file replaced or truncated is read again from its start, so appended lines may repeat earlier ones.
/// - A transcript that does not exist yet is not an error: after the empty first element the stream waits until it
///   appears. A transcript that
///   disappears (moved, deleted) is searched for again; reading resumes after the records already delivered when it
///   reappears.
/// - The stream finishes with an error only when the file exists and cannot be read; `ClaudeError.io` names the path
///   and the cause.
/// - Lifecycle: the stream runs until the consumer cancels its task or stops iterating; cancellation releases the file.
/// - Feed elements into `Transcript.apply(_:)` to obtain the conversation. State derived from an incomplete snapshot
///   (titles, permission mode, background shells, subagents, the active branch across rewinds older than the tail) may
///   be incomplete or wrong until the complete snapshot replaces it. A snapshot replaces the whole transcript, so a
///   local change to the transcript made before it (a rewind while the tail shows) is undone.
public protocol TranscriptSource: Sendable {
    func lines(_ id: TranscriptID) -> AsyncThrowingStream<TranscriptUpdate, Error>
}

/// `TranscriptSource` over `~/.claude/projects/*/<session>.jsonl`, polling for appended bytes.
/// Searches for a missing transcript every `pollInterval`. Once found, reads at most every `pollInterval` and between
/// reads waits for a change of the file (`FileChangeSignal`), at most `idleInterval`.
/// A transcript longer than twice `tailBytes` first yields an incomplete snapshot of its tail (`TranscriptTail`), then
/// the complete snapshot, parsed from the whole file.
public struct FileTranscriptSource: TranscriptSource {
    public let projectsDirectory: URL
    public let pollInterval: Duration
    public let idleInterval: Duration
    /// Initial size of the tail snapshot.
    public let tailBytes: Int
    /// Blocks (`ConversationTurns.blocks` of `ClaudeConversation.items`) the tail snapshot holds at least: one page of the chat window, which opens at
    /// the end.
    public let tailBlocks: Int

    public init(
        projectsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects"),
        pollInterval: Duration = .milliseconds(400), idleInterval: Duration = .seconds(5),
        tailBytes: Int = 512 * 1024, tailBlocks: Int = 60
    ) {
        self.projectsDirectory = projectsDirectory
        self.pollInterval = pollInterval
        self.idleInterval = idleInterval
        self.tailBytes = tailBytes
        self.tailBlocks = tailBlocks
    }

    public func lines(_ id: TranscriptID) -> AsyncThrowingStream<TranscriptUpdate, Error> {
        let source = self
        let includeSidechains = id.subagent != nil
        return AsyncThrowingStream { continuation in
            let task = Task {
                var follower = FileFollower()
                var path: URL?
                var signal: FileChangeSignal?
                var first = true
                /// A complete snapshot was yielded; until then a read yields one.
                var complete = false
                while !Task.isCancelled {
                    if path == nil {
                        path = Perf.measure("transcript.locate", .transcript) { source.locate(id) }
                        // Armed before the read, so an append between read and wait still wakes the wait.
                        signal = path.map(FileChangeSignal.init(url:))
                    }
                    if path == nil, first {
                        continuation.yield(.snapshot([], complete: true))
                        first = false
                        complete = true
                    }
                    var found = false
                    if let current = path {
                        if first, let tail = source.tail(current, includeSidechains: includeSidechains) {
                            continuation.yield(.snapshot(tail, complete: false))
                            first = false
                        }
                        let lines: [Data]
                        let reading = Perf.begin("transcript.read", .transcript)
                        do throws(FileFollowerError) {
                            guard let read = try follower.newLines(current) else {
                                Perf.end(reading)
                                path = nil
                                continue
                            }
                            lines = read
                        } catch let .io(path, reason) {
                            Perf.end(reading)
                            continuation.finish(throwing: ClaudeError.io(path: path, reason: reason))
                            return
                        }
                        Perf.end(reading, units: lines.reduce(0) { $0 + $1.count })
                        found = !lines.isEmpty
                        let parsing = Perf.begin("transcript.parse", .transcript)
                        let parsed = TranscriptTail.parse(lines, includeSidechains: includeSidechains)
                        Perf.end(parsing, units: lines.count)
                        if !complete {
                            continuation.yield(.snapshot(parsed, complete: true))
                            complete = true
                        } else if !parsed.isEmpty {
                            continuation.yield(.appended(parsed))
                        }
                        first = false
                    }
                    Perf.event(found ? "transcript.poll.work" : "transcript.poll.idle", .transcript)
                    try? await Task.sleep(for: source.pollInterval)
                    await signal?.wait(upTo: source.idleInterval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Tail snapshot of the file at `path`; nil when `TranscriptTail` reads none or the file cannot be read (the full
    /// read then reports the cause).
    func tail(_ path: URL, includeSidechains: Bool) -> [TranscriptLine]? {
        guard let handle = try? FileHandle(forReadingFrom: path) else { return nil }
        defer { try? handle.close() }
        let interval = Perf.begin("transcript.tail", .transcript)
        let tail = TranscriptTail(initialBytes: UInt64(tailBytes), blocks: tailBlocks, includeSidechains: includeSidechains)
        let lines = try? tail.lines(size: handle.seekToEnd()) { offset, count in
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count) ?? Data()
        }
        Perf.end(interval, units: lines?.count ?? 0)
        return lines
    }

    /// Project directory names derive from the session cwd, which may differ from the pane cwd (worktrees), so every
    /// project directory is searched.
    package func locate(_ id: TranscriptID) -> URL? {
        let file = id.subagent.map { "\(id.session.rawValue)/subagents/agent-\($0).jsonl" } ?? "\(id.session.rawValue).jsonl"
        let dirs = (try? FileManager.default.contentsOfDirectory(at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
        return dirs.lazy.map { $0.appending(path: file) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

extension FileTranscriptSource {
    /// ID of the subagent that the tool call `toolUseID` started, from `<session>/subagents/agent-<id>.meta.json`
    /// (`toolUseId`, written at launch); nil while no file names the call. Every project directory is searched, as for
    /// transcripts.
    package func subagentID(session: ClaudeSessionID, toolUseID: String) -> String? {
        let manager = FileManager.default
        let projects = (try? manager.contentsOfDirectory(at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
        for project in projects {
            let folder = project.appending(path: "\(session.rawValue)/subagents", directoryHint: .isDirectory)
            guard let files = try? manager.contentsOfDirectory(atPath: folder.path) else { continue }
            for file in files where file.hasPrefix("agent-") && file.hasSuffix(".meta.json") {
                guard let data = try? Data(contentsOf: folder.appending(path: file)),
                      let meta = try? JSONValue.parse(data), meta["toolUseId"]?.stringValue == toolUseID else { continue }
                return String(file.dropFirst("agent-".count).dropLast(".meta.json".count))
            }
        }
        return nil
    }
}

/// Lines at the end of a transcript file, read backwards in growing chunks until they hold one page of the chat.
///
/// Contract (pure apart from `read`):
/// - `lines(size:read:)` reads the last `initialBytes` of a file of `size` bytes through `read(offset, count)`, then
///   twice as many bytes, and so on, until the lines hold more than `blocks` blocks (`ConversationTurns.blocks`; the
///   first block may be a cut turn) or the next read would exceed half the file. The result holds the parsed lines
///   between the first and the last newline read, in file order: a line cut by the start of the read bytes and bytes
///   after the last newline (a line still being written) are left out.
/// - Nil when `size` is at most twice `initialBytes`, or when the last `initialBytes` hold no newline.
struct TranscriptTail {
    var initialBytes: UInt64
    var blocks: Int
    var includeSidechains: Bool

    func lines(size: UInt64, read: (_ offset: UInt64, _ count: Int) throws -> Data) rethrows -> [TranscriptLine]? {
        guard initialBytes > 0, size > 2 * initialBytes else { return nil }
        var length = initialBytes
        // First byte read so far; bytes from there to the first newline after it, the line cut by `start`.
        var start = size
        var head = Data()
        var lines: [TranscriptLine] = []
        while true {
            let from = size - length
            var bytes = try read(from, Int(start - from))
            if start == size {
                guard let last = bytes.lastIndex(of: Self.newline) else { return nil }
                bytes = bytes[bytes.startIndex..<last]
            } else {
                bytes.append(head)
            }
            let cut = Self.cut(bytes)
            head = cut.head
            lines = Self.parse(cut.lines, includeSidechains: includeSidechains) + lines
            start = from
            if length * 2 > size / 2 || enough(lines) { return lines }
            length *= 2
        }
    }

    private func enough(_ lines: [TranscriptLine]) -> Bool {
        ConversationTurns.blocks(ClaudeConversation.items(Transcript(lines: lines).entries), isWorking: false).count > blocks
    }

    private static let newline = UInt8(ascii: "\n")

    /// Splits bytes that start inside a line: `head` holds the bytes before the first newline, `lines` the complete
    /// lines after it.
    static func cut(_ bytes: Data) -> (head: Data, lines: [Data]) {
        guard let first = bytes.firstIndex(of: newline) else { return (bytes, []) }
        let rest = bytes[bytes.index(after: first)...]
        return (Data(bytes[bytes.startIndex..<first]), rest.split(separator: newline).map { Data($0) })
    }

    /// Parses raw lines, keeping only lines with a node or with records.
    static func parse(_ lines: [Data], includeSidechains: Bool) -> [TranscriptLine] {
        lines.map { TranscriptParser.line($0, includeSidechains: includeSidechains) }
            .filter { $0.node != nil || !$0.records.isEmpty }
    }
}
