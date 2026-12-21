import AppKit
import HerdrKit
import ShellKit

/// Open windows of the app and the `herdrview://` links waiting for them.
///
/// A link is queued until at least one window has restored its layout, then placed by `LinkRouter`: the window
/// showing the target, a replaceable window, or a new window. A new window claims its layout by the token it was
/// opened with, so a window restoring at the same time cannot take the layout. The window a link lands in becomes key.
@MainActor @Observable
final class WindowDirectory {
    /// Observed, so views listing the layouts of other windows update when a window registers.
    private var entries: [Entry] = []
    @ObservationIgnored private var inbox: [(url: URL, receiver: UUID?)] = []
    @ObservationIgnored private var newWindows: [UUID: NewWindow] = [:]
    /// Windows Relaunch saved, waiting for the first window of this launch.
    @ObservationIgnored private var pendingRelaunch: [RelaunchWindow] = []
    @ObservationIgnored private var draining: Task<Void, Never>?
    /// Pane a reveal asked for before any window existed.
    @ObservationIgnored private var pendingReveal: PaneID?
    /// Opens a new main window with the given token; set by every window, any one of them works.
    @ObservationIgnored var openWindow: ((UUID) -> Void)?

    private struct Entry {
        weak var model: WindowModel?
    }

    /// Content of a window opened with a token: the layout of a link, or a window Relaunch saved with its sidebar.
    struct NewWindow {
        let layout: SplitLayout
        let saved: RelaunchWindow?
    }

    /// Restored windows, front to back.
    private var models: [WindowModel] {
        entries.compactMap(\.model).sorted { ($0.window?.orderedIndex ?? .max) < ($1.window?.orderedIndex ?? .max) }
    }

    /// Panes the user sees: those in the visible splits of the key window while the app is active.
    var watchedPanes: Set<PaneID> {
        Set(entries.compactMap(\.model).filter(\.isAttended).flatMap { $0.arrangement.visibleSplits.compactMap(\.pane) })
    }

    /// Shows `pane` in the focused split of the key window (else the front window) and makes that window key; with no
    /// window open, opens one showing `pane`. A reveal before any window exists waits for the first window.
    func reveal(_ pane: PaneID) {
        if let model = models.first(where: { $0.window?.isKeyWindow == true }) ?? models.first {
            model.show(pane)
            model.makeKey()
        } else if let openWindow {
            open(NewWindow(layout: SplitLayout(pane: pane), saved: nil), with: openWindow)
        } else {
            pendingReveal = pane
        }
    }

    /// Layouts of the restored windows other than `model`, without column widths (`WindowModel.arrangement`).
    func layouts(excluding model: WindowModel) -> [SplitLayout] {
        entries.compactMap(\.model).filter { $0 !== model }.map(\.arrangement)
    }

    /// The open windows, front to back, as Relaunch saves them.
    var relaunchWindows: [RelaunchWindow] {
        models.map { RelaunchWindow(layout: $0.layout, sidebarCollapsed: $0.sidebar.isCollapsed, sidebarWidth: $0.sidebarWidth) }
    }

    /// Reopens windows Relaunch saved, once a window of this launch registered: into the replaceable windows, the rest
    /// into new windows (`RelaunchWindows.place`). Before queued links, so links land in the reopened windows.
    func reopen(_ saved: [RelaunchWindow]) {
        pendingRelaunch += saved
        scheduleDrain()
    }

    /// Adds a window whose layout is restored; queued links may now land.
    func register(_ model: WindowModel) {
        entries.removeAll { $0.model == nil || $0.model === model }
        entries.append(Entry(model: model))
        scheduleDrain()
    }

    /// Queues `url`, received by the window with id `receiver` (nil before the receiving window has a model).
    func receive(_ url: URL, from receiver: UUID?) {
        inbox.append((url, receiver))
        scheduleDrain()
    }

