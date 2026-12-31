import AppKit
import SwiftUI

/// Keys the prompt field offers to its owner before handling them itself.
enum PromptKey {
    case up, down, tab, escape, submit
}

@MainActor @Observable
final class PromptEditor {
    @ObservationIgnored weak var view: NSTextView?
    var selection: NSRange?

    func completion(in draft: String) -> SlashCompletion? {
        SlashCompletion(in: draft, selection: selection ?? NSRange(location: draft.utf16.count, length: 0))
    }
}

/// Multi-line prompt field: Return submits, Shift+Return and Option+Return insert a newline.
/// NSTextView instead of a SwiftUI TextField, which cannot tell Return from Shift+Return.
/// Pasting files or an image calls `onPasteFiles` / `onPasteImage` instead of inserting text.
struct PromptInput: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let editor: PromptEditor
    /// Height beyond which the input scrolls instead of growing.
    let maximumHeight: CGFloat
    let font: NSFont
    /// Continuous spell checking (`PreferenceKey.promptSpellCheck`).
    let checksSpelling: Bool
    /// Inline predictions (`PreferenceKey.promptPredictions`); off by default, see docs/design-rationale.md.
    let showsPredictions: Bool
    /// Returns true when the key was handled; unhandled `.submit` calls `onSubmit`.
    let onKey: (PromptKey) -> Bool
    let onSubmit: () -> Void
    let onPasteImage: (NSImage) -> Void
    let onPasteFiles: ([URL]) -> Void

    var onQueue: (() -> Void)?
    var questionKey: ((QuestionKey) -> Bool)?
    var acceptsText = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.contentView = PromptClipView()
        scroll.drawsBackground = false
        // Shown only once the text outgrows the maximum height (`fit`): while the input grows, the text
        // view gets taller one layout pass before its frame does, which would flash the scroller on every new line.
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        let textView = PromptTextView()
        textView.coordinator = context.coordinator
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.font = font
        textView.isContinuousSpellCheckingEnabled = checksSpelling
        textView.inlinePredictionType = predictionType
        textView.string = text
        textView.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        textView.delegate = context.coordinator
        editor.view = textView
        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        (scroll.contentView as? PromptClipView)?.maximumHeight = maximumHeight
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.isEditable != acceptsText { textView.isEditable = acceptsText }
        if textView.string != text {
            context.coordinator.updatingText = true
            defer { context.coordinator.updatingText = false }
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        if textView.font != font { textView.font = font }
        if textView.isContinuousSpellCheckingEnabled != checksSpelling { textView.isContinuousSpellCheckingEnabled = checksSpelling }
        if textView.inlinePredictionType != predictionType { textView.inlinePredictionType = predictionType }
        context.coordinator.scheduleFit(textView)
        (textView as? PromptTextView)?.dragTarget = context.environment.attachmentDragTarget
        if let textView = textView as? PromptTextView { context.environment.keyViewRegistrar?.register(textView) }
    }

    /// `.default` defers to System Settings > Keyboard > Text Input > Show inline predictive text, which is what "on" means;
    /// `.yes` would force predictions against that setting. Prediction candidate generation coincided with
    /// NSRangeExceptions in `ensureLayoutForTextContainer:` (docs/design-rationale.md), hence `.no` when off.
    private var predictionType: NSTextInputTraitType { showsPredictions ? .default : .no }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PromptInput

        init(_ parent: PromptInput) { self.parent = parent }

        var updatingText = false

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updatingText, let view = notification.object as? NSTextView else { return }
            parent.editor.selection = view.selectedRange()
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.editor.selection = textView.selectedRange()
            parent.text = textView.string
            fit(textView)
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let modifiers = NSApp.currentEvent?.modifierFlags ?? []
                if modifiers.contains(.shift) || modifiers.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                } else if !parent.onKey(.submit) {
                    parent.onSubmit()
                }
                return true
            case #selector(NSResponder.moveUp(_:)): return parent.onKey(.up)
            case #selector(NSResponder.moveDown(_:)): return parent.onKey(.down)
            case #selector(NSResponder.insertTab(_:)): return parent.onKey(.tab)
            case #selector(NSResponder.cancelOperation(_:)): return parent.onKey(.escape)
            default: return false
            }
        }

        private var fitScheduled = false

        /// Fits the input to its text after the current SwiftUI update, which must not change state.
        /// Laying the text out inside the update also met edits of the text system half done (crash 2026-11-20,
        /// docs/design-rationale.md). Repeated calls before the fit run it once.
        func scheduleFit(_ textView: NSTextView) {
            guard !fitScheduled else { return }
            fitScheduled = true
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self else { return }
                fitScheduled = false
                if let textView {
                    if parent.editor.selection != textView.selectedRange() {
                        parent.editor.selection = textView.selectedRange()
                    }
                    fit(textView)
                }
            }
        }

        /// Fits the input to its text at once, so while typing the frame grows with the new line; while the text
        /// storage is mid-edit, after the edit.
        func fit(_ textView: NSTextView) {
            guard let used = PromptTextMeasure.contentHeight(of: textView) else { return scheduleFit(textView) }
            let lineHeight = PromptTextMeasure.lineHeight(of: textView.font ?? parent.font)
            let height = PromptHeightLimit.height(used: used, lineHeight: lineHeight, maximum: parent.maximumHeight)
            let overflows = used > parent.maximumHeight + 0.5
            if let scroll = textView.enclosingScrollView, scroll.hasVerticalScroller != overflows {
                scroll.hasVerticalScroller = overflows
            }
            if abs(parent.height - height) > 0.5 { parent.height = height }
        }
    }
}

