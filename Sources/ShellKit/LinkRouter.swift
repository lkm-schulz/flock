import Foundation
import HerdrKit

/// Where a `herdrview://` link lands, given the windows the app shows.
///
/// Rules, in order:
/// - `settings` opens Settings.
/// - `open` reveals the pane in a window already showing the pane.
/// - `split` focuses a window already showing exactly the requested columns.
/// - Otherwise the link layout replaces the layout of a replaceable window, preferring the receiving window.
/// - Otherwise the link opens a new window.
///
/// A window is replaceable while its layout is empty or still the layout the app filled in automatically.
public enum LinkPlacement: Sendable, Hashable {
    case settings(SettingsTab?)
    case draft(WorkspaceID, window: UUID?, split: UUID?)
    /// Reveal `pane` in window `window` and make the window key.
    case reveal(PaneID, window: UUID)
    case launch(PaneID, window: UUID, split: UUID)
    /// Make window `window` key without changing the window layout.
    case focus(window: UUID)
    /// Replace the layout of window `window` with `layout` and make the window key.
    case adopt(SplitLayout, window: UUID)
    /// Open a new window showing `layout`, then make the new window key.
    case newWindow(SplitLayout)
}

/// One open window, as `LinkRouter` sees it.
public struct LinkWindow: Sendable, Hashable {
    public var id: UUID
    public var layout: SplitLayout
    /// True while the layout is empty or still the automatic first pane; a link may then replace the layout.
    public var replaceable: Bool

    public init(id: UUID, layout: SplitLayout, replaceable: Bool) {
        self.id = id
        self.layout = layout
        self.replaceable = replaceable
    }
}

public enum LinkRouter {
    /// Placement of `link` among `windows` (front to back). `receiver` is the window that received the link, if
    /// any; the receiver is preferred among replaceable windows.
    public static func place(_ link: AppURL, windows: [LinkWindow], receiver: UUID?) -> LinkPlacement {
        let layout: SplitLayout
        switch link {
        case let .settings(tab):
            return .settings(tab)
        case let .workspace(workspace, source):
            if let source {
                for window in windows {
                    if let split = window.layout.controllingSplit(of: source) {
                        return .draft(workspace, window: window.id, split: split.id)
                    }
                }
            }
            return .draft(workspace, window: receiver, split: nil)
        case let .launch(pane, source):
            if let owner = windows.first(where: { $0.layout.controllingSplit(of: pane) != nil }) {
                return .reveal(pane, window: owner.id)
            }
            for window in windows {
                if let split = window.layout.controllingSplit(of: source) {
                    return .launch(pane, window: window.id, split: split.id)
                }
            }
            if let receiver { return .reveal(pane, window: receiver) }
            layout = SplitLayout(pane: pane)
        case let .open(pane):
            if let owner = windows.first(where: { $0.layout.splits.contains { $0.pane == pane } }) {
                return .reveal(pane, window: owner.id)
            }
            layout = SplitLayout(pane: pane)
        case let .split(columns):
            let wanted = columns.map { AppURL.SplitRequest(pane: $0.pane, mode: $0.mode) }
            if let match = windows.first(where: { columnsOf($0.layout) == wanted }) {
                return .focus(window: match.id)
            }
            layout = SplitLayout(columns: columns.map { ($0.pane, $0.mode) })
        }
        let replaceable = windows.filter(\.replaceable)
        if let target = replaceable.first(where: { $0.id == receiver }) ?? replaceable.first {
            return .adopt(layout, window: target.id)
        }
        return .newWindow(layout)
    }

    private static func columnsOf(_ layout: SplitLayout) -> [AppURL.SplitRequest]? {
        var columns: [AppURL.SplitRequest] = []
        for split in layout.splits {
            guard let pane = split.pane else { return nil }
            columns.append(AppURL.SplitRequest(pane: pane, mode: split.mode))
        }
        return columns
    }
}
