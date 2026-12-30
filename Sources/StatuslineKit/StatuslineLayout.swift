import AgentKit
import Foundation

/// Mark between runs of the status line.
public enum StatuslineSeparator: String, Sendable, Hashable, Codable, CaseIterable {
    /// Gap only.
    case space
    case dot
    case bar
    case slash

    /// Character drawn between runs; nil for a gap only.
    public var glyph: String? {
        switch self {
        case .space: nil
        case .dot: "\u{00B7}"
        case .bar: "|"
        case .slash: "/"
        }
    }
}

/// One entry of the status line layout.
/// `id` identifies the entry while the app runs (list editing); it is not stored and takes no part in equality.
public struct StatuslineItem: Sendable, Hashable, Identifiable, Codable {
    public let id: UUID
    public var widget: StatuslineWidget
    public var isEnabled: Bool
    public var showsIcon: Bool
    /// Renders right after the previous enabled item, without separator, as one run: `Opus 5.5`, ` (`, `high`, `)`
    /// read `Opus 5.5 (high)`.
    public var joinsPrevious: Bool
    /// Literal text of a `text` item; empty for other widgets.
    public var text: String

    public init(
        _ widget: StatuslineWidget, isEnabled: Bool = true, showsIcon: Bool = false, joinsPrevious: Bool = false,
        text: String = "", id: UUID = UUID()
    ) {
        self.id = id
        self.widget = widget
        self.isEnabled = isEnabled
        self.showsIcon = showsIcon
        self.joinsPrevious = joinsPrevious
        self.text = widget == .text ? text : ""
    }

    /// Literal text item.
    public static func text(_ text: String, joinsPrevious: Bool = true) -> StatuslineItem {
        StatuslineItem(.text, joinsPrevious: joinsPrevious, text: text)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.widget == rhs.widget && lhs.isEnabled == rhs.isEnabled && lhs.showsIcon == rhs.showsIcon
            && lhs.joinsPrevious == rhs.joinsPrevious && lhs.text == rhs.text
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(widget)
        hasher.combine(isEnabled)
        hasher.combine(showsIcon)
        hasher.combine(joinsPrevious)
        hasher.combine(text)
    }

    private enum CodingKeys: String, CodingKey {
        case widget, enabled, icon, joined, text
    }

    /// Absent flags decode as enabled, no icon, not joined.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .widget)
        guard let widget = StatuslineWidget(rawValue: name) else {
            throw DecodingError.dataCorruptedError(
                forKey: .widget, in: container, debugDescription: "unknown widget \"\(name)\""
            )
        }
        self.init(
            widget, isEnabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
            showsIcon: try container.decodeIfPresent(Bool.self, forKey: .icon) ?? false,
            joinsPrevious: try container.decodeIfPresent(Bool.self, forKey: .joined) ?? false,
            text: try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(widget, forKey: .widget)
        try container.encode(isEnabled, forKey: .enabled)
        try container.encode(showsIcon, forKey: .icon)
        try container.encode(joinsPrevious, forKey: .joined)
        if widget == .text { try container.encode(text, forKey: .text) }
    }
}

/// Consecutive enabled items of a layout shown as one piece of text.
public struct StatuslineRun: Sendable, Hashable {
    /// Items that contributed text, in layout order.
    public var items: [StatuslineItem]
    /// Their text joined without gaps, trimmed.
    public var text: String
}

/// The status line the app shows: items in order, each enabled or not, and the separator between runs.
///
/// Invariant after decoding or `normalized()`: every widget of `StatuslineWidget.catalog` appears at least once, so
/// Settings lists every widget; widgets missing from a stored file are appended disabled. Decoding first replaces the
/// default layout from before the `usage` widget with the current default (`migrated()`).
public struct StatuslineLayout: Sendable, Hashable, Codable {
    public var items: [StatuslineItem]
    public var separator: StatuslineSeparator

    public init(items: [StatuslineItem], separator: StatuslineSeparator = .dot) {
        self.items = items
        self.separator = separator
    }

