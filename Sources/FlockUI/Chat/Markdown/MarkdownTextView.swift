import AppKit
import PerfKit
import SwiftUI

extension EnvironmentValues {
    @Entry var markdownDirectory: URL?
    @Entry var streamingMarkdown = false
}

struct MarkdownLinkContext {
    let openURL: OpenURLAction
    let directory: URL?
}

/// Flowing text of a message: an immutable attributed string plus its measured sizes.
///
/// Cached with the segments of a message, so rows recreated while scrolling skip both building and measuring.
@MainActor
final class MarkdownTextContent {
    let string: NSAttributedString
    /// Space above the first line, outside the text container.
    let topInset: CGFloat
    /// Space below the last line, outside the text container.
    let bottomInset: CGFloat
    /// The text draws decorations across the whole width (code blocks), so the view takes the proposed width.
    let fillsWidth: Bool
    private var sizes: [CGFloat: CGSize] = [:]
    /// The text as find counts matches in it (`MarkdownNSTextView.markMatches`): each table cell on a line of its own, in
    /// reading order.
    private(set) lazy var searchText: String = {
        var text = ""
        let whole = NSRange(location: 0, length: string.length)
        string.enumerateAttribute(.attachment, in: whole) { value, range, _ in
            if let table = value as? MarkdownTableAttachment {
                let cells = MarkdownTableLayout.allRows(table.table).joined().map(\.string.string)
                text += "\n" + cells.joined(separator: "\n") + "\n"
            } else {
                text += (string.string as NSString).substring(with: range)
            }
        }
        return text
    }()

    init(_ string: NSAttributedString, topInset: CGFloat = 0, bottomInset: CGFloat = 0, fillsWidth: Bool = false) {
        self.string = string
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.fillsWidth = fillsWidth
    }

    /// Size of the laid-out text at `width`, insets included: the widest line and the total height. Nil width:
    /// unwrapped size.
    func size(width: CGFloat?) -> CGSize {
        let key = width ?? -1
        if let size = sizes[key] {
            Perf.event("markdown.size.hit", .markdown)
            return size
        }
        let measuring = Perf.begin("markdown.text.measure", .markdown)
        var size = MarkdownTextMeasurer.size(string, width: width)
        Perf.end(measuring, units: string.length)
        size.height += topInset + bottomInset
        if sizes.count > 8 { sizes.removeAll() }
        sizes[key] = size
        return size
    }
}

/// Measures attributed strings with a TextKit 2 stack configured like `MarkdownNSTextView`, so heights match the
/// views exactly without laying out the views themselves.
///
/// Reentrant: a table attachment measures its cells while the text holding it is laid out, so each nesting level
/// uses a stack of its own.
@MainActor
private enum MarkdownTextMeasurer {
    private final class Stack {
        let storage = NSTextContentStorage()
        let container: NSTextContainer
        let manager = NSTextLayoutManager()

        init() {
            container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            storage.addTextLayoutManager(manager)
            manager.textContainer = container
        }
    }

    private static var stacks: [Stack] = []
    private static var depth = 0

    static func size(_ string: NSAttributedString, width: CGFloat?) -> CGSize {
        if stacks.count <= depth { stacks.append(Stack()) }
        let stack = stacks[depth]
        depth += 1
        defer { depth -= 1 }
        stack.container.size = CGSize(width: width ?? 1_000_000, height: CGFloat.greatestFiniteMagnitude)
        stack.storage.textStorage?.setAttributedString(string)
        stack.manager.ensureLayout(for: stack.manager.documentRange)
        let used = stack.manager.usageBoundsForTextContainer
        return CGSize(width: ceil(min(used.maxX, width ?? .infinity)), height: ceil(used.maxY))
    }
}

/// Text colors of rendered Markdown, resolved from the SwiftUI environment.
struct MarkdownPalette: Equatable {
    var primary: NSColor
    var secondary: NSColor
    var link: NSColor
    /// Text color of inline code; nil: the surrounding text color.
    var inlineCode: NSColor?
    var codeBackground: NSColor
    var codeBlock: MarkdownCodeBlockColors
    var quoteBar: NSColor
    /// Table border and dividers.
    var separator: NSColor
    var dark: Bool

    /// Opacity SwiftUI gives `.secondary` content over a custom foreground color.
    static let secondaryOpacity: CGFloat = 0.5

