import AgentKit
import ClaudeKit
import Foundation
@testable import HerdrViewUI
import SwiftUI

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
