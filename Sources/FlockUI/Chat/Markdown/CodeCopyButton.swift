import AppKit

/// Copy button over a code block in `MarkdownNSTextView`: copies `source`, then shows a checkmark for a moment.
///
/// Fixed size: the copy and checkmark symbols differ in size.
final class CodeCopyButton: NSButton {
    static let size: CGFloat = 22
    var source = ""
    private var reset: Task<Void, Never>?

    private static let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
    private static let copyImage = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")?
        .withSymbolConfiguration(configuration)
    private static let copiedImage = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")?
        .withSymbolConfiguration(configuration)

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
        isBordered = false
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        image = Self.copyImage
        contentTintColor = .secondaryLabelColor
        toolTip = "Copy code"
        setAccessibilityLabel("Copy code")
        target = self
        action = #selector(copySource)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not coded") }

    override func resetCursorRects() {
        // The text view shows an I-beam everywhere else.
        addCursorRect(bounds, cursor: .arrow)
    }

    @objc private func copySource() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
        image = Self.copiedImage
        reset?.cancel()
        reset = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.image = Self.copyImage
        }
    }
}
