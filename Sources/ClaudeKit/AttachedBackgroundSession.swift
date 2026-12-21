// AttachedBackgroundSession: removable heuristic. Everything that belongs to the heuristic carries this name:
// `rg AttachedBackgroundSession` lists this file, the wiring in `ClaudeIntegration` and `App.swift`, the tests and the
// docs. Removal steps: `docs/decisions.md`, entry "AttachedBackgroundSession".
//
// Problem: a Claude Code background session (`/fork`, `claude --bg`) runs in the Claude Code daemon. A pane shows such
// a session through an attach client, and neither Herdr nor a hook learns which session the client shows, so the pane
// keeps the session of the client, which has no conversation (`docs/research/claude-code.md`, Background Sessions).
// Claude Code documents no interface for the link; the heuristic reads undocumented files and the pane screen.

import Foundation
import HerdrKit
import Synchronization

/// One Claude Code process, from its file `~/.claude/sessions/<pid>.json` (undocumented).
public struct AttachedBackgroundSessionProcess: Sendable, Hashable {
    public var session: ClaudeSessionID
    /// `kind` `bg`: the process runs a background session in the daemon.
    public var isBackground: Bool
    /// `name`: the session name, which an attach client shows in the top border of the prompt box.
    public var name: String?
    /// `parkedJobId` is set: the process moved its own conversation to the background (`/resume` of a background
    /// session, or Left to the agent view) and serves as an attach client since.
    public var isAttachClient: Bool
    /// `unwatched` is not true: a terminal shows the background session.
    public var isWatched: Bool

    public init(session: ClaudeSessionID, isBackground: Bool, name: String? = nil, isAttachClient: Bool = false, isWatched: Bool = true) {
        self.session = session
        self.isBackground = isBackground
        self.name = name
        self.isAttachClient = isAttachClient
        self.isWatched = isWatched
    }

    /// Decodes a process file; nil for malformed content.
    public init?(file data: Data) {
        guard let record = try? JSONValue.parse(data), let session = record["sessionId"]?.stringValue else { return nil }
        self.init(
            session: ClaudeSessionID(rawValue: session), isBackground: record["kind"]?.stringValue == "bg",
            name: record["name"]?.stringValue, isAttachClient: record["parkedJobId"]?.stringValue != nil,
            isWatched: record["unwatched"]?.boolValue != true
        )
    }
}

/// The running Claude Code processes of the user.
///
/// Contract: `Sendable`; `processes()` never fails, a missing directory yields no processes.
public protocol AttachedBackgroundSessionProcessSource: Sendable {
    func processes() -> [AttachedBackgroundSessionProcess]
}

/// `AttachedBackgroundSessionProcessSource` on `~/.claude/sessions/<pid>.json`; files of ended processes are skipped.
public struct AttachedBackgroundSessionProcessFiles: AttachedBackgroundSessionProcessSource {
    public let directory: URL

    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/sessions")) {
        self.directory = directory
    }

    public func processes() -> [AttachedBackgroundSessionProcess] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard file.pathExtension == "json", let pid = pid_t(file.deletingPathExtension().lastPathComponent), pid > 0,
                  kill(pid, 0) == 0 || errno == EPERM, let data = try? Data(contentsOf: file) else { return nil }
            return AttachedBackgroundSessionProcess(file: data)
        }
    }
}

/// Which background session a pane shows. Pure.
public enum AttachedBackgroundSession {
    /// Result of `match(shownBy:processes:promptTitle:)`.
    public enum Match: Sendable, Hashable {
        /// `client` is no attach client and shows its own conversation.
        case ownConversation
        case session(ClaudeSessionID)
        /// An attach client whose background session the heuristic cannot name.
        case unknown(Unknown)
    }

    public enum Unknown: Sendable, Hashable {
        /// No title in the prompt box (agent view, unnamed session, dialog, prompt box scrolled out).
        case noTitle
        /// The title names `count` watched background sessions, none or several (also the title of a subagent).
        case candidates(title: String, count: Int)
        /// Herdr returned no screen of the pane.
        case screenUnreadable
        /// Herdr answered the reports of the session and kept another session.
        case reportIgnored
        /// Herdr answered the reports of the session with an error, or not at all.
        case reportFailed

        /// Reason for the chat placeholder of the pane.
        public var message: String {
            let lead = "Couldn't find the background session this pane shows: "
            switch self {
            case .noTitle: return lead + "no session name on screen. Open the session in the pane."
            case let .candidates(title, 0): return lead + "no attached session is named “\(title)”."
            case let .candidates(title, count):
                return lead + "\(count) attached sessions match “\(title)”. Rename one with /rename."
            case .screenUnreadable: return lead + "Herdr returned no pane screen."
            case .reportIgnored: return "Couldn't show the background session of this pane: Herdr kept the previous session."
            case .reportFailed: return "Couldn't show the background session of this pane: Herdr rejected the session report."
            }
        }
    }