    init(primary: NSColor, secondary: NSColor, link: NSColor, inlineCode: NSColor? = nil, dark: Bool) {
        self.primary = primary
        self.secondary = secondary
        self.link = link
        self.inlineCode = inlineCode
        self.dark = dark
        // Decorations resolved here, not by the drawing appearance: fragments may draw outside the view appearance.
        codeBackground = dark ? NSColor(white: 1, alpha: 0.1) : NSColor(white: 0, alpha: 0.06)
        // `Color.codeBlock` and the separator at 60 % opacity, as on edit diffs.
        codeBlock = MarkdownCodeBlockColors(
            background: dark ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 0, alpha: 0.035),
            border: dark ? NSColor(white: 1, alpha: 0.1) : NSColor(white: 0, alpha: 0.06),
            label: secondary
        )
        quoteBar = dark ? NSColor(white: 1, alpha: 0.1) : NSColor(white: 0, alpha: 0.1)
        // `NSColor.separatorColor` of the aqua and dark aqua appearances.
        separator = dark ? NSColor(white: 1, alpha: 0.1) : NSColor(white: 0, alpha: 0.1)
    }

    /// This palette with secondary text as primary, for text inside block quotes.
    var secondaryText: MarkdownPalette {
        var palette = self
        palette.primary = secondary
        return palette
    }

    @MainActor
    init(environment: EnvironmentValues) {
        let theme = environment.chatTheme
        let base = (environment.markdownTextColor ?? theme.foreground).resolve(in: environment)
        let color = NSColor(cgColor: base.cgColor) ?? .labelColor
        let secondary = color.withAlphaComponent(color.alphaComponent * Self.secondaryOpacity)
        let dark = environment.colorScheme == .dark
        // SwiftUI `Text` draws links in the tint, which the chat sets to the theme accent.
        let link = NSColor(cgColor: theme.accent.resolve(in: environment).cgColor) ?? .linkColor
        let code = environment.markdownPlainInlineCode
            ? nil : theme.inlineCode.flatMap { NSColor(cgColor: $0.resolve(in: environment).cgColor) }
        let level = environment.markdownTextLevel == .secondary ? Self.secondaryOpacity : 1
        self.init(
            primary: environment.markdownTextLevel == .secondary ? secondary : color, secondary: secondary, link: link,
            inlineCode: code.map { $0.withAlphaComponent($0.alphaComponent * level) }, dark: dark
        )
    }
}

/// `MarkdownTextContent` in a `MarkdownNSTextView`, sized to the proposed width.
struct MarkdownTextRepresentable: NSViewRepresentable {
    let content: MarkdownTextContent
    /// Takes the whole proposed width instead of the width of the longest line, for line backgrounds.
    var fillsWidth = false

    func makeNSView(context: Context) -> MarkdownNSTextView {
        MarkdownTextViewPool.take()
    }

    func updateNSView(_ view: MarkdownNSTextView, context: Context) {
        let environment = context.environment
        view.show(content, palette: MarkdownPalette(environment: environment), highlight: environment.findHighlight,
                  streaming: environment.streamingMarkdown && environment.liveChatMotion)
        view.linkContext = MarkdownLinkContext(openURL: context.environment.openURL,
                                               directory: context.environment.markdownDirectory)
    }

    static func dismantleNSView(_ view: MarkdownNSTextView, coordinator: ()) {
        MarkdownTextViewPool.give(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownNSTextView, context: Context) -> CGSize? {
        // A zero width is a flexibility probe; laying the text out one character per line would cost a full layout.
        if let width = proposal.width, width < 1 { return CGSize(width: 0, height: 0) }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        var size = content.size(width: width)
        if fillsWidth || content.fillsWidth, let width { size.width = width }
        return size
    }
}

/// Text views of rows scrolled out of a lazy list, kept for the rows scrolling in.
@MainActor
enum MarkdownTextViewPool {
    private static var views: [MarkdownNSTextView] = []

    static func take() -> MarkdownNSTextView {
        views.popLast() ?? MarkdownNSTextView()
    }

    static func give(_ view: MarkdownNSTextView) {
        view.recycle()
        if views.count < 64 { views.append(view) }
    }
}

/// Read-only, selectable TextKit 2 text view for rendered Markdown.
///
/// - Draws inline code on rounded backgrounds and block quote bars (`MarkdownLayoutFragment`).
/// - Links: accent color, pointing hand and underline while hovered in the active app (a rendering attribute; the
///   storage is not touched), opened through NSWorkspace for files and SwiftUI for other URLs.
/// - Draws code blocks as boxes with a language label (`MarkdownLayoutFragment`) and places a copy button over each.
/// - Places a `MarkdownTableView` over each `MarkdownTableAttachment`.
/// - Copies the selection as Markdown source (`MarkdownSourceWriter`), tables in the `TableCopyFormat` setting; Copy as
///   Plain Text (`PlainTextCopying`) copies the rendered text (`MarkdownPlainTextWriter`).
/// - Gives up its selection when it stops being first responder, so one message shows a selection at a time.
final class MarkdownNSTextView: NSTextView, PlainTextCopying {
    var linkContext: MarkdownLinkContext? {
        didSet {
            tables.forEach { $0.view.linkContext = linkContext }
            if hoveredLink != nil, oldValue?.directory != linkContext?.directory { updateLinkToolTip() }
        }
    }
    private let contentStorage: NSTextContentStorage
    private var content: MarkdownTextContent?
    private(set) var palette: MarkdownPalette?
    private var hoveredLink: NSRange?
    /// Code blocks with the character offset of their first line, in the order of the text.
    private var codeBlocks: [(block: MarkdownCodeBlock, location: Int)] = []
    private var copyButtons: [CodeCopyButton] = []
    /// Table views with the character offset of their attachment, in the order of the text.
    private var tables: [(view: MarkdownTableView, location: Int)] = []

    init() {
        contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layoutManager.textContainer = container
        super.init(frame: .zero, textContainer: container)
        layoutManager.delegate = MarkdownFragmentProvider.shared
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        autoresizingMask = []
        allowsUndo = false
        usesFindBar = false
        isAutomaticLinkDetectionEnabled = false
        displaysLinkToolTips = false
        setAccessibilityRole(.staticText)
        // Installed once: `.inVisibleRect` follows the visible rect, and AppKit only calls `updateTrackingAreas` on its
        // own schedule, which left the view without the area in an offscreen ChatView.
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp, .inVisibleRect],
            owner: self
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not coded") }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        fatalError("use init()")
    }

