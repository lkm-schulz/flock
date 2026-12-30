import Foundation

/// What a collapsed sidebar leaves on screen. Setting `collapsedSidebar`; raw values are stored (`rail` predates the
/// dock).
public enum CollapsedSidebar: String, Sendable, CaseIterable {
    /// Status strip of pane marks per split; a pane change and the pointer open a dock of pane rows over the split.
    case dock = "rail"
    /// Nothing; the sidebar returns only through the sidebar toggle.
    case hidden
}

/// Sidebar of a window: the split-view column, a status strip and dock per split, or nothing.
public enum SidebarMode: Equatable, Sendable {
    case expanded
    case dock
    case hidden

    /// Mode of a sidebar restored as collapsed or not, under the `CollapsedSidebar` setting.
    public init(collapsed: Bool, preference: CollapsedSidebar) {
        self = !collapsed ? .expanded : preference == .dock ? .dock : .hidden
    }

    public var isCollapsed: Bool { self != .expanded }

    /// After the sidebar toggle (toolbar button, menu, key binding): expanded collapses per setting, collapsed expands.
    public func toggled(_ preference: CollapsedSidebar) -> SidebarMode {
        isCollapsed ? .expanded : SidebarMode(collapsed: true, preference: preference)
    }

    /// After a change of the setting: a collapsed sidebar takes the new collapsed form, an expanded one stays.
    public func adopting(_ preference: CollapsedSidebar) -> SidebarMode {
        SidebarMode(collapsed: isCollapsed, preference: preference)
    }

    /// After the split view asked to show (`hidesColumn` false) or hide its sidebar column, e.g. through its toolbar
    /// button or a drag to zero width. Strip and dock live outside the column, so showing the column always expands and
    /// hiding an expanded sidebar collapses it under the setting.
    public func columnRequested(hidesColumn: Bool, preference: CollapsedSidebar) -> SidebarMode {
        guard hidesColumn else { return .expanded }
        return isCollapsed ? self : toggled(preference)
    }
}

/// When the dock of one split opens over the split: a floating panel with pane and workspace names.
///
/// Events carry the current time in seconds of a monotonic clock. After every event the caller schedules `advance`
/// for `deadline`; nothing changes between events and deadlines.
///
/// | Event | Effect |
/// | --- | --- |
/// | Pane of the split changed | Open; closes `hold` after the event unless the pointer is over strip or dock |
/// | Pointer enters strip or dock | Open after `delay` (at once when already open); stays open while the pointer is inside |
/// | Pointer leaves strip or dock | A pending opening ends; an open dock closes after `grace` |
/// | Pane chosen in the dock | Stays open while the pointer is inside, then closes `grace` after it left; closes at once without the pointer |
/// | Sidebar expanded or hidden | Closed at once |
public struct SidebarReveal: Equatable, Sendable {
    public struct Timing: Equatable, Sendable {
        /// Time the dock stays open after the last pane change, pointer elsewhere.
        public var hold: TimeInterval
        /// Time the dock stays open after the pointer left it.
        public var grace: TimeInterval
        /// Rest time of the pointer on the strip before the dock opens; a pointer passing over the strip on its way
        /// to the content leaves the dock closed. A pointer crossing the 12pt strip at ordinary speed stays on the
        /// strip well under 0.1 s, and a longer delay makes the opening feel slow.
        public var delay: TimeInterval

        public init(hold: TimeInterval = 1.5, grace: TimeInterval = 0.4, delay: TimeInterval = 0.1) {
            self.hold = hold
            self.grace = grace
            self.delay = delay
        }
    }

    public let timing: Timing
    public private(set) var isShown = false
    /// Time of the next change (opening after the hover delay, closing); nil while nothing is scheduled.
    public private(set) var deadline: TimeInterval?
    private var isPointerInside = false
    // Retain the displayed scope during the closing animation. The next opening sets a new scope.
    package private(set) var workspaceOnly = false

    public init(timing: Timing = Timing()) {
        self.timing = timing
    }

