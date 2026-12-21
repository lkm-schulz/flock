import AppKit

/// Responder that copies its selection without formatting for Edit > Copy as Plain Text.
///
/// `perform()` sends `copyAsPlainText(_:)` along the responder chain of the key window; when no responder implements
/// it (prompt field, terminal), `perform()` sends `copy(_:)`, whose text is plain there already.
@MainActor @objc protocol PlainTextCopying {
    func copyAsPlainText(_ sender: Any?)
}

@MainActor
enum PlainTextCopy {
    static func perform() {
        if NSApp.sendAction(#selector(PlainTextCopying.copyAsPlainText(_:)), to: nil, from: nil) { return }
        if !NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) { NSSound.beep() }
    }
}