    private var highlight: FindHighlight?
    private var activeMatch: NSRange?
    /// Find matches with a background in this view, without those in its tables.
    private var marks: [Mark] = []

    private struct Mark: Equatable {
        let range: NSRange
        let color: NSColor
    }

    private var wasStreaming = false
    private var fade: Task<Void, Never>?
    private var fadingRange: NSTextRange?

    func show(_ content: MarkdownTextContent, palette: MarkdownPalette, highlight: FindHighlight? = nil,
              streaming: Bool = false) {
        let previous = streaming && wasStreaming ? self.content?.string : nil
        wasStreaming = streaming
        if !streaming { finishFade() }
        guard content !== self.content || palette != self.palette else {
            if highlight != self.highlight { showHighlight(highlight) }
            return
        }
        finishFade()
        // The new text drops the rendering attributes of the old one.
        marks = []
        let showing = Perf.begin("markdown.text.show", .markdown)
        defer { Perf.end(showing, units: content.string.length) }
        self.content = content
        self.palette = palette
        setHoveredLink(nil)
        let colored = NSMutableAttributedString(attributedString: content.string)
        let whole = NSRange(location: 0, length: colored.length)
        colored.addAttribute(.foregroundColor, value: palette.primary, range: whole)
        content.string.enumerateAttributes(in: whole) { attributes, range, _ in
            if (attributes[MarkdownText.role] as? Int) == MarkdownText.Role.secondary.rawValue {
                colored.addAttribute(.foregroundColor, value: palette.secondary, range: range)
            }
            if attributes[MarkdownText.inlineCode] != nil {
                colored.addAttribute(MarkdownText.inlineCode, value: palette.codeBackground, range: range)
                if let code = palette.inlineCode {
                    colored.addAttribute(.foregroundColor, value: code, range: range)
                }
            }
            if attributes[MarkdownText.quoteBars] != nil {
                colored.addAttribute(MarkdownText.quoteBarColor, value: palette.quoteBar, range: range)
            }
            if let kind = (attributes[MarkdownText.codeToken] as? Int).flatMap(CodeHighlighter.Kind.init(rawValue:)) {
                colored.addAttribute(.foregroundColor, value: kind.color(dark: palette.dark), range: range)
            }
            if let diff = attributes[MarkdownText.diffLine] as? Int {
                let decoration = MarkdownLineDecoration(
                    marker: diff > 0 ? "+" : "−", markerColor: palette.secondary, gutter: CodeText.diffGutter,
                    background: (diff > 0 ? NSColor.systemGreen : .systemRed).withAlphaComponent(0.14)
                )
                colored.addAttribute(MarkdownText.lineDecoration, value: decoration, range: range)
            }
            if attributes[MarkdownText.codeBlock] != nil {
                colored.addAttribute(MarkdownText.codeBlockColors, value: palette.codeBlock, range: range)
            }
            if let math = attributes[.attachment] as? MathAttachment {
                let secondary = (attributes[MarkdownText.role] as? Int) == MarkdownText.Role.secondary.rawValue
                colored.addAttribute(.attachment, value: math.tinted(secondary ? palette.secondary : palette.primary), range: range)
            }
        }
        linkTextAttributes = [.foregroundColor: palette.link]
        textStorage?.setAttributedString(colored)
        layOutWholeText()
        showCopyButtons()
        showTables()
        showHighlight(highlight)
        if highlight == nil, let previous, previous.length < colored.length,
                  colored.string.utf16.starts(with: previous.string.utf16) {
            fadeAppend(from: previous.length, in: colored)
        }
    }