    /// What a link or Relaunch asked the window opened with `token` to show.
    func takeNewWindow(for token: UUID) -> NewWindow? { newWindows.removeValue(forKey: token) }

    private func open(_ window: NewWindow, with openWindow: (UUID) -> Void) {
        let token = UUID()
        newWindows[token] = window
        openWindow(token)
    }

    /// Drains on the next main actor turn, so windows restoring in the same pass register first.
    private func scheduleDrain() {
        guard draining == nil else { return }
        draining = Task { @MainActor in
            await Task.yield()
            draining = nil
            drain()
        }
    }

    private func drain() {
        if !pendingRelaunch.isEmpty, !models.isEmpty, let openWindow {
            let saved = pendingRelaunch
            pendingRelaunch = []
            let windows = models
            for placement in RelaunchWindows.place(saved, replaceable: windows.filter(\.isReplaceable).map(\.id)) {
                switch placement {
                case let .adopt(window, id): windows.first { $0.id == id }?.adopt(window)
                case let .newWindow(window): open(NewWindow(layout: window.layout, saved: window), with: openWindow)
                }
            }
        }
        if let pane = pendingReveal, !models.isEmpty {
            pendingReveal = nil
            reveal(pane)
        }
        while !inbox.isEmpty, let fallback = models.first {
            let (url, receiverID) = inbox.removeFirst()
            let receiver = models.first { $0.id == receiverID } ?? fallback
            place(url, receiver: receiver)
        }
    }

    private func place(_ url: URL, receiver: WindowModel) {
        receiver.commandError = nil
        let link: AppURL
        do { link = try AppURL(url, flock: receiver.sessions != nil) } catch {
            receiver.commandError = "Cannot open link: \(error.localizedDescription)"
            return
        }
        guard receiver.checkExists(link.panes) else { return }
        let windows = models
        let placement = LinkRouter.place(
            link, windows: windows.map { LinkWindow(id: $0.id, layout: $0.layout, replaceable: $0.isReplaceable) },
            receiver: receiver.id
        )
        if receiver.sessions != nil, url.host == "session", case let .open(pane) = link,
           !windows.contains(where: { $0.layout.splits.contains { $0.pane == pane } }) {
            receiver.show(pane, target: .splitShowingPane)
            receiver.makeKey()
            return
        }
        func model(_ id: UUID) -> WindowModel? { windows.first { $0.id == id } }
        switch placement {
        case let .draft(workspace, id, split):
            let window = id.flatMap(model) ?? receiver
            guard window.sessions?.workspaceDirectory(workspace) != nil else {
                receiver.commandError = "Couldn't open workspace: workspace unavailable"
                return
            }
            if let split { window.layout.focus(split) }
            window.newTab(in: workspace, useWorkspaceDirectory: true)
            window.makeKey()
        case let .settings(tab):
            if let tab { UserDefaults.standard.set(tab.rawValue, forKey: PreferenceKey.settingsTab) }
            receiver.openSettings()
        case let .reveal(pane, id):
            // A link names a pane, not a split: the window shows the split already showing it.
            model(id)?.show(pane, target: .splitShowingPane)
            model(id)?.makeKey()
        case let .launch(pane, id, split):
            guard let window = model(id) else { return }
            window.layout.focus(split)
            window.show(pane, target: .focusedSplit)
            window.makeKey()
        case let .focus(id):
            model(id)?.makeKey()
        case let .adopt(layout, id):
            model(id)?.adopt(layout)
            model(id)?.makeKey()
        case let .newWindow(layout):
            if let openWindow { open(NewWindow(layout: layout, saved: nil), with: openWindow) }
        }
    }
}

extension AppURL {
    /// Panes the link names.
    var panes: [PaneID] {
        switch self {
        case let .open(pane), let .launch(pane, _): [pane]
        case let .split(columns): columns.map(\.pane)
        case .settings, .workspace: []
        }
    }
}
