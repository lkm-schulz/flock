import AppKit
import ShellKit

/// What the window toolbar shows: its items (`WindowToolbarLayout`), the title of each split, the mode of each split
/// with a mode picker, and the splits whose pane can open in the terminal.
struct WindowToolbarState: Equatable {
    var slots: [WindowToolbarSlot] = []
    var titles: [UUID: SplitTitleContent] = [:]
    var modes: [UUID: SplitMode] = [:]
    var sessionTerminalHelp: String?
    var terminalEnabled: Set<UUID> = []
}

/// Content and actions behind the split items of the window toolbar.
@MainActor
protocol WindowToolbarActions: AnyObject {
    /// Focuses split `split`; a click on its title.
    func focus(_ split: UUID)
    func editTitle(_ split: UUID, from anchor: SessionTitleAnchor)
    func setMode(_ mode: SplitMode, of split: UUID)
    func openInTerminal(_ split: UUID)
    func closeSplit(_ split: UUID)
    /// Opens the command bar over split `split` and focuses the split (`WindowModel.toggleCommandBar(on:)`).
    func quickSwitch(_ split: UUID)
    func newSplit()
}

/// AppKit toolbar of one window.
///
/// Contract: `install` makes the toolbar the toolbar of `window` and hides the window title. `apply` changes the
/// toolbar to show exactly `state.slots` in order, keeping items whose slot stays, so the sidebar button and unchanged
/// titles never move. Separators track the dividers of the split view the toolbar was made with.
@MainActor
protocol WindowToolbar: AnyObject {
    func install(in window: NSWindow)
    func apply(_ state: WindowToolbarState)
    /// Popover anchor of split `split`; nil while the window does not show it.
    func titleAnchor(of split: UUID) -> SessionTitleAnchor?
}

/// `WindowToolbar` as an `NSToolbar` delegate: system sidebar button and tracking separators, split titles as AppKit
/// views (`SplitTitleView`), segmented mode pickers and buttons.
@MainActor
final class SplitToolbar: NSObject, WindowToolbar, NSToolbarDelegate {
    private let toolbar: NSToolbar
    private let splitView: NSSplitView
    private weak var sidebarTarget: AnyObject?
    private weak var actions: WindowToolbarActions?
    private var state = WindowToolbarState()
    private var titleViews: [UUID: SplitTitleView] = [:]

    init(splitView: NSSplitView, sidebarTarget: AnyObject, actions: WindowToolbarActions) {
        // Toolbars sharing an identifier share their items across windows; each window shows its own splits.
        toolbar = NSToolbar(identifier: "window-\(UUID().uuidString)")
        self.splitView = splitView
        self.sidebarTarget = sidebarTarget
        self.actions = actions
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
    }

    func install(in window: NSWindow) {
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        if window.toolbar !== toolbar { window.toolbar = toolbar }
    }

    func apply(_ state: WindowToolbarState) {
        guard state != self.state else { return }
        self.state = state
        let current = toolbar.items.map(\.itemIdentifier)
        let wanted = state.slots.map(\.toolbarIdentifier)
        let difference = wanted.difference(from: current)
        for case let .remove(offset, _, _) in difference.removals.reversed() { toolbar.removeItem(at: offset) }
        for case let .insert(offset, identifier, _) in difference.insertions {
            toolbar.insertItem(withItemIdentifier: identifier, at: offset)
        }
        titleViews = titleViews.filter { state.titles[$0.key] != nil }
        for item in toolbar.items { update(item) }
    }

