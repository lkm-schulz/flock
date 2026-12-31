import AgentKit
import AppKit
import HerdrKit
import PerfKit
import ShellKit
import SwiftUI
import ThemeKit

/// Content of one split column, hosted by the shell host per split. Unfocused splits are dimmed, as in Ghostty.
/// A custom theme colors the split (background and accent); the System theme and the sidebar keep system colors.
struct SplitPane: View {
    let model: WindowModel
    let split: UUID
    @AppStorage(PreferenceKey.unfocusedSplitDim) private var unfocusedDim = UnfocusedSplitDim.standard
    @Environment(AppServices.self) private var services
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = Perf.event("SplitPane.body", .views)
        // Reads splits without weights (`arrangement`), so a divider drag re-renders no column body.
        let arrangement = model.arrangement
        // The host drops the column of a closed split after the model changed.
        if let split = arrangement.splits.first(where: { $0.id == split }) {
            let count = arrangement.visibleSplits.count
            SplitColumn(model: model, split: split, dim: count > 1 && split.id != arrangement.focused ? unfocusedDim : 0)
                .tint(palette.map { Color($0.accent) })
        }
    }

    /// The custom palette for the current color scheme; nil for the System theme.
    private var palette: ThemePalette? {
        let theme = services.theme
        return theme.usesSystemColors ? nil : theme.palette(dark: colorScheme == .dark)
    }
}

