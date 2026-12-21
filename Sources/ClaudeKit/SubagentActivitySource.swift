import Foundation
import HerdrKit
import PerfKit

/// Identifies one subagent of a session for `SubagentActivitySource`.
public struct SubagentReference: Sendable, Hashable {
    public var session: ClaudeSessionID
    /// `tool_use.id` of the `Task`/`Agent` call that started the subagent.
    public var toolUseID: String
    /// `agentId` when the parent transcript already names it (background agents, finished runs).
    public var agentID: String?

    public init(session: ClaudeSessionID, toolUseID: String, agentID: String? = nil) {
        self.session = session
        self.toolUseID = toolUseID
        self.agentID = agentID
    }
}

/// Transcript and live progress of one subagent, read from its own transcript file.
///
/// Contract:
/// - Isolation: implementations are `Sendable`; call from any context.
/// - `transcript(of:)` returns a new, independent stream per call with the `TranscriptSource` element contract for the
///   subagent transcript once the `agentID` is resolved: snapshots (an empty one while the transcript file does not
///   exist yet), then appended lines.
/// - `activity(of:)` returns a new, independent stream per call. The first element is the activity of the whole
///   subagent transcript once the `agentID` is resolved; each later element follows newly appended records.
/// - A subagent whose `agentID` is nil is resolved from its `toolUseID`. A subagent or transcript not found yet is
///   not an error: the stream waits silently (a foreground subagent reports its `agentId` only at its end).
/// - Both streams finish with an error only when the subagent transcript exists and cannot be read (`ClaudeError.io`).
/// - Lifecycle: a stream runs until the consumer cancels its task or stops iterating.
public protocol SubagentActivitySource: Sendable {
    func transcript(of subagent: SubagentReference) -> AsyncThrowingStream<TranscriptUpdate, Error>
    func activity(of subagent: SubagentReference) -> AsyncThrowingStream<SubagentActivity, Error>
}

/// `SubagentActivitySource` over the subagent files of Claude Code: `<session>/subagents/agent-<id>.meta.json`
/// (`toolUseId` of the starting call, written at launch) maps the call to the agent, `agent-<id>.jsonl` is read
/// through `transcripts`.
public struct FileSubagentActivitySource: SubagentActivitySource {
    public let projectsDirectory: URL
    public let transcripts: any TranscriptSource
    public let pollInterval: Duration

    public init(
        transcripts: any TranscriptSource,
        projectsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects"),
        pollInterval: Duration = .seconds(1)
    ) {
        self.transcripts = transcripts
        self.projectsDirectory = projectsDirectory
        self.pollInterval = pollInterval
    }

    public func transcript(of subagent: SubagentReference) -> AsyncThrowingStream<TranscriptUpdate, Error> {
        let source = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                var agentID = subagent.agentID
                while agentID == nil, !Task.isCancelled {
                    agentID = source.agentID(session: subagent.session, toolUseID: subagent.toolUseID)
                    Perf.event(agentID == nil ? "subagent.locate.poll.idle" : "subagent.locate.poll.work", .live)
                    if agentID == nil { try? await Task.sleep(for: source.pollInterval) }
                }
                guard let agentID else { return continuation.finish() }
                do {
                    for try await update in source.transcripts.lines(TranscriptID(session: subagent.session, subagent: agentID)) {
                        continuation.yield(update)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func activity(of subagent: SubagentReference) -> AsyncThrowingStream<SubagentActivity, Error> {
        let lines = transcript(of: subagent)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var activity = SubagentActivity()
                do {
                    for try await update in lines {
                        switch update {
                        // The complete snapshot follows; activity counts need the whole transcript.
                        case .snapshot(_, complete: false): continue
                        case let .snapshot(lines, complete: true):
                            activity = SubagentActivity()
                            activity.apply(lines.flatMap(\.records))
                        case let .appended(lines):
                            activity.apply(lines.flatMap(\.records))
                        }
                        continuation.yield(activity)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `agentId` whose meta file names `toolUseID`; every project directory is searched, as for transcripts.
    package func agentID(session: ClaudeSessionID, toolUseID: String) -> String? {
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
