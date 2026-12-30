import AppKit
import ShellKit
import SwiftUI

struct DirectoryField: View {
    @Binding var path: String
    let choose: () -> Void

    var body: some View {
        HStack {
            DirectoryInput(path: $path)
            Button("Choose…", action: choose)
        }
    }
}

struct DirectoryInput: NSViewRepresentable {
    @Binding var path: String
    var completion = DirectoryCompletion()
    var bordered = true
    var onSubmit: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        if !bordered {
            field.isBordered = false
            field.drawsBackground = false
        }
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.setAccessibilityLabel("Directory")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.input = self
        field.isEnabled = context.environment.isEnabled
        if coordinator.matches?.input == path, field.currentEditor() != nil { return }
        if field.stringValue != path {
            coordinator.clear()
            field.stringValue = path
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: DirectoryInput
        private(set) var matches: DirectoryMatches?
        private var search: Task<Void, Never>?

        init(_ input: DirectoryInput) { self.input = input }

        func clear() {
            search?.cancel()
            search = nil
            matches = nil
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if matches != nil, let field = notification.object as? NSTextField {
                field.stringValue = input.path
            }
            clear()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, let editor = field.currentEditor() as? NSTextView else { return }
            let previous = input.path
            clear()
            input.path = editor.string
            // Deleting a selection or editing in the middle must not put the suffix right back.
            guard !editor.string.isEmpty, !previous.hasPrefix(editor.string), atEnd(editor) else { return }
            complete(field, editor: editor, beepIfEmpty: false)
        }

        private func atEnd(_ editor: NSTextView) -> Bool {
            !editor.hasMarkedText() && editor.selectedRange() == NSRange(location: editor.string.utf16.count, length: 0)
        }

        private func complete(_ field: NSTextField, editor: NSTextView, beepIfEmpty: Bool) {
            clear()
            let query = editor.string
            let completion = input.completion
            search = Task { [weak self, weak field, weak editor] in
                let lookup = Task.detached(priority: .userInitiated) { completion.suggestions(for: query) }
                let paths = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
                guard !Task.isCancelled, let self, let editor, field?.currentEditor() === editor,
                      editor.string == query, atEnd(editor) else { return }
                guard let result = DirectoryMatches(input: query, paths: paths) else {
                    if beepIfEmpty { NSSound.beep() }
                    return
                }
                matches = result
                preview(in: editor)
            }
        }

        private func preview(in editor: NSTextView) {
            guard let matches else { return }
            // The field editor owns the tentative suffix. Only accepted text reaches the form.
            editor.string = matches.preview
            editor.setSelectedRange(matches.selection)
            editor.scrollRangeToVisible(matches.selection)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText(), let field = control as? NSTextField else { return false }
            if command == #selector(NSResponder.insertNewline(_:)), let submit = input.onSubmit {
                submit()
                return true
            }
            let tab = command == #selector(NSResponder.insertTab(_:))
            guard let current = matches, textView.string == current.preview,
                  tab || textView.selectedRange() == current.selection || atEnd(textView) else {
                guard tab else { return false }
                let end = textView.string.utf16.count
                if textView.selectedRange() == NSRange(location: 0, length: end) {
                    textView.setSelectedRange(NSRange(location: end, length: 0))
                }
                if atEnd(textView) { complete(field, editor: textView, beepIfEmpty: true) }
                else { NSSound.beep() }
                return true
            }
            switch command {
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)),
                 #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                let forward = tab || command == #selector(NSResponder.moveDown(_:))
                matches?.cycle(forward ? 1 : -1)
                preview(in: textView)
            case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.moveLeft(_:)):
                clear()
                textView.string = current.input
                textView.setSelectedRange(NSRange(location: current.selection.location, length: 0))
            case #selector(NSResponder.moveRight(_:)):
                clear()
                textView.string = current.input
                textView.insertText(current.path, replacementRange: NSRange(location: 0, length: current.input.utf16.count))
            default: return false
            }
            return true
        }
    }
}
