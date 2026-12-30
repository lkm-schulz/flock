import AgentKit
import ClaudeKit
import Foundation
@testable import HerdrViewUI
import SwiftUI
import ThemeKit

/// Screenshots of a chat whose last prompt is a pasted crash log of `lines` lines, bubbles on and off; then a reply of
/// `lines` list items, which a bubble cuts below the glass limit when the reply is taller than the limit.
@MainActor
enum LongPromptShots {
    static func run(directory: URL, lines: Int) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        for bubbles in [true, false] {
            defaults.set(bubbles, forKey: PreferenceKey.chatBubbles)
            let services = SampleChat.services(request: nil, theme: .system, records: records(lines: lines), idle: true)
            services.start()
            let url = directory.appending(path: "long-prompt-\(lines)-\(bubbles ? "bubbles" : "plain").png")
            Snapshot.write(
                ChatView(pane: SampleChat.pane).environment(services),
                size: CGSize(width: 1100, height: 800), dark: false, to: url, settle: .milliseconds(1500)
            )
            print(url.path)
        }
        defaults.set(true, forKey: PreferenceKey.chatBubbles)
        let services = SampleChat.services(request: nil, theme: .system, records: replyRecords(lines: lines), idle: true)
        services.start()
        let url = directory.appending(path: "long-reply-\(lines)-bubbles.png")
        Snapshot.write(
            ChatView(pane: SampleChat.pane).environment(services),
            size: CGSize(width: 1100, height: 800), dark: false, to: url, settle: .milliseconds(2500)
        )
        print(url.path)
        defaults.removeObject(forKey: PreferenceKey.chatBubbles)
    }

    /// A long reply in a message window: at its start (light, and dark at a narrow width), and after ⌘F and typing a
    /// word at both ends of the reply. Prints the scroll offset after typing and after each ⌘G: start, end, start.
    static func messageWindow(directory: URL, lines: Int) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let services = SampleChat.services(request: nil, theme: .system, records: [], idle: true)
        let markdown = "# Build Report\n\nSome **bold** text, a needle and `code`.\n\n| Step | Time |\n| --- | --- |\n| Build | 3 s |\n\n"
            + "```swift\nlet answer = 42\n```\n\n" + (0 ..< lines).map { "- Item \($0)" }.joined(separator: "\n")
            + "\n\n```mermaid\ngraph LR\n  A[Load] --> B[Write]\n```\n\nThe **nee**dle is here."
        let view = MessageDocumentView(document: MessageDocument(text: markdown, title: "Message from Claude", fileExtension: "md", directory: nil))
            .environment(services)
        for (name, width, dark) in [("light", 800.0, false), ("dark-narrow", 380.0, true)] {
            let url = directory.appending(path: "message-window-\(name).png")
            Snapshot.write(view, size: CGSize(width: width, height: 700), dark: dark, to: url, settle: .milliseconds(1000))
            print(url.path)
        }
        let prompt = MessageDocumentView(document: MessageDocument(
            text: "# Verbatim\n- one\n- **two**", title: "Message from You", fileExtension: "txt", directory: nil
        )).environment(services)
        for width in [ChatWidth.narrow, .full] {
            UserDefaults.standard.set(width.rawValue, forKey: PreferenceKey.messageWindowWidth)
            for (name, view) in [("reply", AnyView(view)), ("prompt", AnyView(prompt))] {
                let url = directory.appending(path: "message-window-\(name)-\(width.rawValue).png")
                Snapshot.write(view, size: CGSize(width: 1300, height: 500), dark: false, to: url, settle: .milliseconds(1000))
                print(url.path)
            }
        }
        UserDefaults.standard.removeObject(forKey: PreferenceKey.messageWindowWidth)
        let url = directory.appending(path: "message-window-find.png")
        Snapshot.write(
            view, size: CGSize(width: 800, height: 700), dark: false, to: url, settle: .milliseconds(1500)
        ) { host in
            guard let window = host.window else { return }
            print("⌘F handled: \(press("f", keyCode: 3, in: window))")
            Snapshot.pump(host, for: .milliseconds(500))
            guard let field = window.firstResponder as? NSTextView, field.isFieldEditor else {
                print("find field not focused: \(String(describing: window.firstResponder))")
                return
            }
            field.insertText("needle", replacementRange: field.selectedRange())
            Snapshot.pump(host, for: .milliseconds(700))
            print("scroll offset after typing: \(scrollOffset(in: host))")
            for _ in 0 ..< 2 {
                let before = scrollOffset(in: host)
                _ = press("g", keyCode: 5, in: window)
                let start = ContinuousClock.now
                while scrollOffset(in: host) == before, start.duration(to: .now) < .seconds(5) {
                    Snapshot.pump(host, for: .milliseconds(20))
                }
                print("scroll offset after ⌘G: \(scrollOffset(in: host)), after \(start.duration(to: .now))")
            }
        }
        print(url.path)
    }

    static func press(_ key: String, keyCode: UInt16, in window: NSWindow) -> Bool {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode
        ).map(window.performKeyEquivalent) ?? false
    }

    private static func scrollOffset(in view: NSView) -> CGFloat {
        if let scroll = view as? NSScrollView { return scroll.contentView.bounds.minY }
        return view.subviews.lazy.map(scrollOffset).first { !$0.isNaN } ?? .nan
    }

    private static func log(lines: Int) -> String {
        (0 ..< lines).map { i in
            "\(i)   libswiftCore.dylib            0x000000019a2b\(String(format: "%04x", i)) specialized _assertionFailure(_:_:file:line:flags:) + 244"
        }.joined(separator: "\n")
    }

    private static func records(lines: Int) -> [TranscriptRecord] {
        let now = Date()
        return [
            .entry(TranscriptEntry(id: "u1", timestamp: now.addingTimeInterval(-120), content: .userPrompt(UserPrompt(text: "Why does it crash?")))),
            .entry(TranscriptEntry(id: "a1", timestamp: now.addingTimeInterval(-100), content: .assistantText("Paste the crash log."))),
            .entry(TranscriptEntry(id: "u2", timestamp: now.addingTimeInterval(-60), content: .userPrompt(UserPrompt(text: log(lines: lines))))),
        ]
    }

    private static func replyRecords(lines: Int) -> [TranscriptRecord] {
        let reply = "Every frame of the log, explained:\n\n" + (0 ..< lines).map { "- Frame \($0) calls `_assertionFailure` from the Swift runtime." }.joined(separator: "\n")
        return [
            .entry(TranscriptEntry(id: "u1", timestamp: Date().addingTimeInterval(-60), content: .userPrompt(UserPrompt(text: "Explain every frame.")))),
            .entry(TranscriptEntry(id: "a1", timestamp: Date(), content: .assistantText(reply))),
            .entry(TranscriptEntry(id: "e1", timestamp: Date(), content: .turnEnded(durationMilliseconds: 9000))),
        ]
    }
}