    // Rendering attributes leave the measured layout, selection, and Markdown source intact.
    private func fadeAppend(from start: Int, in text: NSAttributedString) {
        let suffix = NSRange(location: start, length: text.length - start)
        guard let range = textRange(suffix) else { return }
        var runs: [(NSTextRange, NSColor)] = []
        text.enumerateAttribute(.foregroundColor, in: suffix) { color, span, _ in
            if let color = color as? NSColor, let run = textRange(span) { runs.append((run, color)) }
        }
        for (span, color) in runs {
            textLayoutManager?.addRenderingAttribute(.foregroundColor, value: color.withAlphaComponent(0), for: span)
        }
        let began = ContinuousClock.now
        fadingRange = range
        fade = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self {
                let elapsed = began.duration(to: .now) / .seconds(1)
                let remaining = 1 - elapsed / ChatMotion.duration
                guard remaining > 0 else { self.finishFade(); return }
                for (span, color) in runs {
                    let alpha = color.alphaComponent * (1 - remaining * remaining)
                    self.textLayoutManager?.addRenderingAttribute(.foregroundColor, value: color.withAlphaComponent(alpha), for: span)
                }
                self.redrawFragments()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func finishFade() {
        guard let fadingRange else { return }
        fade?.cancel()
        fade = nil
        self.fadingRange = nil
        textLayoutManager?.removeRenderingAttribute(.foregroundColor, for: fadingRange)
        redrawFragments()
    }

    /// Marks the matches of `highlight` and scrolls to its active one. Only match backgrounds change, so a find step costs
    /// no layout of the text and keeps the table views.
    private func showHighlight(_ highlight: FindHighlight?) {
        self.highlight = highlight
        activeMatch = nil
        var occurrence = 0
        markMatches(highlight, occurrence: &occurrence)
    }

    // A table occupies one attachment character. Count its cells in reading order before the text after it.
    /// Replaces the marks of this view and its tables; nil removes them.
    func markMatches(_ mark: FindHighlight?, occurrence: inout Int) {
        guard let storage = textStorage else { return }
        var found: [Mark] = []
        if let mark {
            let source = storage.string as NSString
            var start = 0
            for table in tables {
                found += matches(source, from: start, to: table.location, mark: mark, occurrence: &occurrence)
                table.view.markMatches(mark, occurrence: &occurrence)
                start = table.location + 1
            }
            found += matches(source, from: start, to: source.length, mark: mark, occurrence: &occurrence)
        } else {
            for table in tables { table.view.markMatches(nil, occurrence: &occurrence) }
        }
        guard found != marks, let textLayoutManager else { return }
        for old in marks {
            if let range = textRange(old.range) { textLayoutManager.removeRenderingAttribute(.backgroundColor, for: range) }
        }
        for new in found {
            if let range = textRange(new.range) {
                textLayoutManager.addRenderingAttribute(.backgroundColor, value: new.color, for: range)
            }
        }
        marks = found
        redrawFragments()
    }

    private func matches(
        _ source: NSString, from start: Int, to end: Int, mark: FindHighlight, occurrence: inout Int
    ) -> [Mark] {
        let text = source.substring(with: NSRange(location: start, length: end - start))
        return mark.ranges(in: text).map { match in
            var range = NSRange(match, in: text)
            range.location += start
            if occurrence == mark.active { revealMatch(range) }
            defer { occurrence += 1 }
            return Mark(range: range, color: mark.color(occurrence))
        }
    }

    private func revealMatch(_ range: NSRange) {
        // SwiftUI first pages in the enclosing transcript block and positions the scroll view.
        activeMatch = range
        Task { @MainActor [weak self, weak content] in
            await Task.yield()
            guard let self, window != nil, let content, self.content === content,
                  activeMatch == range else { return }
            scrollToMatch(range)
        }
    }

    /// Distance kept between a match and the edges of the scroll view; clears the floating find bar.
    private static let matchMargin: CGFloat = 64

    /// `scrollRangeToVisible` has no effect inside a SwiftUI scroll view; `scrollToVisible` with the rect scrolls it.
    private func scrollToMatch(_ range: NSRange) {
        guard let range = textRange(range), let textLayoutManager else { return }
        var rect = CGRect.null
        textLayoutManager.enumerateTextSegments(in: range, type: .standard) { _, frame, _, _ in
            rect = rect.union(frame)
            return true
        }
        guard !rect.isNull else { return }
        scrollToVisible(rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y).insetBy(dx: 0, dy: -Self.matchMargin))
    }

    /// Lays out the whole text, so the viewport places every fragment at its final position. TextKit 2 otherwise lays
    /// out only the fragments in the visible rect and places them below an estimate of the text above: in a text view
    /// scrolled partly out of the chat, the visible text sat too high and left empty space at the bottom of the bubble
    /// until scrolling laid out the text above. The cost matches the measurement, which lays out the whole text too.
    private func layOutWholeText() {
        textLayoutManager?.ensureLayout(for: contentStorage.documentRange)
    }

    func recycle() {
        wasStreaming = false
        finishFade()
        setSelectedRange(NSRange(location: 0, length: 0))
        setHoveredLink(nil)
        linkContext = nil
    }

    // MARK: Code blocks

    override var textContainerOrigin: NSPoint {
        NSPoint(x: 0, y: content?.topInset ?? 0)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { layOutWholeText() }
        if !codeBlocks.isEmpty || !tables.isEmpty { needsLayout = true }
    }

    override func layout() {
        let interval = Perf.begin("markdown.text.layout", .markdown)
        super.layout()
        placeCopyButtons()
        placeTables()
        Perf.end(interval, units: textStorage?.length ?? 0)
    }

    private func showCopyButtons() {
        codeBlocks = []
        if content?.fillsWidth == true, let storage = textStorage {
            storage.enumerateAttribute(MarkdownText.codeBlock, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if let block = value as? MarkdownCodeBlock { codeBlocks.append((block, range.location)) }
            }
        }
        while copyButtons.count > codeBlocks.count { copyButtons.removeLast().removeFromSuperview() }
        while copyButtons.count < codeBlocks.count {
            let button = CodeCopyButton()
            addSubview(button)
            copyButtons.append(button)
        }
        for (button, entry) in zip(copyButtons, codeBlocks) { button.source = entry.block.source }
        needsLayout = true
    }

    /// Puts each copy button in the top trailing corner of its code block box.
    private func placeCopyButtons() {
        guard !codeBlocks.isEmpty, let layoutManager = textLayoutManager else { return }
        let documentStart = contentStorage.documentRange.location
        for (button, entry) in zip(copyButtons, codeBlocks) {
            guard let location = contentStorage.location(documentStart, offsetBy: entry.location),
                  let fragment = layoutManager.textLayoutFragment(for: location),
                  let first = fragment.textLineFragments.first else { continue }
            let top = textContainerOrigin.y + fragment.layoutFragmentFrame.minY + first.typographicBounds.minY
                - entry.block.headerHeight
            let size = CodeCopyButton.size
            button.frame = CGRect(x: bounds.width - size - 6, y: top + 3, width: size, height: size)
        }
    }

    // MARK: Tables

    private func showTables() {
        tables.forEach { $0.view.removeFromSuperview() }
        tables = []
        guard let storage = textStorage, let palette else { return }
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let attachment = value as? MarkdownTableAttachment else { return }
            let view = MarkdownTableView(
                table: attachment.table, palette: attachment.placementSecondary ? palette.secondaryText : palette
            )
            view.linkContext = linkContext
            addSubview(view)
            tables.append((view, range.location))
        }
        needsLayout = true
    }

