import Foundation

/// The agent panel Claude Code draws below the prompt while agents run, as read from the pane screen. Pure.
///
/// Layout (Claude Code 2.1.326), below the rule that closes the prompt box: status line, hint line, an empty line,
/// then one row per agent, the main conversation first:
///
/// ```
/// ───────────────────────────────
///   Haiku 5.5 (medium) | 54.5k
///   ↑/↓ to select · enter to view
///
/// ❯ ◯ main
///   ⏺ general-purpose  Sleeper B        4m 5s · ↓ 43.0k tokens
/// ```
///
/// `❯` marks the keyboard selection (`footer:up`, `footer:down`), `⏺` the agent whose transcript the prompt shows.
/// Contract: `init(screen:)` accepts any text; text without the panel yields no rows.
public struct AgentPanel: Sendable, Hashable {
    public struct Row: Sendable, Hashable {
        /// Row text without selection marker and glyph, e.g. `general-purpose  Sleeper B   4m 5s`.
        public var label: String
        public var isSelected: Bool
        /// The prompt shows the transcript of this agent and sends to it.
        public var isViewed: Bool

        public var isMain: Bool { label == "main" }

        public init(label: String, isSelected: Bool = false, isViewed: Bool = false) {
            self.label = label
            self.isSelected = isSelected
            self.isViewed = isViewed
        }
    }

    public var rows: [Row]
    /// Line above the rows; changes with the keyboard focus of the panel (`↓ to manage`, `enter to view tasks`).
    public var hint: String
    /// Title in the top border of the prompt box (`──── Sleeper B ─`): the description of the subagent whose transcript
    /// the prompt shows; nil while the prompt shows the main conversation.
    public var viewedTitle: String?

    public init(rows: [Row], hint: String = "", viewedTitle: String? = nil) {
        self.rows = rows
        self.hint = hint
        self.viewedTitle = viewedTitle
    }

    public init(screen text: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespaces) }
        guard let rule = lines.lastIndex(where: { !$0.isEmpty && $0.allSatisfy { $0 == "─" } }),
              let gap = lines[(rule + 1)...].firstIndex(where: \.isEmpty)
        else {
            self.init(rows: [])
            return
        }
        let hint = lines[(rule + 1)..<gap].last ?? ""
        let top = lines[..<rule].lastIndex { $0.hasPrefix("─") }
        self.init(rows: lines[(gap + 1)...].compactMap(Self.row), hint: hint, viewedTitle: top.flatMap { Self.title(lines[$0]) })
    }

    /// `──── Sleeper B ─` yields `Sleeper B`; a plain rule yields nil.
    private static func title(_ line: String) -> String? {
        let text = line.trimmingCharacters(in: CharacterSet(charactersIn: "─ "))
        return text.isEmpty ? nil : text
    }

    /// `❯ ◯ main` or `⏺ general-purpose  Sleeper B`; nil for a line of another shape.
    private static func row(_ line: String) -> Row? {
        var rest = Substring(line)
        let isSelected = rest.hasPrefix("❯")
        if isSelected { rest = rest.dropFirst().drop { $0 == " " } }
        guard let glyph = rest.first, !glyph.isLetter, !glyph.isNumber, rest.dropFirst().first == " " else { return nil }
        let label = rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return nil }
        return Row(label: label, isSelected: isSelected, isViewed: glyph == "⏺")
    }

    public var selectedIndex: Int? { rows.firstIndex(where: \.isSelected) }
    public var viewedIndex: Int? { rows.firstIndex(where: \.isViewed) }
    /// The panel holds the keyboard: a row is selected, or a footer item above the rows (`2 shells`), which only the
    /// hint (`enter to view tasks`) shows.
    public var isFocused: Bool { selectedIndex != nil || hint.contains("enter to view") }
    /// The prompt sends to the main conversation: the main row is viewed, or no agent is listed.
    public var showsMain: Bool { viewedIndex.map { rows[$0].isMain } ?? true }

    /// What a key press in the panel changes; the row labels also change with every tick of their timers.
    struct Focus: Hashable {
        var selected: Int?
        var viewed: Int?
        var hint: String
        var title: String?
    }

    var focus: Focus { Focus(selected: selectedIndex, viewed: viewedIndex, hint: hint, title: viewedTitle) }

    /// Rows that may belong to the agent with `description`, started as `agentType`, in the order to try them.
    /// A waiting row shows the type, the activity (`waiting on 1 shell · `), then the description, possibly cut short
    /// with `…` at the edge of the pane; a working row shows the type and a summary of the current work instead of the
    /// description. The row whose label names the description comes alone; without one, every other row of the type
    /// comes, and only `shows(agent:)` after opening a row tells which one belongs to the agent.
    /// Throws `ClaudeError.agentPanel` when several labels name the description.
    public func candidates(forAgent description: String, type agentType: String?) throws -> [Int] {
        let typed = rows.indices.filter { index in
            !rows[index].isMain && (agentType.map { rows[index].label.hasPrefix($0) } ?? true)
        }
        var named = typed.filter { rows[$0].label.contains(description) }
        if named.isEmpty {
            named = typed.filter { index in
                Self.cutDescription(rows[index].label, type: agentType).map { description.hasPrefix($0) } ?? false
            }
        }
        if named.count > 1 { throw ClaudeError.agentPanel("Several running agents are named \(description).") }
        return named.isEmpty ? typed : named
    }

    /// The prompt shows the transcript of the agent with `description`: the title in the top border of the prompt box
    /// names it, possibly cut short with `…`.
    public func shows(agent description: String) -> Bool {
        guard let viewedTitle else { return false }
        if viewedTitle == description { return true }
        guard viewedTitle.hasSuffix("…") else { return false }
        let start = viewedTitle.dropLast().trimmingCharacters(in: .whitespaces)
        return !start.isEmpty && description.hasPrefix(start)
    }

    /// Last part of a row cut short with `…`; nil when the row is not cut or too little of it remains to match.
    private static func cutDescription(_ label: String, type agentType: String?) -> String? {
        guard let cut = label.firstIndex(of: "…") else { return nil }
        let text = label[..<cut].dropFirst(agentType?.count ?? 0)
        let last = text.components(separatedBy: " · ").last?.trimmingCharacters(in: .whitespaces) ?? ""
        return last.count >= 8 ? last : nil
    }
}
