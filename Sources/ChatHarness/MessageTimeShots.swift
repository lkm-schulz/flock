import AgentKit
import ClaudeKit
import Foundation
@testable import HerdrViewUI
import SwiftUI
import ThemeKit

/// Screenshots of message times per visible `MessageTimeStyle`: bubbles on and off, System theme light and dark. The
/// conversation spans yesterday and today, so both time formats show. A last pair shows the day change: the same chat
/// before and after `NSCalendarDayChanged` with the clock moved to tomorrow.
@MainActor
enum MessageTimeShots {
    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        for style in [MessageTimeStyle.every, .last] {
            defaults.set(style.rawValue, forKey: PreferenceKey.messageTimes)
            for bubbles in [true, false] {
                defaults.set(bubbles, forKey: PreferenceKey.chatBubbles)
                for dark in [false, true] {
                    let services = SampleChat.services(request: nil, theme: .system, records: records, idle: true)
                    services.start()
                    let url = directory.appending(
                        path: "times-\(style.rawValue)-\(bubbles ? "bubbles" : "plain")-\(dark ? "dark" : "light").png"
                    )
                    Snapshot.write(
                        ChatView(pane: SampleChat.pane).environment(services),
                        size: CGSize(width: 1100, height: 800), dark: dark, to: url, settle: .milliseconds(1500)
                    )
                    print(url.path)
                }
            }
        }
        defaults.set(MessageTimeStyle.every.rawValue, forKey: PreferenceKey.messageTimes)
        defaults.set(true, forKey: PreferenceKey.chatBubbles)
        let services = SampleChat.services(request: nil, theme: .system, records: records, idle: true)
        services.start()
        let clock = Clock()
        let urls = Snapshot.writeFrames(
            ChatView(pane: SampleChat.pane).environment(services).modifier(MessageTimeDay(clock: { clock.now })),
            size: CGSize(width: 1100, height: 800), dark: false,
            base: directory.appending(path: "times-day-change"), settle: .milliseconds(1500),
            frames: 2, interval: .milliseconds(800)
        ) {
            clock.now = Date().addingTimeInterval(86400)
            NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        }
        urls.forEach { print($0.path) }
        defaults.removeObject(forKey: PreferenceKey.chatBubbles)
        defaults.removeObject(forKey: PreferenceKey.messageTimes)
    }

    @MainActor private final class Clock {
        var now = Date()
    }

    /// Short turns from yesterday morning to a minute ago: a turn with tools, one without, a long prompt.
    static var records: [TranscriptRecord] {
        let calendar = Calendar.autoupdatingCurrent
        let now = Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))!
        func at(_ day: Date, _ hour: Int, _ minute: Int) -> Date { calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)! }
        var records: [TranscriptRecord] = [.permissionMode(.acceptEdits), .modelUsed(model: "claude-opus-5-5", effort: .high)]
        func entry(_ id: String, _ time: Date, _ content: TranscriptEntry.Content) {
            records.append(.entry(TranscriptEntry(id: id, timestamp: time, content: content)))
        }
        func bash(_ id: String, _ time: Date, _ command: String) {
            entry(id, time, .toolCall(ToolCall(
                id: id, name: "Bash", input: ["command": .string(command)], summary: command, result: ToolResult(content: "ok")
            )))
        }
        entry("u1", at(yesterday, 9, 10), .userPrompt(UserPrompt(text: "Why does the sidebar flicker when a pane closes?")))
        entry("t1", at(yesterday, 9, 10), .thinking(durationMilliseconds: 3100))
        entry("c1", at(yesterday, 9, 11), .toolCall(ToolCall(
            id: "c1", name: "Grep", input: ["pattern": "paneClosed", "path": "Sources"], summary: "paneClosed in Sources",
            result: ToolResult(content: "Sources/HerdrViewUI/Shell/Sidebar.swift:88")
        )))
        entry("a1", at(yesterday, 9, 13), .assistantText(
            "The sidebar rebuilds its whole selection when a pane closes, so the row under the pointer loses its highlight for one frame. Keeping the selection by pane ID fixes it."
        ))
        entry("e1", at(yesterday, 9, 13), .turnEnded(durationMilliseconds: 170_000))
        // Today: two minutes, then thirty minutes apart, ending a minute ago.
        let last = now.addingTimeInterval(-60)
        let t = { (minutes: Double) in last.addingTimeInterval(-minutes * 60) }
        entry("u2", t(38), .userPrompt(UserPrompt(text: "Ship the fix and open a PR.")))
        bash("b1", t(37), "swift build")
        bash("b2", t(36), "swift test")
        bash("b3", t(35), "git push -u origin fix/sidebar-flicker")
        entry("a2", t(34), .assistantText("Pushed `fix/sidebar-flicker`; all 412 tests pass. PR #42 is open against `main`."))
        entry("e2", t(34), .turnEnded(durationMilliseconds: 240_000))
        entry("u3", t(4), .userPrompt(UserPrompt(text: "Thanks. What is left on the list?")))
        entry("a3", t(3), .assistantText("Two items:\n\n- Live reload of the Herdr keymap\n- Split focus cycling with ⌘[ and ⌘]"))
        entry("e3", t(3), .turnEnded(durationMilliseconds: 9000))
        entry("u4", t(1), .userPrompt(UserPrompt(
            text: "Start with the keymap reload. Watch the config file and translate the bindings again when it changes; keep the old keymap when the new file fails to parse."
        )))
        entry("t4", t(0.5), .thinking(durationMilliseconds: 2400))
        entry("a4", last, .assistantText("On it. I'll watch `~/.config/herdr/config.toml` with a file presenter and keep the last good keymap."))
        entry("e4", last, .turnEnded(durationMilliseconds: 60000))
        return records
    }
}