    /// Puts each table view on the frame TextKit reserved for its attachment.
    private func placeTables() {
        guard !tables.isEmpty, let layoutManager = textLayoutManager else { return }
        let documentStart = contentStorage.documentRange.location
        for entry in tables {
            guard let location = contentStorage.location(documentStart, offsetBy: entry.location),
                  let fragment = layoutManager.textLayoutFragment(for: location) else { continue }
            let frame = fragment.frameForTextAttachment(at: location)
            entry.view.frame = frame.offsetBy(
                dx: textContainerOrigin.x + fragment.layoutFragmentFrame.minX,
                dy: textContainerOrigin.y + fragment.layoutFragmentFrame.minY
            ).integral
        }
    }

    // MARK: Selection and copying

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { setSelectedRange(NSRange(location: selectedRange().location, length: 0)) }
        return resigned
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let storage = textStorage else { return super.writeSelection(to: pboard, type: type) }
        let format = TableCopyFormat.current
        let text = selectedRanges.map { range in
            MarkdownSourceWriter.markdown(storage, range: range.rangeValue, tables: format)
        }.joined(separator: "\n")
        return pboard.setString(text, forType: .string)
    }

    func copyAsPlainText(_ sender: Any?) {
        guard let storage = textStorage, selectedRange().length > 0 else { return NSSound.beep() }
        let text = selectedRanges.map { MarkdownPlainTextWriter.plainText(storage, range: $0.rangeValue) }
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Links

    static func fileDestination(_ url: URL, relativeTo directory: URL? = nil) -> URL? {
        if url.isFileURL { return url }
        let destination = url.absoluteString
        guard url.scheme == nil, !destination.hasPrefix("//"), !url.path.isEmpty else { return nil }
        if destination.hasPrefix("/") { return URL(string: "file://" + destination) }
        guard let directory, directory.isFileURL else { return nil }
        return URL(string: destination, relativeTo: directory)?.absoluteURL
    }

    private func destination(of link: Any?) -> URL? {
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return nil }
        return Self.fileDestination(url, relativeTo: linkContext?.directory) ?? url
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        guard let url = destination(of: link) else { return super.clicked(onLink: link, at: charIndex) }
        if url.isFileURL {
            Task {
                do {
                    _ = try await NSWorkspace.shared.open(url, configuration: .init())
                } catch {
                    NSApp.presentError(error)
                }
            }
        } else if let openURL = linkContext?.openURL {
            openURL(url)
        } else {
            super.clicked(onLink: link, at: charIndex)
        }
    }

    // No `super`: it forwards up the responder chain to the enclosing `NSHostingView`, which already receives the move
    // through its own tracking area; forwarding runs SwiftUI hover hit testing twice per move.
    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    private func updateHover(with event: NSEvent) {
        let link = linkRange(at: convert(event.locationInWindow, from: nil))
        setCursor(overLink: link != nil)
        setHoveredLink(link)
    }

    // AppKit sends `cursorUpdate` when the pointer enters the view or the window becomes key; `mouseMoved` covers moves
    // between text and links. The super implementation is skipped: it sets the I-beam even over a link.
    override func cursorUpdate(with event: NSEvent) {
        updateHover(with: event)
    }

    /// Sets the pointing hand over a link and the I-beam elsewhere.
    /// A TextKit 2 text view registers one I-beam cursor rect for its bounds and none for links.
    private func setCursor(overLink: Bool) {
        (overLink ? NSCursor.pointingHand : NSCursor.iBeam).set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHoveredLink(nil)
    }

    private func updateLinkToolTip() {
        toolTip = hoveredLink.flatMap {
            destination(of: textStorage?.attribute(.link, at: $0.location, effectiveRange: nil))?.absoluteString
        }
    }

    /// Underlines the link at `range` (a character range of the storage), removing the underline of the previous one.
    func setHoveredLink(_ range: NSRange?) {
        guard range != hoveredLink, let layoutManager = textLayoutManager else { return }
        if let old = hoveredLink, let textRange = textRange(old) {
            layoutManager.removeRenderingAttribute(MarkdownText.hoverUnderline, for: textRange)
        }
        hoveredLink = range
        updateLinkToolTip()
        if let range, let textRange = textRange(range) {
            layoutManager.addRenderingAttribute(MarkdownText.hoverUnderline, value: palette?.link ?? .linkColor, for: textRange)
        }
        redrawFragments()
    }

    private func redrawFragments() {
        // TextKit 2 draws fragments into descendant views and redraws none of them for a changed rendering attribute;
        // neither `setNeedsDisplay` on the text view nor invalidating layout or rendering attributes reaches them.
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            // Tables draw text of their own and redraw it themselves.
            for subview in view.subviews where !(subview is MarkdownTableView) { redraw(subview) }
        }
        redraw(self)
    }

    /// Character range of the link under `point` (view coordinates), if any.
    func linkRange(at location: CGPoint) -> NSRange? {
        let origin = textContainerOrigin
        let point = CGPoint(x: location.x - origin.x, y: location.y - origin.y)
        guard let layoutManager = textLayoutManager, let storage = textStorage, storage.length > 0,
              let fragment = layoutManager.textLayoutFragment(for: point) else { return nil }
        let frame = fragment.layoutFragmentFrame
        let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        guard let line = fragment.textLineFragments.first(where: { $0.typographicBounds.contains(local) }) else { return nil }
        let inLine = CGPoint(x: local.x - line.typographicBounds.minX, y: local.y - line.typographicBounds.minY)
        let index = line.characterIndex(for: inLine)
        // The index is the nearest caret position; the character under the point starts at or before it.
        let start = line.locationForCharacter(at: index).x
        let hit = inLine.x < start ? index - 1 : index
        guard hit >= line.characterRange.location, hit < NSMaxRange(line.characterRange) else { return nil }
        let documentIndex = contentStorage.offset(from: contentStorage.documentRange.location, to: fragment.rangeInElement.location) + hit
        guard documentIndex >= 0, documentIndex < storage.length else { return nil }
        var effective = NSRange()
        guard storage.attribute(.link, at: documentIndex, longestEffectiveRange: &effective,
                                in: NSRange(location: 0, length: storage.length)) != nil else { return nil }
        return effective
    }

    private func textRange(_ range: NSRange) -> NSTextRange? {
        let documentStart = contentStorage.documentRange.location
        guard let start = contentStorage.location(documentStart, offsetBy: range.location),
              let end = contentStorage.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }
}