    /// The split shows another pane.
    public mutating func navigated(at now: TimeInterval, hold: TimeInterval? = nil, workspaceOnly: Bool = false) {
        let duration = hold ?? timing.hold
        guard duration > 0 else { return }
        self.workspaceOnly = workspaceOnly && !isPointerInside
        isShown = true
        // The dock may open under a resting pointer that sends no enter event; the hold bounds that case.
        deadline = isPointerInside ? nil : now + duration
    }

    /// The pointer entered (`inside`) or left strip or dock.
    public mutating func dockHovered(_ inside: Bool, at now: TimeInterval) {
        isPointerInside = inside
        if inside { workspaceOnly = false }
        if isShown {
            deadline = inside ? nil : now + timing.grace
        } else {
            deadline = inside ? now + timing.delay : nil
        }
    }

    /// The user chose a pane in the dock: under the pointer the dock stays open, so a quick switch can continue,
    /// and closes `grace` after the pointer left; a pane chosen without the pointer (accessibility action) closes
    /// the dock at once.
    public mutating func chosePane(at now: TimeInterval) {
        if isPointerInside {
            deadline = nil
        } else {
            dismiss()
        }
    }

    /// Closes the dock at once and forgets the pointer: after a pane was chosen, the dock opens again only after
    /// the pointer left and entered strip or dock.
    public mutating func dismiss() {
        isShown = false
        isPointerInside = false
        deadline = nil
    }

    /// Opens or closes the dock when `now` reached `deadline`.
    public mutating func advance(to now: TimeInterval) {
        guard let deadline, now >= deadline else { return }
        if isShown {
            dismiss()
        } else {
            isShown = true
            self.deadline = nil
        }
    }
}

/// Docks of the splits of one window, each a `SidebarReveal`; at most one dock is open. A dock that opens closes
/// the open dock of another split at once.
public struct SplitReveals: Equatable, Sendable {
    public let timing: SidebarReveal.Timing
    private var reveals: [UUID: SidebarReveal] = [:]

    public init(timing: SidebarReveal.Timing = SidebarReveal.Timing()) {
        self.timing = timing
    }

    public func isShown(_ split: UUID) -> Bool { reveals[split]?.isShown ?? false }

    /// Earliest deadline over all splits; nil while nothing is scheduled.
    public var deadline: TimeInterval? { reveals.values.compactMap(\.deadline).min() }

    /// Split `split` shows another pane.
    public mutating func navigated(_ split: UUID, at now: TimeInterval, hold: TimeInterval? = nil, workspaceOnly: Bool = false) {
        update(split) { $0.navigated(at: now, hold: hold, workspaceOnly: workspaceOnly) }
    }

    package func workspaceOnly(_ split: UUID) -> Bool { reveals[split]?.workspaceOnly ?? false }

    /// The pointer entered (`inside`) or left strip or dock of split `split`.
    public mutating func dockHovered(_ split: UUID, _ inside: Bool, at now: TimeInterval) {
        update(split) { $0.dockHovered(inside, at: now) }
    }

    /// The user chose a pane in the dock of split `split`.
    public mutating func chosePane(in split: UUID, at now: TimeInterval) {
        update(split) { $0.chosePane(at: now) }
    }

    /// Closes every dock at once.
    public mutating func dismiss() {
        reveals = [:]
    }

    /// Opens or closes every dock whose deadline `now` reached.
    public mutating func advance(to now: TimeInterval) {
        for split in reveals.keys { update(split) { $0.advance(to: now) } }
    }

    /// Forgets splits outside `splits` (closed splits).
    public mutating func retain(_ splits: Set<UUID>) {
        reveals = reveals.filter { splits.contains($0.key) }
    }

    private mutating func update(_ split: UUID, _ event: (inout SidebarReveal) -> Void) {
        var reveal = reveals[split] ?? SidebarReveal(timing: timing)
        let wasShown = reveal.isShown
        event(&reveal)
        reveals[split] = reveal
        guard reveal.isShown, !wasShown else { return }
        for other in reveals.keys where other != split && reveals[other]?.isShown == true {
            reveals[other]?.dismiss()
        }
    }
}
