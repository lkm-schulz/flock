import ActivityUI
import AppKit
import ShellKit

/// Content of a split title in the window toolbar.
struct SplitTitleContent: Equatable {
    /// Activity of the shown pane; nil when the split shows no pane.
    var activity: PaneActivity?
    var title = "No Pane"
    var location = ""
    var folder: SessionFolderInfo?
    /// Titles of unfocused splits are dimmed.
    var focused = true
}

@MainActor
package struct SessionTitleAnchor {
    let view: NSView
    let rect: NSRect

    package func show(_ panel: NSPopover) {
        panel.show(relativeTo: rect, of: view, preferredEdge: .minY)
    }
}

/// AppKit leaves the labels draggable. An NSHostingView would remove the entire title
/// from the window drag region, including the space around the details button.
final class SplitTitleView: NSView, NSGestureRecognizerDelegate {
    static let minimumWidth: CGFloat = 26
    private static let labelCompression = NSLayoutConstraint.Priority(40)

    var content = SplitTitleContent() {
        didSet { if content != oldValue { apply() } }
    }

    private let onClick: () -> Void
    private let icon = DraggableImageView()
    private let title = NSTextField(labelWithString: "")
    private let location = NSTextField(labelWithString: "")

    private let agent = NSTextField(labelWithString: "")
    private let detailsButton = NSButton()

    var popoverAnchor: SessionTitleAnchor {
        if !detailsButton.isHiddenOrHasHiddenAncestor {
            let header = detailsButton.convert(bounds, from: self)
            var rect = detailsButton.bounds
            rect.origin.y = header.minY
            rect.size.height = header.height
            return SessionTitleAnchor(view: detailsButton, rect: rect)
        }
        return SessionTitleAnchor(view: title, rect: title.bounds)
    }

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
        detailsButton.isBordered = false
        agent.font = location.font
        agent.textColor = location.textColor
        agent.lineBreakMode = .byTruncatingTail
        agent.setContentCompressionResistancePriority(.init(Self.labelCompression.rawValue + 1), for: .horizontal)
        detailsButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        detailsButton.imagePosition = .imageOnly
        detailsButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
        detailsButton.contentTintColor = .secondaryLabelColor
        detailsButton.setContentCompressionResistancePriority(.init(Self.labelCompression.rawValue + 2), for: .horizontal)
        detailsButton.target = self
        detailsButton.action = #selector(clicked)
        let subtitle = NSStackView(views: [location, agent, detailsButton])
        subtitle.orientation = .horizontal
        subtitle.alignment = .centerY
        subtitle.spacing = 6
        let text = NSStackView(views: [title, subtitle])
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
        for stack in [subtitle, text, row] { stack.setHuggingPriority(.init(Self.labelCompression.rawValue + 10), for: .horizontal) }
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumWidth),
        ])
        let click = NSClickGestureRecognizer(target: self, action: #selector(clicked))
        click.delegate = self
        addGestureRecognizer(click)
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from nibs") }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
        detailsButton.isHidden || !detailsButton.bounds.contains(gestureRecognizer.location(in: detailsButton))
    }

    @objc private func clicked() { onClick() }

    private func apply() {
        title.stringValue = content.title
        title.textColor = content.activity == nil ? .secondaryLabelColor : .labelColor
        location.stringValue = content.folder?.location ?? content.location
        location.isHidden = content.activity == nil || location.stringValue.isEmpty
        detailsButton.isHidden = content.folder == nil
        agent.isHidden = content.folder == nil || content.location.isEmpty
        agent.stringValue = "·  " + content.location
        if let info = content.folder {
            detailsButton.toolTip = info.path
            detailsButton.setAccessibilityLabel("Session details, " + info.location + ", " + content.location)
        }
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