/// Layout manager delegate choosing `MarkdownLayoutFragment` for paragraphs with decorations.
/// Stateless, so one instance serves every text view.
private final class MarkdownFragmentProvider: NSObject, NSTextLayoutManagerDelegate, Sendable {
    nonisolated static let shared = MarkdownFragmentProvider()

    nonisolated func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        if let paragraph = textElement as? NSTextParagraph, MarkdownLayoutFragment.decorates(paragraph.attributedString) {
            return MarkdownLayoutFragment(textElement: textElement, range: textElement.elementRange)
        }
        return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
    }
}

/// Paragraph fragment that draws inline code backgrounds and quote bars behind its text and the hovered link underline.
final class MarkdownLayoutFragment: NSTextLayoutFragment {
    static func decorates(_ paragraph: NSAttributedString) -> Bool {
        var found = false
        let whole = NSRange(location: 0, length: paragraph.length)
        paragraph.enumerateAttributes(in: whole) { attributes, _, stop in
            if attributes[MarkdownText.inlineCode] != nil || attributes[MarkdownText.quoteBars] != nil || attributes[.link] != nil
                || attributes[MarkdownText.lineDecoration] != nil || attributes[MarkdownText.codeBlock] != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    override var renderingSurfaceBounds: CGRect {
        // Inline code backgrounds reach past the text by their padding; quote bars sit left of the indented fragment.
        var left = -(MarkdownText.inlineCodePadding + 1)
        if let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0,
           let bars = paragraph.attribute(MarkdownText.quoteBars, at: 0, effectiveRange: nil) as? [CGFloat],
           let outermost = bars.first {
            left = min(left, outermost - layoutFragmentFrame.minX)
        }
        var surface = super.renderingSurfaceBounds.union(CGRect(
            x: left, y: 0, width: layoutFragmentFrame.width - 2 * left, height: layoutFragmentFrame.height
        ))
        if let decoration = lineDecorationArea { surface = surface.union(decoration) }
        if let box = codeBlockArea { surface = surface.union(box.insetBy(dx: -1, dy: -1)) }
        return surface
    }

    /// Part of a code block box behind this paragraph, in fragment coordinates: from the container edge at the block
    /// inset to the trailing container edge; the first paragraph adds the header above its first line, the last the
    /// bottom padding below its last line. Paragraphs between fill their whole fragment, so the parts join.
    private var codeBlockArea: CGRect? {
        guard let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0,
              let block = paragraph.attribute(MarkdownText.codeBlock, at: 0, effectiveRange: nil) as? MarkdownCodeBlock,
              let width = textLayoutManager?.textContainer?.size.width,
              let first = textLineFragments.first, let last = textLineFragments.last else { return nil }
        let edges = paragraph.attribute(MarkdownText.codeBlockEdges, at: 0, effectiveRange: nil) as? Int ?? 0
        let top = edges & 1 != 0 ? first.typographicBounds.minY - block.headerHeight : 0
        let bottom = edges & 2 != 0 ? last.typographicBounds.maxY + MarkdownCodeBlock.bottomPadding : layoutFragmentFrame.height
        return CGRect(x: block.inset - layoutFragmentFrame.minX, y: top, width: width - block.inset, height: bottom - top)
    }

    /// Area of a line decoration: the whole container width over the height of the paragraph, in fragment coordinates.
    private var lineDecorationArea: CGRect? {
        guard let paragraph = (textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0,
              paragraph.attribute(MarkdownText.lineDecoration, at: 0, effectiveRange: nil) != nil,
              let width = textLayoutManager?.textContainer?.size.width else { return nil }
        return CGRect(x: -layoutFragmentFrame.minX, y: 0, width: width, height: layoutFragmentFrame.height)
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        guard let paragraph = (textElement as? NSTextParagraph)?.attributedString else {
            return super.draw(at: point, in: context)
        }
        context.saveGState()
        drawCodeBlock(paragraph, at: point, in: context)
        drawLineDecoration(paragraph, at: point, in: context)
        drawQuoteBars(paragraph, at: point, in: context)
        drawInlineCode(paragraph, at: point, in: context)
        drawHoverUnderline(at: point, in: context)
        context.restoreGState()
        super.draw(at: point, in: context)
    }

    private func drawCodeBlock(_ paragraph: NSAttributedString, at point: CGPoint, in context: CGContext) {
        guard let area = codeBlockArea?.offsetBy(dx: point.x, dy: point.y),
              let block = paragraph.attribute(MarkdownText.codeBlock, at: 0, effectiveRange: nil) as? MarkdownCodeBlock
        else { return }
        let colors = paragraph.attribute(MarkdownText.codeBlockColors, at: 0, effectiveRange: nil) as? MarkdownCodeBlockColors
        let edges = paragraph.attribute(MarkdownText.codeBlockEdges, at: 0, effectiveRange: nil) as? Int ?? 0
        // Open ends reach past the clip, so only the rounded ends and the sides of this part show.
        let radius = MarkdownCodeBlock.cornerRadius
        var box = area
        if edges & 1 == 0 { box.origin.y -= radius; box.size.height += radius }
        if edges & 2 == 0 { box.size.height += radius }
        context.saveGState()
        context.clip(to: area)
        let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.setFillColor((colors?.background ?? .quaternaryLabelColor).cgColor)
        context.addPath(path)
        context.fillPath()
        let lineWidth: CGFloat = 0.5
        context.setStrokeColor((colors?.border ?? .separatorColor).cgColor)
        context.setLineWidth(lineWidth)
        context.addPath(CGPath(
            roundedRect: box.insetBy(dx: lineWidth / 2, dy: lineWidth / 2), cornerWidth: radius - lineWidth / 2,
            cornerHeight: radius - lineWidth / 2, transform: nil
        ))
        context.strokePath()
        context.restoreGState()
        guard edges & 1 != 0, let language = block.language, !language.isEmpty else { return }
        let label = CTLineCreateWithAttributedString(NSAttributedString(string: language, attributes: [
            .font: block.labelFont, .foregroundColor: colors?.label ?? .secondaryLabelColor,
        ]))
        // The context is flipped.
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: area.minX + MarkdownCodeBlock.padding, y: area.minY + MarkdownCodeBlock.labelTop + block.labelFont.ascender
        )
        CTLineDraw(label, context)
        context.restoreGState()
    }

    private func drawQuoteBars(_ paragraph: NSAttributedString, at point: CGPoint, in context: CGContext) {
        guard paragraph.length > 0, let bars = paragraph.attribute(MarkdownText.quoteBars, at: 0, effectiveRange: nil) as? [CGFloat],
              let first = textLineFragments.first, let last = textLineFragments.last else { return }
        // Bars shared with a neighbouring paragraph of the quote run through the spacing between the two, so they join.
        let joinsPrevious = paragraph.attribute(MarkdownText.quoteJoinsPrevious, at: 0, effectiveRange: nil) as? Int ?? 0
        let joinsNext = paragraph.attribute(MarkdownText.quoteJoinsNext, at: 0, effectiveRange: nil) as? Int ?? 0
        let textTop = first.typographicBounds.minY
        let textBottom = last.typographicBounds.minY + last.glyphOrigin.y + lastLineDescent(last)
        let color = paragraph.attribute(MarkdownText.quoteBarColor, at: 0, effectiveRange: nil) as? NSColor ?? .quaternaryLabelColor
        context.setFillColor(color.cgColor)
        // Fragments of one quote are contiguous, so joined bars meet at the fragment edges; joined ends are square.
        let radius: CGFloat = 1.5
        let path = CGMutablePath()
        for (index, x) in bars.enumerated() {
            let joinsUp = index < joinsPrevious, joinsDown = index < joinsNext
            let top = joinsUp ? 0 : textTop
            let bottom = joinsDown ? layoutFragmentFrame.height : textBottom
            let rect = CGRect(x: point.x + x - layoutFragmentFrame.minX, y: point.y + top, width: MarkdownText.quoteBarWidth,
                              height: bottom - top)
            path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
            if joinsUp { path.addRect(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: radius)) }
            if joinsDown { path.addRect(CGRect(x: rect.minX, y: rect.maxY - radius, width: rect.width, height: radius)) }
        }
        // One fill of the union, so overlapping corner patches draw the translucent color once.
        context.addPath(path)
        context.fillPath()
    }

    private func drawLineDecoration(_ paragraph: NSAttributedString, at point: CGPoint, in context: CGContext) {
        guard let area = lineDecorationArea,
              let decoration = paragraph.attribute(MarkdownText.lineDecoration, at: 0, effectiveRange: nil) as? MarkdownLineDecoration,
              let first = textLineFragments.first,
              let font = paragraph.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return }
        context.setFillColor(decoration.background.cgColor)
        context.fill(area.offsetBy(dx: point.x, dy: point.y))
        // Marker centred in the gutter on the baseline of the first line; the context is flipped.
        let marker = CTLineCreateWithAttributedString(NSAttributedString(string: decoration.marker, attributes: [
            .font: font, .foregroundColor: decoration.markerColor,
        ]))
        let width = CTLineGetTypographicBounds(marker, nil, nil, nil)
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(
            x: point.x + area.minX + (decoration.gutter - width) / 2,
            y: point.y + first.typographicBounds.minY + first.glyphOrigin.y
        )
        CTLineDraw(marker, context)
        context.restoreGState()
    }

