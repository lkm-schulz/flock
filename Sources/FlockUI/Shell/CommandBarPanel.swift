import HerdrKit
import KeymapKit
import ShellKit
import SwiftUI

/// The command bar of a window while open: a floating glass panel at the top of the window, centered over the target
/// split as far as the window allows, over a faint scrim that leaves the target split clear. The panel and the clear
/// band follow the target when focus moves to another split. A click on the scrim closes the bar. Keys reach the bar
/// through the window key monitor (`WindowModel.commandBarKey`).
struct CommandBarOverlay: View {
    let model: WindowModel

    var body: some View {
        GeometryReader { proxy in
            let band = targetBand(in: proxy)
            ZStack(alignment: .top) {
                if let bar = model.commandBar {
                    CommandBarScrim(band: band)
                        .fill(Color.black.opacity(0.08), style: FillStyle(eoFill: true))
                        .ignoresSafeArea()
                        .contentShape(.rect)
                        .onTapGesture { model.closeCommandBar() }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    CommandBarPanel(model: model, bar: bar, context: model.commandBarContext)
                        // A command that opens the bar again gets a new panel, whose field takes the keyboard.
                        .id(bar.id)
                        .padding(.top, 56)
                        .padding(.horizontal, Self.margin)
                        .offset(x: panelOffset(band: band, in: proxy))
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .commandBarReveal,
                            removal: .commandBarReveal.animation(.easeIn(duration: 0.12))
                        ))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.12), value: model.commandBar?.target)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.36, bounce: 0.24), value: model.commandBar != nil)
    }

    private static let margin: CGFloat = 16

    /// Horizontal extent of the target split in the overlay; nil before the split reports its frame.
    private func targetBand(in proxy: GeometryProxy) -> ClosedRange<CGFloat>? {
        guard let target = model.commandBar?.target, let frame = model.splitFrames[target] else { return nil }
        let origin = proxy.frame(in: .global).minX
        return (frame.minX - origin) ... (frame.maxX - origin)
    }

    /// Shift of the centered panel onto the middle of the target split, clamped so the panel stays inside the window.
    /// `windowLeft` is the leading window edge in overlay coordinates, for an overlay starting right of it.
    private func panelOffset(band: ClosedRange<CGFloat>?, in proxy: GeometryProxy) -> CGFloat {
        guard let band else { return 0 }
        let width = proxy.size.width
        let windowLeft = -max(0, proxy.frame(in: .global).minX)
        let half = min(CommandBarPanel.width, width - 2 * Self.margin) / 2 + Self.margin
        guard width - windowLeft > 2 * half else { return 0 }
        let center = min(max((band.lowerBound + band.upperBound) / 2, windowLeft + half), width - half)
        return center - width / 2
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
}

/// The whole rect with a full-height hole at `band`; filled even-odd, the hole stays clear.
private struct CommandBarScrim: Shape {
    var band: ClosedRange<CGFloat>?

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(band?.lowerBound ?? 0, band?.upperBound ?? 0) }
        set { band = band == nil ? nil : newValue.first ... max(newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        if let band {
            path.addRect(CGRect(x: band.lowerBound, y: rect.minY, width: band.upperBound - band.lowerBound, height: rect.height))
        }
        return path
    }
}

/// Reveal of the command bar, after Spotlight: the panel grows from the top edge out of a blur.
private struct CommandBarRevealModifier: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(hidden ? 0.9 : 1, anchor: .top)
            .blur(radius: hidden ? 12 : 0)
            .opacity(hidden ? 0 : 1)
    }
}

private extension AnyTransition {
    static var commandBarReveal: AnyTransition {
        .modifier(active: CommandBarRevealModifier(hidden: true), identity: CommandBarRevealModifier(hidden: false))
    }
}

/// Search field with the scope token, sectioned rows and key hints.
struct CommandBarPanel: View {
    let model: WindowModel
    let bar: CommandBar
    let context: CommandBarContext
    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true
    @FocusState private var fieldFocused: Bool
    @State private var querySelection: TextSelection?
    @State private var contentHeight: CGFloat = 0
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 560
    static let listHeight: CGFloat = 380
    static let searchRowHeight: CGFloat = 28

