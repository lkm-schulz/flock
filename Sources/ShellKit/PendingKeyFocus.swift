import HerdrKit
import KeymapKit

/// Keyboard focus policy of a window: when the key view of the focused split (chat prompt or terminal) takes the
/// keyboard from the current first responder.
///
/// The user showing a pane in the focused split (sidebar click, pane navigation, new pane, split focus change, chat or
/// terminal switch) requests the keyboard for that pane. The content view appears some time after the request: Herdr
/// replies to a create request before or after the session event that adds the pane, and SwiftUI inserts the new
/// view after the layout change. A request ends when the key view takes the keyboard, when the user edits a text field
/// (the field keeps the keyboard), or when the focused split shows another pane.
/// Without a request (window becomes key, key view moved to a new host), the key view takes the keyboard only from
/// nothing, from a split key view or from read-only text without a selection, so a request card, a transcript selection
/// or a text field keeps the keyboard.
/// Read-only text (a transcript message) takes the keyboard on a click only to show and copy a selection: a click that
/// leaves no selection hands the keyboard back, and a typing key (`typingLeavesReadOnlyText`) moves the keyboard to the
/// key view, which receives the key. Escape (`escapeLeavesReadOnlyText`) clears the selection and moves the keyboard to the
/// key view without passing the key on. While the mouse button is down the click may still drag out a selection, so the
/// read-only text keeps the keyboard until the click ends.
/// Keys reach only the split with visible focus: a responder inside another split always loses the keyboard, to the
/// key view of the focused split or, while that view is not in the window (an empty split), to nothing.
/// Value type without side effects; the window model performs the first responder change.
public struct PendingKeyFocus: Sendable, Equatable {
    /// Current first responder of the window, as far as the policy distinguishes.
    public enum Responder: Sendable, Equatable {
        /// No first responder, or the window itself.
        case none
        /// A split key view or a view inside one, including the key view of a pane the split no longer shows.
        case keyView
        /// The field editor of a text field (rename field, request card answer, command bar search field).
        case textField
        /// A read-only text view (transcript message, tool output); `selection` is true while text is selected.
        case readOnlyText(selection: Bool)
        /// A read-only text view while a mouse button is down: a click into the text that may still drag out a selection.
        case selectingText
        /// Any other view (buttons, request cards, the sidebar list).
        case other
        /// Any view inside a split other than the focused one, key view and text fields included.
        case otherSplit
    }

    /// First responder change the window performs.
    public enum Move: Sendable, Equatable {
        /// The key view of the focused split becomes first responder.
        case take
        /// The window becomes first responder; no split view has the keyboard.
        case resign
        /// The first responder stays.
        case keep
    }

    /// Requested pane; nil while no request is pending.
    public private(set) var pane: PaneID?

    public init() {}

    /// Starts a request for `pane`, replacing an earlier one; nil ends any request.
    public mutating func request(_ pane: PaneID?) {
        self.pane = pane
    }

    /// First responder change for `responder` while the focused split shows `shown`; `keyViewReady` is true while the
    /// key view of the focused split shows that content in the window.
    ///
    /// - A responder in another split: `.take` with a ready key view, else `.resign`; a pending request stays pending
    ///   until the key view takes the keyboard.
    /// - Otherwise `.keep` without a ready key view. With one, a request for `shown` takes the keyboard from any
    ///   responder except a text field, which ends the request; without a request the key view takes it only from
    ///   nothing, a split key view or read-only text without a selection (not while selecting).
    /// - While a sheet is attached a request stays pending, since the sheet restores its earlier responder when the sheet
    ///   closes; otherwise taking the keyboard ends the request.
    public mutating func move(shown: PaneID?, from responder: Responder, keyViewReady: Bool, sheetAttached: Bool) -> Move {
        guard keyViewReady else { return responder == .otherSplit ? .resign : .keep }
        return takesKeyboard(shown: shown, from: responder, sheetAttached: sheetAttached) ? .take : .keep
    }

    private mutating func takesKeyboard(shown: PaneID?, from responder: Responder, sheetAttached: Bool) -> Bool {
        guard let shown, shown == pane else {
            return [.none, .keyView, .otherSplit, .readOnlyText(selection: false)].contains(responder)
        }
        if responder == .textField {
            request(nil)
            return false
        }
        if !sheetAttached { request(nil) }
        return true
    }

    /// Whether `chord` types into the key view while read-only text has the keyboard: characters (also with shift or
    /// option, which type characters such as QWERTZ ⌥L = `@`), space, Return, Backspace and forward delete. Command and
    /// control chords, arrows (move a selection), Tab, paging and function keys stay with the read-only text; Escape has
    /// its own rule (`escapeLeavesReadOnlyText`).
    public static func typingLeavesReadOnlyText(_ chord: KeyChord) -> Bool {
        let chord = chord.normalized
        guard chord.modifiers.isDisjoint(with: [.cmd, .ctrl]) else { return false }
        switch chord.key {
        case .character, .space, .enter, .backspace, .delete: return true
        default: return false
        }
    }

    /// Whether `chord` ends a stay in read-only text: plain Escape clears the selection and moves the keyboard to the key
    /// view, unless a Herdr prefix is pending (Escape cancels the prefix). The window consumes the key: passed on, it
    /// would reach the key view that just took the keyboard (a prompt shows completions on Escape).
    public static func escapeLeavesReadOnlyText(_ chord: KeyChord, herdrPending: Bool) -> Bool {
        !herdrPending && chord.normalized == KeyChord(.esc)
    }
}
