import AgentKit
import ShellKit
import PerfKit
import StatuslineKit
import SwiftUI

/// Session status as one line of small items under the prompt bar, in the order and style of the app
/// status line layout. Model, effort, permission mode and context items are borderless menus, which agent key bindings
/// also open (`chatMenuAnchor`).
struct StatusBar: View {
    // Reserve one callout line with button padding while session controls load.
    private static let minimumRowHeight: CGFloat = 17

    let status: SessionStatus
    let layout: StatuslineLayout
    let perform: (ChatControls.Action) -> Void
    /// Shows control items as plain text without menus, for a chat mirroring a pane another split controls.
    let readOnly: Bool
    let canCompact: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.isShownInWindow) private var isShown
    private var workSchedule = WorkSchedulePreference()
    @State private var widths = MeasuredWidths()

    init(status: SessionStatus, layout: StatuslineLayout, perform: @escaping (ChatControls.Action) -> Void = { _ in },
         readOnly: Bool = false, canCompact: Bool = true) {
        self.status = status
        self.layout = layout
        self.perform = perform
        self.readOnly = readOnly
        self.canCompact = canCompact
    }

    var body: some View {
        let _ = Perf.event("StatusBar.body", .views)
        TimelineView(StatusSchedule(status: status, layout: layout, paused: !isShown)) { context in
            let items = StatusFormat.items(status, layout: layout, now: context.date, schedule: workSchedule.schedule)
            // Narrow splits drop items from the end into a trailing overflow menu; controls stay. The row is picked from
            // item widths measured once each, not by `ViewThatFits`, which laid out every candidate row (quadratic in the
            // item count) on every status change, clock tick and width change.
            let rows = StatusFormat.rows(items)
            let gap = layout.separator.glyph == nil ? spacing : 2 * spacing + widths.separator
            let shown = StatusFormat.fittingRow(
                rows, itemWidths: widths.items, gap: gap, overflow: spacing + widths.overflow, available: widths.available
            )
            row(rows[shown])
                .frame(maxWidth: .infinity, minHeight: Self.minimumRowHeight, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.available = $0 }
                .background(alignment: .leading) { measurement(items) }
        }
        // System font at a fixed size: the theme fonts style the conversation, not the controls around it.
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private var spacing: CGFloat { layout.separator.glyph == nil ? 10 : 4 }

    private func row(_ row: StatusFormat.Row) -> some View {
        HStack(spacing: spacing) {
            ForEach(Array(row.shown.enumerated()), id: \.element.id) { index, item in
                if index > 0, let glyph = layout.separator.glyph {
                    Text(glyph).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                self.item(item)
            }
            if !row.dropped.isEmpty {
                StatusOverflowButton(items: row.dropped, level: row.droppedLevel)
            }
        }
    }

    private func item(_ item: StatusFormat.Item) -> some View {
        content(item)
            .foregroundStyle(color(item.level))
            .monospacedDigit()
            .help(item.help)
            // Even the controls alone can exceed the space left by the agent and shell menus.
            .lineLimit(1)
    }

    /// Hidden copies of every item, the separator and the overflow button, each reporting its width to `widths`.
    private func measurement(_ items: [StatusFormat.Item]) -> some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                self.item(item).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.items[item.id] = $0 }
            }
            if let glyph = layout.separator.glyph {
                Text(glyph).fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.separator = $0 }
            }
            StatusOverflowButton(items: [], level: .normal)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.overflow = $0 }
        }
        .fixedSize()
        .hidden()
        .accessibilityHidden(true)
        // Hidden copies open no menus for agent key bindings; the shown row does.
        .environment(\.chatMenuRequests, nil)
    }

    @ViewBuilder private func content(_ item: StatusFormat.Item) -> some View {
        if !item.controls.isEmpty, !readOnly {
            Menu { menuItems(item.controls) } label: { label(item) }
                .menuStyle(.button)
                .buttonStyle(HoverButtonStyle())
                .menuIndicator(.hidden)
                .chatMenuAnchor(.model, enabled: offers(.model, in: item)) { menuItems(.model) }
                .chatMenuAnchor(.effort, enabled: offers(.effort, in: item)) { menuItems(.effort) }
                .chatMenuAnchor(.mode, enabled: offers(.mode, in: item)) { menuItems(.mode) }
        } else if !item.paces.isEmpty {
            UsageStatusItem(paces: item.paces, text: item.text, symbol: item.symbol)
        } else if let link = item.link {
            Button { openURL(link) } label: { label(item) }
                .buttonStyle(HoverButtonStyle())
        } else {
            label(item)
                .fixedSize(horizontal: item.isTimer, vertical: false)
                .padding(.horizontal, HoverButtonStyle.inset)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder private func label(_ item: StatusFormat.Item) -> some View {
        if let symbol = item.symbol {
            Label(item.text, systemImage: symbol).labelStyle(StatusLabelStyle())
        } else {
            Text(item.text)
        }
    }

    /// One section per control; a joined item such as `Opus 5.5 (high)` offers model and effort.
    @ViewBuilder private func menuItems(_ controls: [StatusFormat.Control]) -> some View {
        ForEach(controls, id: \.self) { control in
            switch control {
            case let .setting(id):
                if let setting = status.setting(id), setting.isEditable {
                    Section(setting.label) { ChatControls.settingItems(setting, perform: perform) }
                }
            case .conversation: Section("Conversation") { ChatControls.conversationItems(canCompact: canCompact, perform: perform) }
            }
        }
    }

    /// The item offers the setting a key binding opens as `menu`.
    private func offers(_ menu: ChatMenu, in item: StatusFormat.Item) -> Bool {
        let id = ChatControls.setting(of: menu)
        return item.controls.contains(.setting(id)) && status.setting(id)?.isEditable == true
    }

    private func menuItems(_ menu: ChatMenu) -> [NSMenuItem] {
        guard let setting = status.setting(ChatControls.setting(of: menu)) else { return [] }
        var items = ChatControls.settingMenuItems(setting, perform: perform)
        if menu == .model, let fast = status.setting(.fastMode), fast.isEditable {
            let title = NSMenuItem.sectionHeader(title: fast.label)
            items += [.separator(), title] + ChatControls.settingMenuItems(fast, perform: perform)
        }
        return items
    }

    private func color(_ level: StatuslineLevel) -> AnyShapeStyle { level.style }
}

/// Widths in points that pick the status row (`StatusFormat.fittingRow`).
private struct MeasuredWidths: Equatable {
    /// Width per status item id, measured at its ideal size.
    var items: [UUID: CGFloat] = [:]
    var separator: CGFloat = 0
    var overflow: CGFloat = 0
    /// Width offered to the status bar.
    var available = CGFloat.infinity
}

/// Trailing "…" button of a reduced status row, colored by the most urgent dropped item; a click opens
/// `StatusOverflowCard` with the dropped items.
struct StatusOverflowButton: View {
    let items: [StatusFormat.Item]
    let level: StatuslineLevel
    @State private var showsCard = false

    var body: some View {
        Button { showsCard.toggle() } label: {
            // The symbol alone is only a few points tall; the hidden text gives the button the height of the line.
            ZStack {
                Text(verbatim: " ").hidden()
                Image(systemName: "ellipsis")
            }
        }
            .buttonStyle(HoverButtonStyle())
            .foregroundStyle(level.style)
            .help("More")
            .accessibilityLabel("More")
            .fixedSize()
            .popover(isPresented: $showsCard, arrowEdge: .top) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    StatusOverflowCard(items: items, now: context.date)
                }
                // The popover inherits the foreground style of the button (orange or red at a warning level); the card
                // starts from the label colors instead, as `UsageCard` does.
                .foregroundStyle(Color(nsColor: .labelColor), Color(nsColor: .secondaryLabelColor),
                                 Color(nsColor: .tertiaryLabelColor))
            }
    }
}

