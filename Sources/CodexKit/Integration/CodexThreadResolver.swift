import Foundation
import HerdrKit

/// Matches Codex panes to app-server threads. Pure.
///
/// Contract, per pane, first match wins:
/// 1. A thread id in the terminal title (`tui.terminal_title` with `thread-id`). A full id resolves to the loaded user
///    thread with that id, else to the id itself (a thread outside the daemon). Codex shortens the id to its first 29
///    characters; a shortened id resolves only when exactly one thread carries it among the loaded user threads, the
///    recorded threads (`unloaded(prefix)`) and the session Herdr reports. Several such threads leave the pane
///    unresolved, so a pane never maps to another thread with the same prefix. A title with a thread id never falls
///    through to rules 2 and 3, which would pick another thread.
/// 2. The session Herdr reports for the pane, unless HerdrView reported it (`ownReport`): a report of ours may be
///    stale after `/new` or `/resume`, which only the title or the directory reveal.
/// 3. The one loaded user thread in the directory of the pane that rules 1 and 2 left unclaimed; with several, the
///    one started after the agent showed up in the pane (`detected`), when exactly one did and no other pane in the
///    directory could have started it (detected before its start, or at an unknown time).
/// A thread that rule 3 picks for several panes matches none of them: two panes never map to one thread.
/// Otherwise the pane is unresolved with the reason shown to the user. Ephemeral threads (`thread_title`) never match.
public enum CodexThreadResolver {
    public struct PaneInput: Sendable, Hashable {
        public var pane: PaneID
        public var terminalTitle: String?
        public var cwd: String?
        /// Thread id from Herdr `agent_session`.
        public var herdrSession: String?
        /// The id HerdrView last reported for this pane.
        public var ownReport: String?
        /// When the integration first saw Codex in the pane; nil when unknown (the pane ran before HerdrView started).
        public var detected: Date?

        public init(
            pane: PaneID, terminalTitle: String?, cwd: String?, herdrSession: String? = nil, ownReport: String? = nil,
            detected: Date? = nil
        ) {
            self.pane = pane
            self.terminalTitle = terminalTitle
            self.cwd = cwd
            self.herdrSession = herdrSession
            self.ownReport = ownReport
            self.detected = detected
        }
    }

    public struct LoadedThread: Sendable, Hashable {
        public var id: String
        public var cwd: String?
        public var created: Date?

        public init(id: String, cwd: String?, created: Date?) {
            self.id = id
            self.cwd = cwd
            self.created = created
        }
    }

    public enum Source: Sendable, Hashable {
        case title, herdr, directory
    }

    public enum Resolution: Sendable, Hashable {
        case thread(String, source: Source)
        case unresolved(reason: String)

        public var threadID: String? {
            if case let .thread(id, _) = self { id } else { nil }
        }
    }

    /// `unloaded` gives the full ids of all recorded threads (rollout files) whose id starts with the prefix.
    public static func resolve(
        _ panes: [PaneInput], loaded: [LoadedThread], unloaded: (_ prefix: String) -> Set<String> = { _ in [] }
    ) -> [PaneID: Resolution] {
        var result: [PaneID: Resolution] = [:]
        for pane in panes {
            if let token = pane.terminalTitle.flatMap(TerminalTitle.threadID(in:)) {
                result[pane.pane] = titleMatch(token, pane: pane, loaded: loaded, unloaded: unloaded)
            } else if let id = pane.herdrSession, id != pane.ownReport {
                result[pane.pane] = .thread(id, source: .herdr)
            }
        }
        let claimed = Set(result.values.compactMap(\.threadID))
        let open = panes.filter { result[$0.pane] == nil }
        var picks: [PaneID: Resolution] = [:]
        for pane in open {
            let others = open.filter { $0.pane != pane.pane }
            picks[pane.pane] = directoryMatch(pane, others: others, loaded: loaded, claimed: claimed)
        }
        var pickers: [String: Int] = [:]
        for id in picks.values.compactMap(\.threadID) { pickers[id, default: 0] += 1 }
        for (pane, pick) in picks {
            if let id = pick.threadID, pickers[id, default: 0] > 1, let cwd = open.first(where: { $0.pane == pane })?.cwd {
                result[pane] = .unresolved(reason: ambiguityReason(normalized(cwd)))
            } else {
                result[pane] = pick
            }
        }
        return result
    }