    private func lastLineDescent(_ line: NSTextLineFragment) -> CGFloat {
        let string = line.attributedString
        guard line.characterRange.length > 0,
              let font = string.attribute(.font, at: line.characterRange.location, effectiveRange: nil) as? NSFont
        else { return 0 }
        return -font.descender
    }

    private func drawInlineCode(_ paragraph: NSAttributedString, at point: CGPoint, in context: CGContext) {
        let whole = NSRange(location: 0, length: paragraph.length)
        var spans: [NSRange] = []
        var color = NSColor.quaternaryLabelColor
        paragraph.enumerateAttribute(MarkdownText.inlineCode, in: whole) { value, range, _ in
            guard let value else { return }
            spans.append(range)
            if let value = value as? NSColor { color = value }
        }
        guard !spans.isEmpty else { return }
        context.setFillColor(color.cgColor)
        let padding = MarkdownText.inlineCodePadding
        for line in textLineFragments {
            let bounds = line.typographicBounds
            for span in spans {
                guard let piece = span.intersection(line.characterRange), piece.length > 0,
                      let font = line.attributedString.attribute(.font, at: piece.location, effectiveRange: nil) as? NSFont
                else { continue }
                let startX = line.locationForCharacter(at: piece.location).x
                var endX = line.locationForCharacter(at: NSMaxRange(piece)).x
                // The last code character carries kerning reserving padding plus a gap; the background ends after the padding.
                if NSMaxRange(piece) == NSMaxRange(span) { endX -= MarkdownText.inlineCodeKern - padding }
                let baseline = bounds.minY + line.glyphOrigin.y
                let rect = CGRect(
                    x: point.x + bounds.minX + startX - padding, y: point.y + baseline - font.ascender - 1,
                    width: endX - startX + padding, height: font.ascender - font.descender + 2
                )
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
            }
        }
        context.fillPath()
    }

