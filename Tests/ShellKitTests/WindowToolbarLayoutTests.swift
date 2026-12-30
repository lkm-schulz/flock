import Foundation
import ShellKit
import Testing

@Suite struct WindowToolbarLayoutTests {
    private let left = UUID(), middle = UUID(), right = UUID()

    @Test func loneSplitHasHeaderWithoutCloseButton() {
        let slots = WindowToolbarLayout.slots(for: [.init(split: left, hasModes: true)])
        #expect(slots == [
            .toggleSidebar, .sidebarSeparator, .title(split: left), .flexibleSpace, .modePicker(split: left),
            .openInTerminal(split: left), .quickSwitch(split: left), .newSplit,
        ])
    }

    @Test func sectionsFollowSplitsWithSeparatorPerDivider() {
        let slots = WindowToolbarLayout.slots(for: [
            .init(split: left, hasModes: true), .init(split: middle, hasModes: false), .init(split: right, hasModes: true),
        ])
        #expect(slots == [
            .toggleSidebar, .sidebarSeparator,
            .title(split: left), .flexibleSpace, .modePicker(split: left), .openInTerminal(split: left),
            .quickSwitch(split: left), .closeSplit(split: left),
            .splitSeparator(divider: 0),
            .title(split: middle), .flexibleSpace, .openInTerminal(split: middle), .quickSwitch(split: middle),
            .closeSplit(split: middle),
            .splitSeparator(divider: 1),
            .title(split: right), .flexibleSpace, .modePicker(split: right), .openInTerminal(split: right),
            .quickSwitch(split: right), .closeSplit(split: right), .newSplit,
        ])
    }

    @Test func identifiersRoundTrip() {
        let slots: [WindowToolbarSlot] = [
            .toggleSidebar, .sidebarSeparator, .title(split: left), .flexibleSpace, .modePicker(split: left),
            .openInTerminal(split: left), .quickSwitch(split: left), .closeSplit(split: left), .newSplit,
            .splitSeparator(divider: 3),
        ]
        for slot in slots {
            #expect(WindowToolbarSlot(identifier: slot.identifier) == slot)
        }
        #expect(Set(slots.map(\.identifier)).count == slots.count)
        for invalid in ["", "split", "split.title.nope", "split.separator.-1", "split.other.\(left.uuidString)", "other.title.x"] {
            #expect(WindowToolbarSlot(identifier: invalid) == nil)
        }
    }
}