    private static func titleMatch(
        _ token: TerminalTitle.Token, pane: PaneInput, loaded: [LoadedThread], unloaded: (String) -> Set<String>
    ) -> Resolution {
        if token.isComplete { return .thread(token.prefix, source: .title) }
        let known = Set(loaded.map(\.id).filter { $0.hasPrefix(token.prefix) }).union(unloaded(token.prefix))
        let herdr = pane.herdrSession.flatMap { $0.hasPrefix(token.prefix) ? $0 : nil }
        let candidates = known.union(herdr.map { [$0] } ?? [])
        guard candidates.count <= 1 else { return .unresolved(reason: ambiguousPrefixReason(token.prefix)) }
        guard let id = candidates.first else { return .unresolved(reason: unloadedReason(token.prefix)) }
        return .thread(id, source: known.isEmpty ? .herdr : .title)
    }

    static func ambiguousPrefixReason(_ prefix: String) -> String {
        "Several Codex threads start with \(prefix), the shortened thread ID of the terminal title; restart the Codex session to tell them apart."
    }

    static func unloadedReason(_ prefix: String) -> String {
        "Codex thread \(prefix)… runs outside the Codex app-server and has no rollout file yet; its chat shows after the first turn."
    }

    /// Rule 3 for `pane`; `others` are the other panes rule 3 resolves.
    private static func directoryMatch(
        _ pane: PaneInput, others: [PaneInput], loaded: [LoadedThread], claimed: Set<String>
    ) -> Resolution {
        guard let cwd = pane.cwd.map(normalized) else { return .unresolved(reason: "Herdr reports no directory for the pane") }
        let candidates = loaded.filter { !claimed.contains($0.id) && $0.cwd.map(normalized) == cwd }
        if candidates.count == 1 { return .thread(candidates[0].id, source: .directory) }
        if candidates.isEmpty {
            return .unresolved(reason: "No Codex thread in \(cwd) is loaded in the Codex app-server")
        }
        if let detected = pane.detected {
            let recent = candidates.filter { ($0.created ?? .distantPast) >= detected }
            if recent.count == 1, let created = recent[0].created {
                let rivals = others.filter { other in
                    other.cwd.map(normalized) == cwd && (other.detected.map { $0 <= created } ?? true)
                }
                if rivals.isEmpty { return .thread(recent[0].id, source: .directory) }
            }
        }
        return .unresolved(reason: ambiguityReason(cwd))
    }

    static func ambiguityReason(_ directory: String) -> String {
        "Several Codex threads run in \(directory). Restart the Codex sessions there so their terminal titles carry the thread ID that tells them apart."
    }

    private static func normalized(_ path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.hasPrefix("/private/") ? String(trimmed.dropFirst("/private".count)) : trimmed
    }
}

/// The thread id segment of a Codex terminal title.
///
/// Contract: segments are separated by ` | `; the thread id segment is a UUID, or its first characters followed by
/// `...` or `…` when the TUI shortened it.
public enum TerminalTitle {
    struct Token: Hashable {
        var prefix: String
        var isComplete: Bool
    }

    static let separator = " | "

    static func threadID(in title: String) -> Token? {
        for segment in title.components(separatedBy: separator) {
            if let token = token(segment.trimmingCharacters(in: .whitespaces)) { return token }
        }
        return nil
    }

    /// The title without its thread id segment and without the attention marker of the `activity` item, for display.
    /// While Codex waits for the user, the TUI blinks the `activity` item between `[ ! ] Action Required` and
    /// `[ . ] Action Required`; the agent status already shows the state, and the blinking text would flicker the title.
    /// Herdr strips the spinner frame of the item itself (`terminal_title_stripped`).
    public static func displayTitle(_ title: String) -> String {
        title.components(separatedBy: separator)
            .filter { segment in
                let trimmed = segment.trimmingCharacters(in: .whitespaces)
                return token(trimmed) == nil && !attentionMarkers.contains(trimmed)
            }
            .joined(separator: separator)
    }

    /// `activity` item texts of Codex 0.177.4 while it waits for the user.
    static let attentionMarkers: Set<String> = ["[ ! ] Action Required", "[ . ] Action Required"]

    private static func token(_ segment: String) -> Token? {
        var body = segment
        var shortened = false
        for suffix in ["...", "…"] where body.hasSuffix(suffix) {
            body = String(body.dropLast(suffix.count))
            shortened = true
        }
        guard body.count >= 13, body.allSatisfy({ $0.isHexDigit || $0 == "-" }), body.contains("-") else { return nil }
        let complete = !shortened && body.count == 36
        guard shortened || complete else { return nil }
        return Token(prefix: body.lowercased(), isComplete: complete)
    }
}