    var body: some View {
        let request = bar.messageRequest(in: context)
        let sections = bar.sections(in: context)
        let selection = bar.selection(in: context)
        let scope = bar.activeScope(in: context).flatMap(context.navigator.snapshot.workspace)
        VStack(spacing: 0) {
            searchRow(scope: scope)
            // The field appears first, then the results unfold below it.
            VStack(spacing: 0) {
                if !sections.isEmpty {
                    Divider()
                    list(sections, selection: selection, scope: scope)
                }
                if let error = bar.messageError {
                    Text("Couldn’t search messages: \(error)").font(.callout).padding(8)
                } else if bar.messagesOnly && sections.isEmpty {
                    if request == nil {
                        Text("Search indexed messages in current and archived chats").foregroundStyle(.secondary).padding(8)
                    } else if bar.searched == request {
                        Text("No matches in indexed messages").foregroundStyle(.secondary).padding(8)
                    } else {
                        InlineProgress("Searching…").padding(8)
                    }
                } else if bar.mode == .commands && sections.isEmpty {
                    Text("No matching commands").foregroundStyle(.secondary).padding(8)
                }
                Divider()
                footer(scoped: scope != nil)
            }
            .frame(height: expanded ? nil : 0, alignment: .top)
            .clipped()
            .opacity(expanded ? 1 : 0)
        }
        .frame(maxWidth: Self.width)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .defaultFocus($fieldFocused, true)
        .task(id: request) {
            if let request { await model.searchMessages(request) }
        }
        .task {
            // Focus set during the first update does not reach the field before it is in the window.
            await Task.yield()
            fieldFocused = true
            if reduceMotion {
                expanded = true
                return
            }
            try? await Task.sleep(for: .milliseconds(90))
            withAnimation(.spring(duration: 0.34, bounce: 0.1)) { expanded = true }
        }
    }

    private func searchRow(scope: Workspace?) -> some View {
        let base = bar.home.flatMap { model.sessions?.workspaceDirectory($0) }
        let query = bar.isWorkspacePath(in: context) && bar.wantsSuggestions ? bar.query : nil
        return HStack(spacing: 8) {
            Image(systemName: bar.mode == .commands ? "chevron.right" : "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            if let scope {
                Label(scope.label, systemImage: "square.stack.3d.up")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.18), in: .capsule)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Scope: \(scope.label)")
                    .transition(.scale(0.8, anchor: .leading).combined(with: .opacity))
            }
            TextField(
                bar.mode == .commands ? "Run a command" : bar.messagesOnly ? "Search messages" : scope != nil ? "Search in workspace" : context.isFlock ? "Search sessions, workspaces, messages" : "Search panes, tabs, workspaces",
                text: Binding { bar.matches?.preview ?? bar.query } set: { model.setCommandBarQuery($0) },
                selection: $querySelection
            )
            .textFieldStyle(.plain)
            .font(.title3)
            .focused($fieldFocused)
            .task(id: [query, base]) {
                if let query { await model.suggestDirectories(for: query, base: base) }
            }
            .onChange(of: bar.matches) { _, matches in
                let text = matches?.preview ?? bar.query
                let start = text.index(text.startIndex, offsetBy: bar.query.count)
                querySelection = TextSelection(range: start ..< text.endIndex)
            }
            if context.isFlock || bar.mode == .commands {
                Button(bar.mode == .quickOpen ? "Messages" : "Quick Open") {
                    if bar.mode == .quickOpen { model.showMessages() } else { model.showQuickOpen() }
                    fieldFocused = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(modeButtonHelp)
            }
        }
        // A fixed height and centered icon keep the row still when the scope token appears or goes.
        .frame(height: Self.searchRowHeight)
        .animation(.smooth(duration: 0.2), value: scope?.id)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var modeButtonHelp: String {
        switch bar.mode {
        case .quickOpen: "Search current and archived chats"
        case .messages: "Back to Quick Open (esc)"
        case .commands: "Back to Quick Open (⌫)"
        }
    }

    /// A heading or row of the list, in one flat `ForEach`. With one `ForEach` per section, rows that moved to another
    /// section (Recent to Commands) stopped updating in the lazy stack and kept a stale highlight
    /// (`ChatHarness palette-highlight-probe`).
    private enum ListRow: Hashable {
        case heading(CommandBarSection.Kind, String)
        case item(CommandBarSection.Kind, CommandBarItem)
    }