    public static let `default` = StatuslineLayout(items: [
        StatuslineItem(.model),
        StatuslineItem(.effort, showsIcon: true),
        StatuslineItem(.permissionMode, showsIcon: true),
        StatuslineItem(.contextTokens),
        StatuslineItem(.cacheTimer, showsIcon: true),
        StatuslineItem(.usage),
        StatuslineItem(.contextUsed, isEnabled: false, showsIcon: true),
        StatuslineItem(.gitBranch, showsIcon: true),
        StatuslineItem(.gitStatus, isEnabled: false, joinsPrevious: true),
        StatuslineItem(.sessionDuration, showsIcon: true),
        StatuslineItem(.cost, isEnabled: false),
        StatuslineItem(.fiveHourUsage, isEnabled: false),
        StatuslineItem(.sevenDayUsage, isEnabled: false),
    ], separator: .bar).normalized()

    /// Items of the default layout before the `usage` widget existed, which showed the two usage numbers instead.
    static let legacyDefaultItems: [StatuslineItem] = [
        StatuslineItem(.model),
        StatuslineItem(.effort, showsIcon: true),
        StatuslineItem(.permissionMode, showsIcon: true),
        StatuslineItem(.contextUsed, showsIcon: true),
        StatuslineItem(.gitBranch, showsIcon: true),
        StatuslineItem(.gitStatus, joinsPrevious: true),
        StatuslineItem(.cacheTimer, showsIcon: true),
        StatuslineItem(.sessionDuration, showsIcon: true),
        StatuslineItem(.cost),
        StatuslineItem(.fiveHourUsage),
        StatuslineItem(.sevenDayUsage),
    ]

    /// The default layout, keeping `separator`, when the layout is the default from before the `usage` widget: no
    /// `usage` item, no text item, enabled items exactly `legacyDefaultItems`. Any other layout unchanged, so a
    /// customized layout keeps its items and gets `usage` appended disabled by `normalized()`.
    func migrated() -> StatuslineLayout {
        let widgets = Set(items.map(\.widget))
        guard !widgets.contains(.usage), !widgets.contains(.text),
              items.filter(\.isEnabled) == Self.legacyDefaultItems
        else { return self }
        var layout = Self.default
        layout.separator = separator
        return layout
    }

    /// The layout with every catalog widget it lacks appended, disabled.
    public func normalized() -> StatuslineLayout {
        let present = Set(items.map(\.widget))
        var layout = self
        layout.items += StatuslineWidget.catalog.filter { !present.contains($0) }.map { StatuslineItem($0, isEnabled: false) }
        return layout
    }

    private enum CodingKeys: String, CodingKey {
        case separator, items
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            items: try container.decode([StatuslineItem].self, forKey: .items),
            separator: try container.decodeIfPresent(StatuslineSeparator.self, forKey: .separator) ?? .dot
        )
        self = migrated().normalized()
    }

    /// Runs of the enabled items for `status` at `now`. A run starts at each item that does not join the previous
    /// one; widgets without value drop out, control widgets of a setting the agent has show their placeholder instead,
    /// and a run whose widgets all dropped out drops with its literal text, so text around a missing value does not
    /// stand alone.
    public func runs(for status: SessionStatus, now: Date = Date()) -> [StatuslineRun] {
        var groups: [[StatuslineItem]] = []
        for item in items where item.isEnabled {
            if item.joinsPrevious, !groups.isEmpty { groups[groups.count - 1].append(item) } else { groups.append([item]) }
        }
        return groups.compactMap { group in
            var parts: [(item: StatuslineItem, text: String)] = []
            for item in group {
                let text = item.widget == .text ? item.text : item.widget.value(in: status, now: now) ?? item.widget.placeholder(in: status)
                if let text, !text.isEmpty { parts.append((item, text)) }
            }
            let textOnly = group.allSatisfy { $0.widget == .text }
            guard textOnly || parts.contains(where: { $0.item.widget != .text }) else { return nil }
            let text = parts.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : StatuslineRun(items: parts.map(\.item), text: text)
        }
    }

    /// First instant after `now` at which a countdown of an enabled item changes text or level (cache timer, limit
    /// resets); nil when no countdown runs. Other time-dependent values (usage pace, durations) change at most once a
    /// minute.
    public func nextCountdownChange(for status: SessionStatus, after now: Date) -> Date? {
        items.lazy.filter(\.isEnabled)
            .compactMap { $0.widget.countdownDeadline(in: status) }
            .compactMap { StatuslineFormat.nextCountdownChange(to: $0, after: now) }
            .min()
    }

    /// The whole line as plain text, runs joined by the separator.
    public func text(for status: SessionStatus, now: Date = Date()) -> String {
        runs(for: status, now: now).map(\.text).joined(separator: separator.glyph.map { " \($0) " } ?? "  ")
    }
}