    func titleAnchor(of split: UUID) -> SessionTitleAnchor? {
        guard let view = titleViews[split], view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return nil }
        view.layoutSubtreeIfNeeded()
        return view.popoverAnchor
    }

    private func update(_ item: NSToolbarItem) {
        switch WindowToolbarSlot(identifier: item.itemIdentifier.rawValue) {
        case let .title(split):
            titleViews[split]?.content = state.titles[split] ?? SplitTitleContent()
        case let .modePicker(split):
            (item as? NSToolbarItemGroup)?.selectedIndex = state.modes[split] == .terminal ? 1 : 0
        case let .openInTerminal(split):
            item.isEnabled = state.terminalEnabled.contains(split)
            if let help = state.sessionTerminalHelp {
                item.toolTip = item.isEnabled ? help : "Select a session"
            }
        default: break
        }
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        state.slots.map(\.toolbarIdentifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarWillAddItem(_ notification: Notification) {
        guard let item = notification.userInfo?["item"] as? NSToolbarItem, item.itemIdentifier == .toggleSidebar else { return }
        item.target = sidebarTarget
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        guard let slot = WindowToolbarSlot(identifier: identifier.rawValue) else { return nil }
        let item: NSToolbarItem
        switch slot {
        case .toggleSidebar, .sidebarSeparator, .flexibleSpace:
            return nil
        case let .splitSeparator(divider):
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: splitView, dividerIndex: divider)
        case let .title(split):
            item = NSToolbarItem(itemIdentifier: identifier)
            let view = SplitTitleView { [weak self] in
                self?.actions?.focus(split)
                if let anchor = self?.titleAnchor(of: split) { self?.actions?.editTitle(split, from: anchor) }
            }
            titleViews[split] = view
            item.view = view
            item.isBordered = false
            item.visibilityPriority = .high
        case .modePicker:
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                images: [Self.symbol("bubble.left.and.text.bubble.right", "Chat"), Self.symbol("apple.terminal", "Terminal")],
                selectionMode: .selectOne, labels: ["Chat", "Terminal"], target: self, action: #selector(pickMode(_:))
            )
            group.label = "View"
            group.toolTip = "Show the pane as chat or terminal"
            item = group
        case .openInTerminal:
            let symbol = state.sessionTerminalHelp == nil ? "arrow.up.forward.app" : "terminal"
            item = button(identifier, "Open in Terminal", symbol: symbol, help: "Open the pane in your terminal")
        case .closeSplit:
            item = button(identifier, "Close Split", symbol: "xmark", help: "Close this split")
        case .quickSwitch:
            item = button(
                identifier, "Switch to Pane", symbol: "magnifyingglass", help: "Find a pane, tab or workspace for this split"
            )
        case .newSplit:
            item = button(identifier, "New Split", symbol: "rectangle.split.2x1", help: "Show another pane beside this one")
        }
        update(item)
        return item
    }

    private func button(_ identifier: NSToolbarItem.Identifier, _ label: String, symbol: String, help: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = Self.symbol(symbol, label)
        item.label = label
        item.toolTip = help
        item.target = self
        item.action = #selector(press(_:))
        item.autovalidates = false
        return item
    }

    private static func symbol(_ name: String, _ description: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
    }

    @objc private func press(_ sender: NSToolbarItem) {
        switch WindowToolbarSlot(identifier: sender.itemIdentifier.rawValue) {
        case let .openInTerminal(split): actions?.openInTerminal(split)
        case let .closeSplit(split): actions?.closeSplit(split)
        case let .quickSwitch(split): actions?.quickSwitch(split)
        case .newSplit: actions?.newSplit()
        default: break
        }
    }

    @objc private func pickMode(_ sender: NSToolbarItemGroup) {
        guard case let .modePicker(split) = WindowToolbarSlot(identifier: sender.itemIdentifier.rawValue) else { return }
        actions?.setMode(sender.selectedIndex == 1 ? .terminal : .chat, of: split)
    }
}

extension WindowToolbarSlot {
    var toolbarIdentifier: NSToolbarItem.Identifier {
        switch self {
        case .toggleSidebar: .toggleSidebar
        case .sidebarSeparator: .sidebarTrackingSeparator
        case .flexibleSpace: .flexibleSpace
        default: NSToolbarItem.Identifier(identifier)
        }
    }
}