    private func list(_ sections: [CommandBarSection], selection: CommandBarItem?, scope: Workspace?) -> some View {
        let rows = sections.flatMap { section in
            (title(of: section.kind, scope: scope).map { [ListRow.heading(section.kind, $0)] } ?? [])
                + section.items.map { ListRow.item(section.kind, $0) }
        }
        let content = LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(rows, id: \.self) { entry in
                switch entry {
                case let .heading(_, title):
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                case let .item(_, item):
                    row(item, selected: item == selection)
                }
            }
        }
        .padding(6)
        // The list is as tall as its rows up to `listHeight`, then scrolls; a bare ScrollView takes the full height.
        return ScrollViewReader { proxy in
            ScrollView {
                content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(contentHeight, Self.listHeight))
            .onChange(of: selection) { _, item in
                guard let entry = rows.first(where: { if case let .item(_, other) = $0 { other == item } else { false } }) else { return }
                proxy.scrollTo(entry)
            }
        }
    }

    private func title(of kind: CommandBarSection.Kind, scope: Workspace?) -> String? {
        switch kind {
        case .messages: "Messages"
        case .attention: "Needs Attention"
        case .recent, .recentCommands: "Recent"
        case .commands: "Commands"
        case .unavailableCommands: "Unavailable"
        case .panes:
            if context.isFlock { scope.map { "Sessions in \($0.label)" } ?? "Sessions" }
            else { scope.map { "Panes in \($0.label)" } ?? "Panes" }
        case .workspaces: "Workspaces"
        // The scoped create row needs no heading; the token names the workspace.
        case .create: scope == nil && !bar.isWorkspacePath(in: context) ? "Create" : nil
        }
    }

    @ViewBuilder
    private func row(_ item: CommandBarItem, selected: Bool) -> some View {
        HStack(spacing: 8) {
            rowContent(item)
            Spacer(minLength: 8)
            if selected {
                Text(hint(for: item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                trailing(item)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(minHeight: 36)
        .background {
            if selected { RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.2)) }
        }
        .contentShape(.rect)
        .onTapGesture {
            model.pickCommandBarItem(item, inNewSplit: NSEvent.modifierFlags.contains(.command))
        }
        .onHover { inside in if inside { model.selectCommandBarItem(item) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder
    private func rowContent(_ item: CommandBarItem) -> some View {
        let snapshot = context.navigator.snapshot
        switch item {
        case .allMessages:
            icon("magnifyingglass")
            Text("See all message results")
        case let .message(id):
            if let hit = bar.hits.first(where: { $0.sessionID == id }) {
                icon(hit.archived ? "archivebox" : "bubble.left")
                VStack(alignment: .leading, spacing: 1) {
                    Text(hit.title).fontWeight(.medium).lineLimit(1)
                    Text(excerpt(hit)).lineLimit(2)
                    Text(detail(hit)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        case let .pane(id):
            if let pane = snapshot.pane(id) {
                let activity = context.activities[id] ?? .unknown
                ActivityIcon(activity: activity, showsHelp: false)
                PaneRowText(pane: pane, agent: snapshot.agent(in: id), subtitle: place(of: pane), activity: activity)
            }
        case let .workspace(id):
            let tabs = snapshot.tabs(in: id)
            let panes = tabs.reduce(0) { $0 + snapshot.panes(in: $1.id).count }
            icon("square.stack.3d.up")
            VStack(alignment: .leading, spacing: 1) {
                Text(snapshot.workspace(id)?.label ?? id.rawValue).lineLimit(1)
                Text("\(tabs.count) \(tabs.count == 1 ? "tab" : "tabs") · \(panes) \(panes == 1 ? "pane" : "panes")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case let .command(command):
            Text("\(Text("\(command.group):").foregroundStyle(.secondary)) \(command.title)")
                .lineLimit(1)
                .opacity(command.unavailable == nil ? 1 : 0.5)
        case let .newTab(id):
            icon("plus.square.on.square")
            Text("New Tab in \(Text(snapshot.workspace(id)?.label ?? id.rawValue).fontWeight(.semibold))")
        case let .newWorkspace(label):
            icon("rectangle.stack.badge.plus")
            if let path = model.workspaceDirectory(for: bar) {
                Text("New Workspace: \(Text(path).fontWeight(.semibold).foregroundStyle(.primary))")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if context.isFlock {
                Text("New Workspace…")
            } else if let label, !label.isEmpty {
                Text("New Workspace \(Text("“\(label)”").fontWeight(.semibold))")
            } else {
                Text("New Workspace")
            }
        }
    }

    private func excerpt(_ hit: MessageHit) -> AttributedString {
        var text = AttributedString(hit.excerpt)
        if !hit.needle.isEmpty, let range = text.range(of: hit.needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            text[range].backgroundColor = Color.accentColor.opacity(0.2)
            text[range].font = .body.bold()
        }
        return text
    }

    private func detail(_ hit: MessageHit) -> String {
        var fields = [hit.workspace, hit.provider]
        if hit.archived { fields.append("Archived") }
        if let date = hit.date { fields.append(date.formatted(date: .abbreviated, time: .omitted)) }
        if hit.count > 1 { fields.append("\(hit.count) matches") }
        return fields.joined(separator: " · ")
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).foregroundStyle(.secondary).frame(width: 18)
    }

    /// "workspace › tab" for the subtitle of a pane row.
    private func place(of pane: Pane) -> String {
        let snapshot = context.navigator.snapshot
        let workspace = snapshot.workspace(pane.workspaceID)?.label ?? pane.workspaceID.rawValue
        let tab = snapshot.tab(pane.tabID)?.label ?? pane.tabID.rawValue
        return "\(workspace) › \(tab)"
    }

    @ViewBuilder
    private func trailing(_ item: CommandBarItem) -> some View {
        switch item {
        case let .pane(id):
            let occupancy = PaneOccupancy(layout: model.arrangement, others: services.windows.layouts(excluding: model))
            PaneRowPlace(presence: occupancy.presence(of: id), slot: occupancy.slot(of: id))
        case .newTab, .newWorkspace:
            let command: ShellCommand = if case .newTab = item { .newTab } else { .newWorkspace }
            let bindings = services.shellBindings(prefixEnabled: prefixEnabled)
            if let key = bindings.menuKeyEquivalent(for: command) {
                Text(key.description).font(.caption).foregroundStyle(.tertiary)
            }
        case .allMessages:
            if let key = services.shellBindings(prefixEnabled: prefixEnabled).menuKeyEquivalent(for: .searchMessages) {
                Text(key.description).font(.caption).foregroundStyle(.tertiary)
            }
        case let .command(command):
            if let detail = command.unavailable ?? command.keys { Text(detail).font(.caption).foregroundStyle(.tertiary) }
        case .workspace, .message:
            EmptyView()
        }
    }

    private func hint(for item: CommandBarItem) -> String {
        switch item {
        case .allMessages: "↩ Search"
        case let .command(command): command.unavailable ?? command.keys ?? "↩ Run"
        case .message, .pane, .workspace: bar.opensNewSplit ? "↩ Show · ⌘↩ Split" : "↩ Show"
        case .newTab, .newWorkspace: context.isFlock ? "↩ Open" : "↩ Create"
        }
    }

    private func footer(scoped: Bool) -> some View {
        HStack(spacing: 14) {
            if bar.isWorkspacePath(in: context) {
                keyHint("⇥", "Cycle")
                keyHint("→", "Accept")
                keyHint("↩", "Open")
            } else if bar.mode == .commands {
                keyHint("↑↓", "Select")
                keyHint("↩", "Run")
                keyHint("⌫", "Quick Open")
            } else {
                keyHint("↑↓", "Select")
                keyHint("↩", "Show")
                if bar.opensNewSplit { keyHint("⌘↩", "Open in Split") }
                if scoped { keyHint("⌫", "Remove Scope") } else { keyHint("⇥", "Scope to Workspace") }
                if bar.mode == .quickOpen { keyHint(">", "Commands") }
            }
            Spacer()
            if bar.messagesOnly {
                keyHint("esc", "Quick Open")
            } else if bar.matches != nil {
                keyHint("esc", "Dismiss")
            } else {
                keyHint("esc", bar.purpose == .fillNewSplit ? "Close Split" : "Close")
            }
        }
        .font(.caption)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func keyHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key).fontWeight(.semibold).foregroundStyle(.secondary)
            Text(label).foregroundStyle(.tertiary)
        }
    }
}