/// Notice above the terminal of a presented dialog; a row of its own, so the terminal shrinks and no dialog row is
/// covered.
private struct DialogNoticeStrip: View {
    let notice: String
    /// Product name of the agent whose dialog the terminal shows.
    let agentName: String
    let backToChat: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Label(notice, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Back to Chat", systemImage: "bubble.left.and.text.bubble.right", action: backToChat)
                .buttonStyle(.glass)
                .help("Use when the \(agentName) dialog closed")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// Opaque band over the top safe area (the window toolbar over a split) while the window is inactive: the split
/// background at full opacity under the inactive titlebar material, the look of the active toolbar band without its blur.
/// The hard top scroll edge effect redraws in rectangles in inactive windows; the band covers it until the window is
/// active again (docs/design-rationale.md). Reads `appearsActive` itself, so window activation re-renders no column body.
private struct InactiveToolbarBand: View {
    let color: Color
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        if !appearsActive {
            GeometryReader { proxy in
                color
                    .overlay { InactiveTitlebarMaterial() }
                    .overlay(alignment: .bottom) { Divider() }
                    .frame(height: proxy.safeAreaInsets.top)
                    .offset(y: -proxy.safeAreaInsets.top)
            }
            .allowsHitTesting(false)
        }
    }
}

/// Titlebar material in its inactive state, which draws a flat fill without blur.
private struct InactiveTitlebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .titlebar
        view.blendingMode = .withinWindow
        view.state = .inactive
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct SplitColumn: View {
    let model: WindowModel
    let split: Split
    /// Opacity of the background overlay; 0 for no dimming.
    let dim: Double
    @Environment(AppServices.self) private var services
    @Environment(\.colorScheme) private var colorScheme

    // Computed here, not passed in: a `Color` built per update never compares equal, so a passed one re-ran this body
    // on every width change of the split.
    private var palette: ThemePalette? {
        services.theme.usesSystemColors ? nil : services.theme.palette(dark: colorScheme == .dark)
    }

    /// Product name of the agent in the pane, for copy about its terminal dialog.
    private var dialogAgentName: String {
        split.pane.flatMap(services.integration(for:))?.displayName ?? "agent"
    }

    /// Background of the strip column beside a terminal; the split content paints the rest (`splitBackground()`).
    private var background: Color? { services.theme.splitBackground(dark: colorScheme == .dark) }

    /// `background` at full opacity; the window background with system colors.
    private var opaqueBackground: Color {
        services.theme.usesSystemColors
            ? Color(nsColor: .windowBackgroundColor) : Color(services.theme.palette(dark: colorScheme == .dark).background)
    }

    var body: some View {
        let _ = Perf.event("SplitColumn.body", .views)
        let docked = model.sidebar == .dock
        // The strip floats over the side margin of a chat (`ChatView.sideMargin`, wider than the strip) and over the
        // centered empty state; only terminal columns would sit under it.
        let insets = docked && split.showsTerminal(in: services.session.snapshot, agents: services.agentSupport)
        VStack(spacing: 0) {
            if split.mode == .terminal, let notice = model.dialogs.notice(split.id) {
                DialogNoticeStrip(notice: notice, agentName: dialogAgentName) { model.dialogs.returnToChat(split.id) }
            }
            content
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The terminal mirror cannot extend past its frame, so the split background fills the strip column
            // behind it.
            .safeAreaPadding(.leading, insets ? SplitDock.inset : 0)
            .background(alignment: .leading) {
                if insets, let background {
                    background.frame(width: SplitDock.inset).ignoresSafeArea(edges: [.top, .bottom, .leading])
                }
            }
            // A column never paints over its neighbours, whatever minimum width its content asks for. The mask spans
            // the safe area, so content still reaches under the toolbar for the top scroll edge effect.
            .mask { Rectangle().ignoresSafeArea() }
            .overlay(alignment: .top) { InactiveToolbarBand(color: opaqueBackground) }
        .overlay {
            if dim > 0 {
                Rectangle().fill(palette.map { AnyShapeStyle(Color($0.background)) } ?? AnyShapeStyle(.background))
                    .opacity(dim).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if split.mode == .terminal, model.dialogs.isPresenting(split.id), model.dialogs.notice(split.id) == nil {
                Button("Back to Chat", systemImage: "bubble.left.and.text.bubble.right") {
                    model.dialogs.returnToChat(split.id)
                }
                .buttonStyle(.glass)
                .help("Use when the \(dialogAgentName) dialog closed")
                .padding(12)
            }
        }
        .overlay(alignment: .topLeading) {
            if docked { SplitDock(model: model, split: split) }
        }
        .contentShape(.rect)
        // The window focuses the split on mouse down (`WindowModel.focusSplit(at:windowNumber:)`), which also covers drags;
        // the tap covers activations without a mouse event, such as VoiceOver.
        .simultaneousGesture(TapGesture().onEnded {
            model.tappedSplit(split.id)
        })
        .environment(\.paneInteraction, PaneInteraction(model: model, split: split.id))
        .environment(\.terminalDialogs, model.sessions == nil ? TerminalDialogOpener(model: model, split: split.id) : nil)
    }

    private func registrar(_ pane: PaneID, chat: Bool) -> KeyViewRegistrar {
        KeyViewRegistrar(model: model, split: split.id, content: SplitContent(pane: pane, chat: chat))
    }

    private func finishDraft(_ workspace: WorkspaceID) -> (@MainActor (PaneID?) -> Void)? {
        guard split.draftWorkspace != nil else { return nil }
        return { [weak model] session in model?.layout.finishDraft(workspace, session: session) }
    }

    /// Whether content without a registered key view takes the keyboard.
    private var takesKeyboard: Bool { split.id == model.arrangement.focused && model.commandBar == nil }

    @ViewBuilder private var content: some View {
        if let pane = split.pane, services.session.snapshot.pane(pane) != nil {
            if let blocked = model.sessions?.launchBlocked(pane, focused: takesKeyboard) {
                blocked.id(pane).splitPlaceholder()
            } else if !split.showsTerminal(in: services.session.snapshot, agents: services.agentSupport) {
                CachedChatHost(pane: pane, views: model.chatViews.views(of: split.id)) { pane in
                    let location = TranscriptNavigation.Location(split: split.id, pane: pane)
                    ChatView(pane: pane, readOnly: !model.arrangement.controls(split.id), selection: Binding {
                        model.transcripts.selection(at: location)
                    } set: {
                        model.transcripts.select($0, at: location)
                    })
                    .environment(\.chatFind, model.sessions == nil ? nil : model.chatSearch(at: location))
                    .environment(\.keyViewRegistrar, registrar(pane, chat: true))
                }
                // SwiftUI safe areas end at the hosting view of the chat, which takes the toolbar inset from AppKit
                // (`safeAreaInsets`) instead; reaching under the toolbar lets the transcript scroll under it.
                .ignoresSafeArea()
            } else if let sessions = model.sessions {
                sessions.terminal(pane, control: model.arrangement.controls(split.id), attended: model.isAttended)
                    .environment(\.keyViewRegistrar, registrar(pane, chat: false))
                    .id(pane)
            } else {
                // Herdr sends no event for layout resizes; load current geometry when the terminal appears.
                TerminalPaneView(pane: pane, controlsPane: model.arrangement.controls(split.id), attended: model.isAttended)
                    .environment(\.keyViewRegistrar, registrar(pane, chat: false))
                    .id(pane)
                    .task(id: pane) { await services.session.refresh() }
            }
        } else if let workspace = split.launcherWorkspace, let sessions = model.sessions {
            sessions.landing(workspace, shortcuts: takesKeyboard,
                             selectWorkspace: { destination in
                                 model.collapsedWorkspaces.remove(destination)
                                 sessions.beginDraft(destination, useWorkspaceDirectory: false)
                                 model.layout.switchDraft(in: split.id, to: destination)
                             }, finish: finishDraft(workspace))
                .id(workspace)
                .id(split.draftWorkspace != nil)
                .splitPlaceholder()
        } else {
            ContentUnavailableView {
                Label("No Pane", systemImage: "sidebar.squares.left")
            } description: {
                Text("Choose a pane in the sidebar to show it here.")
            }
            .splitPlaceholder()
        }
    }
}

/// Content of a split: the chat or the terminal of a pane. Each content has its own key view.
struct SplitContent: Hashable {
    let pane: PaneID
    let chat: Bool
}

/// Registers the view that takes the keyboard when the enclosing split gets focus. Equatable by window, split and
/// content, so the environment value changes only when one of them does.
@MainActor
struct KeyViewRegistrar: Equatable {
    let model: WindowModel
    let split: UUID
    let content: SplitContent

    func register(_ view: any SplitKeyView) { model.registerKeyView(view, for: split, content: content) }
    func registerChat(_ target: ChatKeyTarget) { model.registerChatTarget(target, for: split, content: content) }
    /// Whether the split has visible focus and shows this content.
    func hasKeyboardFocus() -> Bool { model.hasKeyboardFocus(split, content: content) }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.split == rhs.split && lhs.content == rhs.content
    }
}

/// View that takes the keyboard in a split (terminal, chat prompt). Calls `joinedWindow` each time the view enters a
/// window, also when SwiftUI moves the view to a new host, since the keyboard can only move to a view inside the window.
@MainActor
protocol SplitKeyView: NSView {
    var joinedWindow: (@MainActor () -> Void)? { get set }
}

/// Reports that the user typed, sent or clicked a control in the pane of a split, which marks the pane seen
/// (`SeenDwell`). Scrolling and reading are no interaction.
@MainActor struct PaneInteraction: Equatable {
    let model: WindowModel
    let split: UUID

    func callAsFunction() { model.paneInteracted(in: split) }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.split == rhs.split }
}

/// Shows a terminal dialog of the agent in a pane in the terminal of the enclosing split (`TerminalDialogPresenter`).
@MainActor struct TerminalDialogOpener: Equatable {
    let model: WindowModel
    let split: UUID

    func callAsFunction(_ dialog: TerminalDialog, pane: PaneID) { model.dialogs.present(dialog, pane: pane, in: split) }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.split == rhs.split }
}

extension EnvironmentValues {
    @Entry var keyViewRegistrar: KeyViewRegistrar?
    @Entry var paneInteraction: PaneInteraction?
    @Entry var terminalDialogs: TerminalDialogOpener?
}

/// Mouse down changes focus before SwiftUI delivers the tap. Only a tap in the previously focused chat skips the delay.
struct SplitTap {
    private let focused: Split

    init(_ layout: SplitLayout) {
        focused = layout.focusedSplit
    }

    func interacts(with split: Split) -> Bool {
        focused.id == split.id && focused.pane == split.pane
    }
}
