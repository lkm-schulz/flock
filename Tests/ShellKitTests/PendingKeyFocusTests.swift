import HerdrKit
import KeymapKit
import ShellKit
import Testing

@Suite struct PendingKeyFocusTests {
    private let shown = PaneID(rawValue: "w1:p2")
    private let other = PaneID(rawValue: "w1:p1")

    /// Whether `move` with a ready key view gives `.take`; outside `#expect`, which cannot call a mutating method.
    private func take(
        _ focus: inout PendingKeyFocus, shown: PaneID?, from responder: PendingKeyFocus.Responder, sheetAttached: Bool
    ) -> Bool {
        focus.move(shown: shown, from: responder, keyViewReady: true, sheetAttached: sheetAttached) == .take
    }

    /// `move` outside `#expect`.
    private func move(
        _ focus: inout PendingKeyFocus, shown: PaneID?, from responder: PendingKeyFocus.Responder, keyViewReady: Bool
    ) -> PendingKeyFocus.Move {
        focus.move(shown: shown, from: responder, keyViewReady: keyViewReady, sheetAttached: false)
    }

    @Test(arguments: [PendingKeyFocus.Responder.none, .keyView, .other, .otherSplit])
    func requestTakesKeyboardFromAnyResponderButTextFields(_ responder: PendingKeyFocus.Responder) {
        var focus = PendingKeyFocus()
        focus.request(shown)
        #expect(take(&focus, shown: shown, from: responder, sheetAttached: false))
        #expect(focus.pane == nil)
    }

    @Test func textFieldKeepsKeyboardAndEndsRequest() {
        var focus = PendingKeyFocus()
        focus.request(shown)
        #expect(!take(&focus, shown: shown, from: .textField, sheetAttached: false))
        #expect(focus.pane == nil)
        // A later move without request, such as the window becoming key, leaves the field alone too.
        #expect(!take(&focus, shown: shown, from: .textField, sheetAttached: false))
    }

    @Test func withoutRequestOnlyNothingOrKeyViewGivesUpKeyboard() {
        var focus = PendingKeyFocus()
        #expect(take(&focus, shown: shown, from: .none, sheetAttached: false))
        #expect(take(&focus, shown: shown, from: .keyView, sheetAttached: false))
        #expect(!take(&focus, shown: shown, from: .other, sheetAttached: false))
        #expect(!take(&focus, shown: shown, from: .textField, sheetAttached: false))
    }

    /// A new empty split has no key view: the terminal of the split focused before must not keep typing into its pane.
    @Test(arguments: [false, true])
    func responderInOtherSplitResignsWithoutReadyKeyView(_ requested: Bool) {
        var focus = PendingKeyFocus()
        if requested { focus.request(shown) }
        #expect(move(&focus, shown: shown, from: .otherSplit, keyViewReady: false) == .resign)
        #expect(focus.pane == (requested ? shown : nil))
        // Once the key view is in the window, the pending request takes the keyboard from nothing.
        #expect(move(&focus, shown: shown, from: .none, keyViewReady: true) == .take)
        #expect(focus.pane == nil)
    }

    @Test func responderInOtherSplitGoesToReadyKeyViewWithoutRequest() {
        var focus = PendingKeyFocus()
        #expect(move(&focus, shown: shown, from: .otherSplit, keyViewReady: true) == .take)
        focus.request(other)
        #expect(move(&focus, shown: shown, from: .otherSplit, keyViewReady: true) == .take)
        #expect(move(&focus, shown: nil, from: .otherSplit, keyViewReady: false) == .resign)
    }

    @Test(arguments: [PendingKeyFocus.Responder.none, .keyView, .textField, .other])
    func responderOutsideOtherSplitsStaysWithoutReadyKeyView(_ responder: PendingKeyFocus.Responder) {
        var focus = PendingKeyFocus()
        focus.request(shown)
        #expect(move(&focus, shown: shown, from: responder, keyViewReady: false) == .keep)
        #expect(focus.pane == shown)
    }