    /// The background session that the attach client with session `client` shows.
    ///
    /// Rules:
    /// - `client` must be an attach client (`isAttachClient`); any other session shows its own conversation.
    /// - Candidates are the watched background sessions.
    /// - The pane must name the session: `promptTitle`, the title in the top border of the prompt box
    ///   (`promptTitle(screen:)`), equals the name of exactly one candidate, or starts it when cut with `…`.
    ///   Without a title, or with a title that names no candidate or several, the result is `unknown`: another pane
    ///   may show the only candidate.
    public static func match(
        shownBy client: ClaudeSessionID, processes: [AttachedBackgroundSessionProcess], promptTitle: String?
    ) -> Match {
        guard processes.contains(where: { $0.session == client && $0.isAttachClient }) else { return .ownConversation }
        guard let promptTitle else { return .unknown(.noTitle) }
        let panel = AgentPanel(rows: [], viewedTitle: promptTitle)
        let named = processes.filter { process in
            process.isBackground && process.isWatched && process.name.map(panel.shows(agent:)) == true
        }
        return named.count == 1 ? .session(named[0].session) : .unknown(.candidates(title: promptTitle, count: named.count))
    }

    /// Title in the top border of the prompt box on a Claude Code screen; nil for a border without title and for a
    /// screen without a complete prompt box.
    /// The top border is the line above the prompt line (`❯` in the first column; further draft lines are indented),
    /// so a draft of any height and a draft line that looks like a border change nothing. Forms of the border (Claude
    /// Code 2.1.346): `──── Alpha ⑂ ─`, and ` Alpha single-wo… ─` without leading rule once the name is cut.
    /// A prompt box scrolled past its prompt line (`─── ↑ 2 more  Alpha … ─`) yields nil.
    /// `AgentPanel(screen:)` reads the same border, but only on a screen with an empty line below the footer.
    public static func promptTitle(screen text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        func trimmed(_ index: Int) -> String {
            lines[index].replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespaces)
        }
        guard let bottom = lines.indices.last(where: { !trimmed($0).isEmpty && trimmed($0).allSatisfy { $0 == "─" } }),
              let prompt = lines[..<bottom].lastIndex(where: { $0.hasPrefix("❯") }), prompt > lines.startIndex,
              trimmed(prompt - 1).hasSuffix("─") else { return nil }
        let title = trimmed(prompt - 1).trimmingCharacters(in: CharacterSet(charactersIn: "─ "))
        return title.isEmpty ? nil : title
    }
}

