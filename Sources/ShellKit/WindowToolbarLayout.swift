import Foundation

/// Item of the window toolbar (Mail style): the sidebar button and the sidebar tracking separator, then one section
/// per visible split, each headed by the title of the split and separated from the next by a separator tracking the
/// divider between the two splits.
public enum WindowToolbarSlot: Hashable, Sendable {
    case toggleSidebar
    /// Separator tracking the sidebar divider; the split sections start after it.
    case sidebarSeparator
    case title(split: UUID)
    case flexibleSpace
    /// Chat or terminal picker of a split showing a Claude pane.
    case modePicker(split: UUID)
    case openInTerminal(split: UUID)
    case closeSplit(split: UUID)
    /// Opens the command bar over the split.
    case quickSwitch(split: UUID)
    case newSplit
    /// Separator tracking divider `divider` of the split view holding the splits.
    case splitSeparator(divider: Int)

    /// Stable identifier of the slot, for toolbar item identifiers; `init?(identifier:)` reads it back.
    public var identifier: String {
        switch self {
        case .toggleSidebar: "toggleSidebar"
        case .sidebarSeparator: "sidebarSeparator"
        case let .title(split): "split.title.\(split.uuidString)"
        case .flexibleSpace: "flexibleSpace"
        case let .modePicker(split): "split.mode.\(split.uuidString)"
        case let .openInTerminal(split): "split.terminal.\(split.uuidString)"
        case let .closeSplit(split): "split.close.\(split.uuidString)"
        case let .quickSwitch(split): "split.switch.\(split.uuidString)"
        case .newSplit: "split.new"
        case let .splitSeparator(divider): "split.separator.\(divider)"
        }
    }

    public init?(identifier: String) {
        switch identifier {
        case "toggleSidebar": self = .toggleSidebar
        case "sidebarSeparator": self = .sidebarSeparator
        case "flexibleSpace": self = .flexibleSpace
        case "split.new": self = .newSplit
        default:
            let parts = identifier.split(separator: ".", maxSplits: 2).map(String.init)
            guard parts.count == 3, parts[0] == "split" else { return nil }
            if parts[1] == "separator" {
                guard let divider = Int(parts[2]), divider >= 0 else { return nil }
                self = .splitSeparator(divider: divider)
                return
            }
            guard let split = UUID(uuidString: parts[2]) else { return nil }
            switch parts[1] {
            case "title": self = .title(split: split)
            case "mode": self = .modePicker(split: split)
            case "terminal": self = .openInTerminal(split: split)
            case "switch": self = .quickSwitch(split: split)
            case "close": self = .closeSplit(split: split)
            default: return nil
            }
        }
    }
}

/// Items of the window toolbar for the visible splits of a window.
public enum WindowToolbarLayout {
    /// A visible split, left to right.
    public struct Section: Equatable, Sendable {
        public var split: UUID
        /// The split shows a Claude pane, which has a chat and a terminal view.
        public var hasModes: Bool

        public init(split: UUID, hasModes: Bool) {
            self.split = split
            self.hasModes = hasModes
        }
    }

    /// Toolbar items left to right. Each section holds the title, a flexible space, the mode picker (Claude panes),
    /// Open in Terminal, Switch to Pane (command bar over the split) and Close Split; a lone split has no Close Split,
    /// since closing it would close the window. New Split ends the rightmost section.
    public static func slots(for sections: [Section]) -> [WindowToolbarSlot] {
        var slots: [WindowToolbarSlot] = [.toggleSidebar, .sidebarSeparator]
        for (index, section) in sections.enumerated() {
            if index > 0 { slots.append(.splitSeparator(divider: index - 1)) }
            slots.append(.title(split: section.split))
            slots.append(.flexibleSpace)
            if section.hasModes { slots.append(.modePicker(split: section.split)) }
            slots.append(.openInTerminal(split: section.split))
            slots.append(.quickSwitch(split: section.split))
            if sections.count > 1 { slots.append(.closeSplit(split: section.split)) }
        }
        slots.append(.newSplit)
        return slots
    }
}