    private func drawHoverUnderline(at point: CGPoint, in context: CGContext) {
        guard let layoutManager = textLayoutManager else { return }
        let paragraph = rangeInElement
        var spans: [(range: NSRange, color: NSColor)] = []
        layoutManager.enumerateRenderingAttributes(from: paragraph.location, reverse: false) { manager, attributes, range in
            guard range.location.compare(paragraph.endLocation) == .orderedAscending else { return false }
            if let color = attributes[MarkdownText.hoverUnderline] as? NSColor, let piece = range.intersection(paragraph) {
                let start = manager.offset(from: paragraph.location, to: piece.location)
                spans.append((NSRange(location: start, length: manager.offset(from: piece.location, to: piece.endLocation)), color))
            }
            return true
        }
        for span in spans {
            context.setFillColor(span.color.cgColor)
            for line in textLineFragments {
                guard let piece = span.range.intersection(line.characterRange), piece.length > 0,
                      let font = line.attributedString.attribute(.font, at: piece.location, effectiveRange: nil) as? NSFont
                else { continue }
                let bounds = line.typographicBounds
                // A link wrapping at a space would underline the space at the line end.
                var end = NSMaxRange(piece)
                let characters = line.attributedString.string as NSString
                while end > piece.location, characters.character(at: end - 1) == 0x20 { end -= 1 }
                let startX = line.locationForCharacter(at: piece.location).x
                let endX = line.locationForCharacter(at: end).x
                let thickness = max(font.underlineThickness, 1)
                let y = point.y + bounds.minY + line.glyphOrigin.y - font.underlinePosition
                context.fill(CGRect(x: point.x + bounds.minX + startX, y: y, width: endX - startX, height: thickness))
            }
        }
    }
}

/// Background and gutter marker of one paragraph, drawn by `MarkdownLayoutFragment` across all its wrapped lines.
final class MarkdownLineDecoration: NSObject {
    let marker: String
    let markerColor: NSColor
    /// Width of the gutter the marker is centred in, from the leading edge of the text container.
    let gutter: CGFloat
    let background: NSColor

    init(marker: String, markerColor: NSColor, gutter: CGFloat, background: NSColor) {
        self.marker = marker
        self.markerColor = markerColor
        self.gutter = gutter
        self.background = background
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? MarkdownLineDecoration else { return false }
        return marker == other.marker && markerColor == other.markerColor && gutter == other.gutter && background == other.background
    }

    override var hash: Int { marker.hashValue }
}