/// Text measurement of the prompt input on TextKit 2.
/// Reading `NSTextView.layoutManager` switches a TextKit 2 text view to TextKit 1 for good, so nothing here reads it
/// while the view runs on TextKit 2.
@MainActor
enum PromptTextMeasure {
    /// Height of the laid out text in `textView`, including the empty line after a trailing newline; at least one line.
    /// Nil while the text storage is mid-edit: layout then reads text that its layout does not reflect yet.
    static func contentHeight(of textView: NSTextView) -> CGFloat? {
        guard let layout = textView.textLayoutManager else {
            // Something else switched the view to TextKit 1; reading the layout manager costs nothing more then.
            guard let layout = textView.layoutManager, let container = textView.textContainer else { return nil }
            if textView.textStorage?.editedMask.isEmpty == false { return nil }
            layout.ensureLayout(for: container)
            return layout.usedRect(for: container).height
        }
        if layout.textContentManager?.hasEditingTransaction == true { return nil }
        // Usage bounds cover only the laid out part of the text; after a full layout they include the extra line
        // fragment of a trailing newline.
        layout.ensureLayout(for: layout.documentRange)
        return layout.usageBoundsForTextContainer.maxY
    }

    /// Height of one line of `font`, as TextKit lays it out.
    static func lineHeight(of font: NSFont) -> CGFloat { measure.defaultLineHeight(for: font) }

    /// Standalone layout manager for font metrics only; no text view uses it.
    private static let measure = NSLayoutManager()
}

private final class PromptClipView: NSClipView {
    var maximumHeight: CGFloat = 0

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        // AppKit reveals the caret before SwiftUI grows the field. Only scroll by the overflow
        // that will remain after the field reaches its height limit.
        if bounds.height < maximumHeight, let documentView {
            let overflow = max(0, documentView.frame.height - maximumHeight)
            bounds.origin.y = min(bounds.origin.y, overflow)
        }
        return bounds
    }
}

/// Text view that takes files and images as attachments, for paste and for drag and drop alike.
/// NSTextView otherwise inserts a dropped file as its path and consumes the drag before SwiftUI sees it.
private final class PromptTextView: NSTextView, SplitKeyView {
    weak var coordinator: PromptInput.Coordinator?
    var joinedWindow: (@MainActor () -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { joinedWindow?() }
    }
    /// Highlights the surrounding `attachmentDrop` area while a file or image drag hovers.
    var dragTarget: ((Bool) -> Void)?

    /// Edit › Spelling and Grammar › Check Spelling While Typing and the context menu toggle the preference, so every
    /// prompt field and Settings follow; NSTextView alone would toggle this field until the next update.
    override func toggleContinuousSpellChecking(_ sender: Any?) {
        super.toggleContinuousSpellChecking(sender)
        UserDefaults.standard.set(isContinuousSpellCheckingEnabled, forKey: PreferenceKey.promptSpellCheck)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        commandReturn(event) || super.performKeyEquivalent(with: event)
    }

    private func commandReturn(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self, !hasMarkedText(),
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.charactersIgnoringModifiers == "\r", let parent = coordinator?.parent else { return false }
        if let question = parent.questionKey { return question(.confirm) }
        // Falling through to insertNewline would run an immediate command on a queue shortcut.
        if !event.isARepeat { parent.onQueue?() }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if commandReturn(event) { return }
        if let handle = coordinator?.parent.questionKey, !hasMarkedText(),
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           let key = QuestionKey(rawValue: event.charactersIgnoringModifiers ?? ""), handle(key) { return }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        guard coordinator?.parent.questionKey == nil, attach(from: .general) else { return super.paste(sender) }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if coordinator?.parent.questionKey != nil, PasteboardAttachments.hasAttachments(sender.draggingPasteboard) { return [] }
        guard PasteboardAttachments.hasAttachments(sender.draggingPasteboard) else { return super.draggingEntered(sender) }
        dragTarget?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        PasteboardAttachments.hasAttachments(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dragTarget?(false)
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dragTarget?(false)
        if coordinator?.parent.questionKey != nil, PasteboardAttachments.hasAttachments(sender.draggingPasteboard) { return false }
        return attach(from: sender.draggingPasteboard) || super.performDragOperation(sender)
    }

    /// Hands files or an image on `board` to the prompt; false when the board holds neither.
    private func attach(from board: NSPasteboard) -> Bool {
        guard let parent = coordinator?.parent else { return false }
        let files = PasteboardAttachments.files(in: board)
        if !files.isEmpty {
            parent.onPasteFiles(files)
        } else if let image = PasteboardAttachments.image(in: board) {
            parent.onPasteImage(image)
        } else {
            return false
        }
        return true
    }
}
