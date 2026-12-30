import AgentKit
import AppKit
@testable import HerdrViewUI
import SwiftUI
import ThemeKit

/// Markdown renderer screenshots: every element at a narrow width, plain and in a bubble, light and dark.
/// The shots also show a selection from a quoted paragraph through a table and a code block into the last paragraph, made by mouse events
/// sent through the window, and a hovered link; the copied selection is printed. A second pair colors inline code with
/// the System preset color; the user bubble keeps inline code in its text color. `markdown-preset-*` shots show the
/// inline code color of each palette preset on its own background.
@MainActor
enum MarkdownShots {
    static let sample = #"""
        ## Pairing results

        The parser keeps results that arrive early; see [the CommonMark spec](https://spec.commonmark.org) and \
        `TranscriptParser.records(line:)`, then call `Transcript.apply(_ record: TranscriptRecord, into entries: inout [TranscriptEntry])` \
        once per line. Short `x` spans and **bold** or *italic* text stay inline.

        A second paragraph with ~~struck~~ text and inline math $O(n \log n)$ in the middle of a sentence.

        1. Decode each line as JSON first.
        2. Keep `tool_result` content as a single string.
           - Nested point with a [link](https://example.com).
           - Another nested point.
        3. Add a regression test.
        4. ```sh
           swift test --filter TranscriptParserTests
           ```

        > Claude Code writes one JSON object per line; a line never spans records.
        >
        > ```json
        > {"type": "assistant", "message": {"content": []}}
        > ```
        >
        > A second quoted paragraph.

        | Case | Before | After |
        |:--|:--:|--:|
        | Result `after` call | paired | [paired](https://example.com) |
        | Result before call | **dropped** | paired |

        Then pair the results as they arrive:

        ```swift
        let x = pendingResults.removeValue(forKey: call.id)
        func pair() {
            if let result = pendingResults.removeValue(forKey: call.id), result.isError == false, result.content.isEmpty == false { entries.append(result) }
        }
        ```

        A fence without language stays plain; a Python block takes Python keywords and class names only:

        ```
        No results for "Foo" in 3 files, None found, for now
        ```

        ```python
        class Pair(Base):
            def pair(self, items):  # not a swift func
                return None if not items else Result(for_each=True)
        ```

        ````markdown
        ## Install
        > Requires macOS 26.
        - Run `swift build`, then **sign** the *bundle*.
        1. See [the docs](https://example.com/docs).
        ```sh
        # a comment, not a heading
        ```
        ````

        Closing paragraph after the code block.
        """#

    /// Ordered and unordered lists nested both ways; items keep even spacing into and out of the nested lists.
    static let nestedLists = """
        1. First item
           1. Nested a
           2. Nested b
        2. Second item
           - Nested bullet
           - Another bullet
        3. Third item

        - Bullet
          1. Nested one
          2. Nested two
        - Next bullet
        """

    static let diff: [DiffLine] = [
        .init(kind: .context, text: "func pair(_ call: ToolCall) {"),
        .init(kind: .deleted, text: "    let x = pendingResults.removeValue(forKey: call.id)"),
        .init(kind: .inserted, text: "    if let result = pendingResults.removeValue(forKey: call.id), result.isError == false, result.content.isEmpty == false {"),
        .init(kind: .inserted, text: "        entries.append(result)"),
        .init(kind: .inserted, text: "    }"),
        .init(kind: .context, text: "}"),
    ]

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let style = MarkdownStyle(fontSize: 14, codeFontSize: 13, lineSpacing: 3)
        let renderer = TextKitMarkdownRenderer()
        for (dark, codeColor) in [(false, false), (true, false), (false, true), (true, true)] {
            var theme = ThemeKit.Theme.default
            theme.colorInlineCode = codeColor
            let name = "markdown-\(dark ? "dark" : "light")\(codeColor ? "-inline-code" : "")"
            let url = directory.appending(path: "\(name).png")
            let view = HStack(alignment: .top, spacing: 24) {
                renderer.render(sample, style: style).frame(width: 420, alignment: .leading)
                VStack(alignment: .leading, spacing: 16) {
                    renderer.render(sample, style: style).frame(width: 360, alignment: .leading).padding(12)
                        .background(.quaternary, in: .rect(cornerRadius: 12))
                        .markdownForeground(.orange)
                    renderer.render("A secondary note with `code` and a [link](https://example.com).", style: style)
                        .markdownSecondary().frame(width: 360, alignment: .leading)
                    renderer.render("```\nswift build -c release\n```", style: style).frame(width: 360, alignment: .leading)
                    renderer.render(nestedLists, style: style).frame(width: 360, alignment: .leading)
                    DiffView(lines: diff).frame(width: 360)
                    renderer.render("Rename `pendingResults` in the parser.", style: style)
                        .frame(width: 300, alignment: .leading).chatBubble(.user)
                }
            }
            .padding(20)
            .foregroundStyle(Color.primary)
            .environment(\.chatTheme, ChatTheme(theme, scheme: dark ? .dark : .light))
            Snapshot.write(view, size: CGSize(width: 900, height: 1400), dark: dark, to: url, prepare: decorate)
            print(url.path)
        }
        let note = "Rename `pendingResults` in `TranscriptParser` and see the [spec](https://example.com); **bold** text."
        for preset in ThemeKit.Theme.presets where !preset.usesSystemColors {
            for dark in [false, true] {
                var theme = preset
                theme.colorInlineCode = true
                let palette = theme.palette(dark: dark)
                let view = VStack(alignment: .leading, spacing: 12) {
                    ForEach([false, true], id: \.self) { on in
                        renderer.render(note, style: MarkdownStyle(theme: theme)).frame(width: 460, alignment: .leading)
                            .environment(\.chatTheme, ChatTheme(on ? theme : preset, scheme: dark ? .dark : .light))
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .foregroundStyle(Color(palette.foreground))
                .tint(Color(palette.accent))
                .background(Color(palette.background).ignoresSafeArea())
                let url = directory.appending(path: "markdown-preset-\(preset.name.lowercased())-\(dark ? "dark" : "light").png")
                Snapshot.write(view, size: CGSize(width: 500, height: 180), dark: dark, to: url)
                print(url.path)
            }
        }
    }

    /// Drags from the quoted paragraph before the table through the table and the Swift code block into the last
    /// paragraph with mouse events sent through the window, prints the copied selection, and hovers the first link.
    private static func decorate(_ host: NSView) {
        func textViews(_ view: NSView) -> [MarkdownNSTextView] {
            (view as? MarkdownNSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        let views = textViews(host).sorted { $0.convert(CGPoint.zero, to: nil).y > $1.convert(CGPoint.zero, to: nil).y }
        guard let first = views.first, let storage = first.textStorage else { return print("no text view") }
        var link: NSRange?
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            if value != nil { link = range; stop.pointee = true }
        }
        first.setHoveredLink(link)

        let withCode = views.filter { ($0.string as NSString).contains("Then pair") }
            .min { $0.convert(CGPoint.zero, to: nil).x < $1.convert(CGPoint.zero, to: nil).x }
        guard let view = withCode, let window = view.window else { return print("no text view with code") }
        let string = view.string as NSString
        let start = string.range(of: "second quoted").location
        let end = string.range(of: "the code block").location
        guard start != NSNotFound, end != NSNotFound else { return print("selection anchors not found") }
        func point(_ index: Int) -> CGPoint {
            let screen = view.firstRect(forCharacterRange: NSRange(location: index, length: 1), actualRange: nil)
            let rect = window.convertFromScreen(screen)
            return CGPoint(x: rect.minX + 1, y: rect.midY)
        }
        let from = point(start), to = point(end)
        func event(_ type: NSEvent.EventType, _ location: CGPoint) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            )
        }
        // The harness app is never active, and AppKit gives the first click in an inactive app to activation unless the
        // view accepts the first mouse; the text view then gets the click as in the active window of the app.
        acceptFirstMouse()
        let points = [from] + (1 ... 16).map { step in
            let t = CGFloat(step) / 16
            return CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
        }
        for (index, location) in points.enumerated() {
            if let event = event(index == 0 ? .leftMouseDown : .leftMouseDragged, location) { window.sendEvent(event) }
        }
        if let up = event(.leftMouseUp, to) { window.sendEvent(up) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ChatHarness.selection"))
        pasteboard.clearContents()
        _ = view.writeSelection(to: pasteboard, type: .string)
        print("selected \(view.selectedRange()) of \(string.length), first responder: \(window.firstResponder === view), copied:\n---\n\(pasteboard.string(forType: .string) ?? "nil")\n---")
    }

    /// Adds `acceptsFirstMouse(for:)` returning true to `MarkdownNSTextView` only, for this harness process.
    private static func acceptFirstMouse() {
        let selector = #selector(NSView.acceptsFirstMouse(for:))
        guard let method = class_getInstanceMethod(NSView.self, selector) else { return }
        let accept: @convention(block) (AnyObject, NSEvent?) -> Bool = { _, _ in true }
        class_addMethod(MarkdownNSTextView.self, selector, imp_implementationWithBlock(accept), method_getTypeEncoding(method))
    }
}
