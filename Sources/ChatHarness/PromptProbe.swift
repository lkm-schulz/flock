import AgentKit
import AppKit
@testable import HerdrViewUI
import SwiftUI

/// Prompt input checks in an offscreen window of `PromptBar`.
///
/// `stress`: types into the input through key events with spell checking and inline predictions on, mixed with
/// newlines, deletions, select-all deletions and draft changes from SwiftUI (a sent prompt clears the draft), so every
/// SwiftUI update measures the input; an exception from the text system ends the process.
/// Prints whether the text view stayed on TextKit 2.
///
/// `shots`: renders the bar with a one-line draft, several lines, a trailing newline and an overflowing draft, light
/// and dark, and prints the input height against the expected line count.
/// Exits with status 1 when a height differs from the expected one or the scroller state is wrong.
@MainActor
enum PromptProbe {
    private static let offscreen = OffscreenWindows()
    private static let size = CGSize(width: 640, height: 520)

    static func stress(rounds: Int) {
        let model = Model()
        let (window, textView) = open(model: model, dark: false)
        defer { close(window) }
        textView.inlinePredictionType = .yes
        window.makeKey()
        window.makeFirstResponder(textView)
        print("key window: \(window.isKeyWindow), first responder: \(window.firstResponder === textView)")
        let words = SampleWords.list
        var generator = SplitMix(seed: 7)
        var typed = 0
        for round in 0 ..< rounds {
            for _ in 0 ..< 40 {
                let roll = generator.next() % 100
                switch roll {
                case 0 ..< 70:
                    for character in words[Int(generator.next() % UInt64(words.count))] + " " {
                        type(character, in: window)
                        typed += 1
                    }
                case 70 ..< 82: type("\r", modifiers: .shift, in: window)
                case 82 ..< 92: for _ in 0 ..< Int(generator.next() % 6) + 1 { type("\u{7F}", in: window) }
                case 92 ..< 96: model.draft = ""
                case 96 ..< 98:
                    textView.selectAll(nil)
                    type("\u{7F}", in: window)
                default: model.draft = String(repeating: "spelt wrongg line\n", count: Int(generator.next() % 30))
                }
                pump(0.004)
            }
            if round % 5 == 0 {
                print("round \(round): \(typed) keys, \(model.draft.count) characters, height \(textView.enclosingScrollView!.frame.height)")
            }
        }
        print("stress: pass, \(typed) keys; TextKit 2: \(textView.textLayoutManager != nil)")
    }

    static func shots(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cases: [(name: String, text: String, lines: Int?)] = [
            ("queue", "Also check the logs", 1),
            ("one-line", "Fix the failing test", 1),
            ("lines", "First line\nSecond line\nThird line", 3),
            ("trailing-newline", "First line\nSecond line\n", 3),
            ("overflow", (1 ... 60).map { "Line \($0)" }.joined(separator: "\n"), nil),
        ]
        var failures: [String] = []
        for dark in [false, true] {
            for item in cases {
                let model = Model()
                model.draft = item.text
                model.working = item.name == "queue"
                let (window, textView) = open(model: model, dark: dark)
                pump(0.6)
                let lineHeight = NSLayoutManager().defaultLineHeight(for: textView.font!)
                let scroller = textView.enclosingScrollView?.hasVerticalScroller ?? false
                let expected = item.lines.map { (CGFloat($0) * lineHeight).rounded(.up) }
                // The scroll view frame is the height the bar gave the input.
                let height = textView.enclosingScrollView?.frame.height ?? 0
                print("\(item.name) \(dark ? "dark" : "light"): height \(height) expected \(expected.map { "\($0)" } ?? "maximum") scroller \(scroller)")
                if let expected, abs(height - expected) > 0.5 || scroller { failures.append(item.name) }
                if item.lines == nil, !scroller || height < lineHeight * PromptHeightLimit.minimumLines { failures.append(item.name) }
                if textView.textLayoutManager == nil { failures.append("\(item.name): TextKit 1") }
                let url = directory.appending(path: "prompt-\(item.name)-\(dark ? "dark" : "light").png")
                let process = Snapshot.capture(window, to: url)
                process.waitUntilExit()
                print(url.path)
                if item.name == "one-line" {
                    window.makeFirstResponder(textView)
                    textView.moveToEndOfDocument(nil)
                    checkNewlines(textView, failures: &failures)
                }
                close(window)
            }
        }
        if failures.isEmpty {
            print("prompt shots: pass")
        } else {
            print("prompt shots: FAIL \(failures)")
            exit(1)
        }
    }

    private static func checkNewlines(_ textView: NSTextView, failures: inout [String]) {
        guard let scroll = textView.enclosingScrollView else { return failures.append("missing prompt scroll view") }
        // A settled snapshot misses the caret scroll before the field grows.
        for _ in 1 ... 60 {
            textView.insertNewlineIgnoringFieldEditor(nil)
            let immediate = scroll.contentView.bounds.minY
            pump(0.1)
            let settled = scroll.contentView.bounds.minY
            let overflow = max(0, textView.frame.height - scroll.contentView.bounds.height)
            if abs(immediate - overflow) > 0.5 || abs(settled - overflow) > 0.5 {
                failures.append("newline: offset \(immediate) then \(settled), expected \(overflow)")
                return
            }
            if overflow > 0 { return }
        }
        failures.append("newlines did not overflow")
    }

    @MainActor @Observable final class Model {
        var draft = ""
        var working = false
    }

    private struct Bar: View {
        @Bindable var model: Model

        var body: some View {
            VStack {
                Spacer()
                PromptBar(
                    draft: $model.draft, attachments: .constant([]), isWorking: model.working, availableHeight: size.height,
                    commands: [], onQueue: {}, onSend: { model.draft = "" }, onInterrupt: {}, onError: { _ in }
                )
                .padding(16)
            }
            .background(.background)
        }
    }

    private static func open(model: Model, dark: Bool) -> (NSWindow, NSTextView) {
        let window = UnconstrainedWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: Bar(model: model).frame(width: size.width, height: size.height))
        offscreen.adopt(window)
        window.orderFrontRegardless()
        pump(0.3)
        let textView = textView(in: window.contentView!)!
        return (window, textView)
    }

    private static func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.close()
    }

    private static func textView(in view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView { return textView }
        return view.subviews.lazy.compactMap(textView(in:)).first
    }

    private static func type(_ character: Character, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) {
        let characters = String(character)
        let code = keyCodes[character] ?? 0
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ) else { continue }
            // `sendEvent` sets `NSApp.currentEvent`, which the input reads for Shift+Return.
            NSApp.sendEvent(event)
        }
    }

    /// ANSI key codes; the input source translates the key code of a key event again.
    private static let keyCodes: [Character: UInt16] = {
        let letters = "asdfhgzxcv bqweryt"
        var codes: [Character: UInt16] = [:]
        for (index, letter) in letters.enumerated() where letter != " " { codes[letter] = UInt16(index) }
        let more: [Character: UInt16] = [
            "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, ",": 43, ".": 47,
            " ": 49, "\r": 36, "\u{7F}": 51,
        ]
        return codes.merging(more) { $1 }
    }()
}

private enum SampleWords {
    static let list = [
        "the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog", "please", "refactor", "function", "becuase",
        "recieve", "teh", "implementation", "should", "handle", "missing", "glyphs", "layout", "manager", "spelling",
        "prediction", "when", "typing", "into", "prompt", "field", "make", "sure", "it", "works", "thanks", "definately",
    ]
}

/// Deterministic generator, so a crashing sequence repeats.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
