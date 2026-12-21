import ActivityUI
import AppKit
import ShellKit

/// Content of a split title in the window toolbar.
struct SplitTitleContent: Equatable {
    /// Activity of the shown pane; nil when the split shows no pane.
    var activity: PaneActivity?
    var title = "No Pane"
    /// `workspace › tab` of the shown pane; empty when the split shows no pane.
    var location = ""
    /// Titles of unfocused splits are dimmed.
    var focused = true
}

/// Split title in the window toolbar: activity icon, pane title, and `workspace › tab` below it. A click focuses the
/// split; a drag moves the window, and a double click zooms it, as on any title bar.
///
/// AppKit views, not a hosting view: AppKit removes the full frame of an `NSHostingView` in the title bar from the
/// window drag region, while labels and image views leave the region intact (docs/decisions.md, "Split titles").
final class SplitTitleView: NSView {
    /// Widest title; a narrower toolbar section truncates the title down to `minimumWidth`.
    static let maximumWidth: CGFloat = 320
    static let minimumWidth: CGFloat = 26
    private static let labelCompression = NSLayoutConstraint.Priority(40)

    var content = SplitTitleContent() {
        didSet { if content != oldValue { apply() } }
    }

    private let onClick: () -> Void
    private let icon = DraggableImageView()
    private let title = NSTextField(labelWithString: "")
    private let location = NSTextField(labelWithString: "")

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 13, weight: .bold)
        location.font = .systemFont(ofSize: 11)
        location.textColor = .secondaryLabelColor
        for label in [title, location] {
            label.lineBreakMode = .byTruncatingTail
            // Below `fittingSizeCompression`: the toolbar measures the title down to `minimumWidth` and truncates it,
            // instead of keeping the full title and moving the buttons into the overflow menu.
            label.setContentCompressionResistancePriority(Self.labelCompression, for: .horizontal)
        }
        icon.symbolConfiguration = NSImage.SymbolConfiguration(scale: .medium)
        let text = NSStackView(views: [title, location])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        let row = NSStackView(views: [icon, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        // The toolbar puts the icon glyph about 7 pt from the section edge (sidebar button glass or split separator);
        // the inset moves the glyph to 9 pt, the inset of glyphs in bordered toolbar items from their glass edge.
        row.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 0)
        // Below the label compression resistance: with room, the labels keep their full width.
        for stack in [text, row] { stack.setHuggingPriority(.init(Self.labelCompression.rawValue - 10), for: .horizontal) }
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            widthAnchor.constraint(lessThanOrEqualToConstant: Self.maximumWidth),
            widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumWidth),
        ])
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from nibs") }

    @objc private func clicked() { onClick() }

    private func apply() {
        title.stringValue = content.title
        title.textColor = content.activity == nil ? .secondaryLabelColor : .labelColor
        location.stringValue = content.location
        location.isHidden = content.activity == nil
        icon.isHidden = content.activity == nil
        if let activity = content.activity {
            let appearance = ActivityAppearance(activity)
            let label = appearance.label
            icon.image = NSImage(systemSymbolName: appearance.symbol, accessibilityDescription: label)
            icon.contentTintColor = appearance.tint
            icon.toolTip = label
        }
        alphaValue = content.focused ? 1 : 0.6
    }
}

/// Image view that leaves the window drag region intact; `NSImageView` removes its frame from the region.
private final class DraggableImageView: NSImageView {
    override var mouseDownCanMoveWindow: Bool { true }
}