    @Test func requestForAnotherPaneDoesNotApply() {
        var focus = PendingKeyFocus()
        focus.request(other)
        #expect(!take(&focus, shown: shown, from: .other, sheetAttached: false))
        #expect(focus.pane == other)
        #expect(!take(&focus, shown: nil, from: .other, sheetAttached: false))
    }

    @Test func requestStaysPendingWhileSheetIsAttached() {
        var focus = PendingKeyFocus()
        focus.request(shown)
        #expect(take(&focus, shown: shown, from: .other, sheetAttached: true))
        #expect(focus.pane == shown)
        // The closed sheet hands its earlier responder back; the request takes the keyboard again.
        #expect(take(&focus, shown: shown, from: .other, sheetAttached: false))
        #expect(focus.pane == nil)
    }

    @Test func laterRequestReplacesEarlier() {
        var focus = PendingKeyFocus()
        focus.request(other)
        focus.request(shown)
        #expect(focus.pane == shown)
        focus.request(nil)
        #expect(focus.pane == nil)
    }

    @Test func readOnlyTextKeepsKeyboardOnlyWithSelection() {
        var focus = PendingKeyFocus()
        #expect(take(&focus, shown: shown, from: .readOnlyText(selection: false), sheetAttached: false))
        #expect(!take(&focus, shown: shown, from: .readOnlyText(selection: true), sheetAttached: false))
        focus.request(shown)
        #expect(take(&focus, shown: shown, from: .readOnlyText(selection: true), sheetAttached: false))
    }

    /// The prompt registers its key view on every SwiftUI update, also while a press into a message has placed only the
    /// caret and the drag has not yet selected text.
    @Test func selectingTextKeepsKeyboardWithoutRequest() {
        var focus = PendingKeyFocus()
        #expect(!take(&focus, shown: shown, from: .selectingText, sheetAttached: false))
        focus.request(shown)
        #expect(take(&focus, shown: shown, from: .selectingText, sheetAttached: false))
    }

    @Test(arguments: [
        KeyChord(.character("a")), KeyChord(.character("a"), modifiers: .shift), KeyChord(.character("l"), modifiers: .alt),
        KeyChord(.space), KeyChord(.enter), KeyChord(.backspace), KeyChord(.delete),
    ])
    func typingKeysLeaveReadOnlyText(_ chord: KeyChord) {
        #expect(PendingKeyFocus.typingLeavesReadOnlyText(chord))
    }

    @Test func onlyPlainEscapeWithoutHerdrPrefixLeavesReadOnlyText() {
        #expect(PendingKeyFocus.escapeLeavesReadOnlyText(KeyChord(.esc), herdrPending: false))
        #expect(!PendingKeyFocus.escapeLeavesReadOnlyText(KeyChord(.esc), herdrPending: true))
        #expect(!PendingKeyFocus.escapeLeavesReadOnlyText(KeyChord(.esc, modifiers: .shift), herdrPending: false))
        #expect(!PendingKeyFocus.escapeLeavesReadOnlyText(KeyChord(.character("a")), herdrPending: false))
        // Escape leaves without typing: the key view does not receive it.
        #expect(!PendingKeyFocus.typingLeavesReadOnlyText(KeyChord(.esc)))
    }

    @Test(arguments: [
        KeyChord(.character("c"), modifiers: .cmd), KeyChord(.character("c"), modifiers: .super),
        KeyChord(.character("c"), modifiers: .ctrl), KeyChord(.left, modifiers: .shift), KeyChord(.down),
        KeyChord(.tab), KeyChord(.pageDown), KeyChord(.function(5)),
    ])
    func otherKeysStayWithReadOnlyText(_ chord: KeyChord) {
        #expect(!PendingKeyFocus.typingLeavesReadOnlyText(chord))
    }
}