/// Dropped status items in layout order: one row per item in label color, or orange or red at a warning or critical
/// level; a link opens on click; usage windows show as `UsageCard` sections.
struct StatusOverflowCard: View {
    let items: [StatusFormat.Item]
    let now: Date
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let plain = items.filter { $0.paces.isEmpty || !$0.text.isEmpty }
            if !plain.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(plain) { row($0) }
                }
                .font(.callout.monospacedDigit())
                .padding(16)
            }
            ForEach(items.filter { !$0.paces.isEmpty }) { item in
                if !plain.isEmpty { Divider() }
                UsageCard(paces: item.paces, now: now)
            }
        }
        .frame(minWidth: 220, alignment: .leading)
    }

    @ViewBuilder private func row(_ item: StatusFormat.Item) -> some View {
        let label = Group {
            if let symbol = item.symbol { Label(item.text, systemImage: symbol) } else { Text(item.text) }
        }
        if let link = item.link {
            Button { openURL(link) } label: { label }
                .buttonStyle(.link)
                .help(item.help)
        } else {
            label
                .foregroundStyle(item.level == .normal ? AnyShapeStyle(Color(nsColor: .labelColor)) : item.level.style)
                .help(item.help)
        }
    }
}

/// Borderless button whose only affordance is a faint fill on hover and press; every status item keeps the same inset,
/// so hovering does not shift the line.
package struct HoverButtonStyle: ButtonStyle {
    package static let inset: CGFloat = 4

    package init() {}

    package func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, HoverButtonStyle.inset)
                .padding(.vertical, 1)
                .background(
                    .quaternary.opacity(configuration.isPressed ? 1 : hovering ? 0.6 : 0),
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// Icon and title where the title alone sets the height: symbols differ in height (`hand.raised` vs
/// `pencil.and.list.clipboard`), and cycling the permission mode must not resize the bar.
private struct StatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: 16, height: 0).overlay { configuration.icon.fixedSize() }
            configuration.title
        }
    }
}

/// Redraws the status line once a minute for minute-resolution values (usage pace, durations) and additionally at each
/// countdown change, so a line without a running seconds countdown does not lay out every second.
private struct StatusSchedule: TimelineSchedule {
    let status: SessionStatus
    let layout: StatuslineLayout
    /// A paused schedule yields only its start date and asks for no further updates.
    var paused = false

    func entries(from startDate: Date, mode: Mode) -> some Sequence<Date> {
        sequence(state: (next: startDate, minute: startDate, done: false)) { state -> Date? in
            if state.done { return nil }
            state.done = paused
            let date = state.next
            if date >= state.minute { state.minute = date.addingTimeInterval(60) }
            state.next = min(state.minute, layout.nextCountdownChange(for: status, after: date) ?? state.minute)
            return date
        }
    }
}