/// Reports the background session a Claude pane shows to Herdr (`pane.report_agent_session`, as `CodexIntegration`
/// does for threads), so the snapshot names the session and the chat follows without further changes.
///
/// Contract:
/// - `follow(store:)` checks the Claude panes of the snapshot every `pollInterval` and runs until the calling task is
///   cancelled; a report is followed by `store.refresh()`.
/// - A pane is followed from the check in which the session Herdr names for the pane belongs to an attach client,
///   for as long as that client lives as an attach client and Herdr names the client, the reported session, or
///   another background session (a hook of a background session reports with the environment of the daemon and can
///   replace the session of an unrelated pane). Any other session ends the following: a new process runs in the pane.
/// - The session the screen names is reported until Herdr shows it, at most `maxReports` times in a row; a pane whose
///   session Herdr shows keeps it while the screen has no title or a title that names no background session (dialog,
///   title of a subagent, prompt box scrolled out).
/// - `problem(of:)` names a followed pane whose session is not shown and could not be named in two checks in a row
///   (no title, no or several sessions of the title, unreadable screen), a pane whose title names several sessions,
///   and a pane whose reports Herdr ignored or failed twice in a row; the chat shows the reason in place of a
///   conversation. An attach client whose process file Claude Code no longer writes in the known form is not
///   followed and has no problem: nothing distinguishes it from an ordinary session.
/// - Process files and the pane screen are read only while a Claude pane exists; the screen only for followed panes.
public actor AttachedBackgroundSessionFollower {
    private let processes: any AttachedBackgroundSessionProcessSource
    private let screens: any PaneScreenReader
    private let herdr: any HerdrTransport
    private let pollInterval: Duration
    private struct Following {
        var client: ClaudeSessionID
        /// The session the screen named last.
        var shown: ClaudeSessionID?
        /// Reports of `shown` Herdr answered without showing the session since.
        var reports = 0
        var failedReports = 0
        /// Consecutive checks without a named session.
        var unknownChecks = 0
    }

    private var following: [PaneID: Following] = [:]
    private let problems = Mutex<[PaneID: AttachedBackgroundSession.Unknown]>([:])
    private static let checksBeforeProblem = 2
    static let maxReports = 3

    /// Rows of the pane screen that hold the prompt box of Claude Code.
    private static let screenLines = 40

    public init(
        processes: any AttachedBackgroundSessionProcessSource = AttachedBackgroundSessionProcessFiles(),
        screens: any PaneScreenReader, herdr: any HerdrTransport, pollInterval: Duration = .seconds(2)
    ) {
        self.processes = processes
        self.screens = screens
        self.herdr = herdr
        self.pollInterval = pollInterval
    }

    @MainActor public func follow(store: any HerdrSessionStore) async {
        while !Task.isCancelled {
            if await check(store.snapshot.agents) { await store.refresh() }
            try? await Task.sleep(for: pollInterval)
        }
    }

    /// Why the chat of `pane` has no session: the pane shows a background session the follower cannot name, or Herdr
    /// ignored the report. Nil for every other pane. Synchronous, no I/O; the value of the latest check.
    public nonisolated func problem(of pane: PaneID) -> String? {
        problems.withLock { $0[pane]?.message }
    }

    /// One check of `agents`; true when a pane got a new report.
    func check(_ agents: [Agent]) async -> Bool {
        let panes = agents.filter { $0.agent == "claude" }
        following = following.filter { pane, _ in panes.contains { $0.id == pane } }
        var found: [PaneID: AttachedBackgroundSession.Unknown] = [:]
        defer { problems.withLock { $0 = found } }
        guard !panes.isEmpty else { return false }
        let processes = processes.processes()
        func isAttachClient(_ session: ClaudeSessionID) -> Bool {
            processes.contains { $0.session == session && $0.isAttachClient }
        }
        var changed = false
        for agent in panes {
            guard let herdrSession = agent.claudeSession else {
                following[agent.id] = nil
                continue
            }
            if let state = following[agent.id] {
                let known = herdrSession == state.client || herdrSession == state.shown
                    || processes.contains { $0.session == herdrSession && $0.isBackground }
                if !known || !isAttachClient(state.client) { following[agent.id] = nil }
            }
            if following[agent.id] == nil, isAttachClient(herdrSession) { following[agent.id] = Following(client: herdrSession) }
            guard var state = following[agent.id] else { continue }
            defer { following[agent.id] = state }

            let match: AttachedBackgroundSession.Match
            if let screen = try? await screens.visibleText(of: agent.id, lines: Self.screenLines) {
                match = AttachedBackgroundSession.match(
                    shownBy: state.client, processes: processes, promptTitle: AttachedBackgroundSession.promptTitle(screen: screen)
                )
            } else {
                match = .unknown(.screenUnreadable)
            }
            switch match {
            case .ownConversation: break
            case let .unknown(unknown):
                state.unknownChecks += 1
                // A pane whose session Herdr shows keeps it, unless the title names several sessions: then the pane
                // shows a session, and nothing tells which.
                var keepsSession = state.shown == herdrSession
                if case let .candidates(_, count) = unknown, count > 1 { keepsSession = false }
                if !keepsSession, state.unknownChecks >= Self.checksBeforeProblem { found[agent.id] = unknown }
            case let .session(shown):
                state.unknownChecks = 0
                if state.shown != shown { (state.shown, state.reports, state.failedReports) = (shown, 0, 0) }
                guard shown != herdrSession else {
                    (state.reports, state.failedReports) = (0, 0)
                    break
                }
                if state.reports >= Self.checksBeforeProblem { found[agent.id] = .reportIgnored }
                guard state.reports < Self.maxReports else { break }
                if await report(shown, pane: agent.id) {
                    state.reports += 1
                    state.failedReports = 0
                    changed = true
                } else {
                    state.failedReports += 1
                    if state.failedReports >= Self.checksBeforeProblem { found[agent.id] = .reportFailed }
                }
            }
        }
        return changed
    }

    private func report(_ session: ClaudeSessionID, pane: PaneID) async -> Bool {
        let result = try? await herdr.request(method: "pane.report_agent_session", params: [
            "pane_id": .string(pane.rawValue), "source": "herdr:claude", "agent": "claude",
            "seq": .int(Int(Date().timeIntervalSince1970 * 1_000_000_000)), "agent_session_id": .string(session.rawValue),
            // Herdr replaces the Claude session of a pane only for the start sources `clear`, `resume` and `compact`.
            "session_start_source": "resume",
        ])
        return result != nil
    }
}
