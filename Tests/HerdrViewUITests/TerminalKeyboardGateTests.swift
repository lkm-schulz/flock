import AppKit
@testable import HerdrViewUI
import TerminalKit
import Testing

/// Typed bytes reach the pane of a terminal mirror only while its split has keyboard focus.
@MainActor @Suite struct TerminalKeyboardGateTests {
    private func typeCtrlC(focused: Bool?) -> [TerminalInput] {
        let container = TerminalMirrorContainer()
        var received: [TerminalInput] = []
        container.onInput = { received.append($0) }
        if let focused { container.acceptsKeyboard = { focused } }
        container.terminal.send([0x03])
        return received
    }

    @Test func focusedSplitPassesTypedBytes() {
        let received = typeCtrlC(focused: true)
        #expect(received.count == 1)
        if case let .bytes(data) = received.first { #expect(data == Data([0x03])) } else { Issue.record("no bytes") }
    }

    @Test func splitWithoutFocusDropsTypedBytes() {
        #expect(typeCtrlC(focused: false).isEmpty)
    }

    @Test func unregisteredTerminalDropsTypedBytes() {
        #expect(typeCtrlC(focused: nil).isEmpty)
    }
}
