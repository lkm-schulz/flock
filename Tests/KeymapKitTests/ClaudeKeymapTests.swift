import Foundation
@testable import KeymapKit
import Testing
import TestSupport

private func keys(_ text: String) -> [KeyChord] {
    guard let sequence = ClaudeKeymap.parseKeystrokes(text) else { preconditionFailure("bad keystrokes \(text)") }
    return sequence
}

private let chatContexts: [ClaudeKeyContext] = [.chat, .task, .global]

@Suite struct ChordSequenceMatcherTests {
    private let start = ContinuousClock.now

    @Test func matchesSequencesOfAnyLength() {
        var matcher = ChordSequenceMatcher<String>([(keys("ctrl+x ctrl+k"), "kill"), (keys("ctrl+g"), "editor"),
                                                    (keys("a b c"), "three")])
        #expect(matcher.handle(keys("ctrl+g")[0]) == .matched("editor", sequence: keys("ctrl+g")))
        #expect(matcher.handle(keys("ctrl+x")[0]) == .pending)
        #expect(matcher.handle(keys("ctrl+k")[0]) == .matched("kill", sequence: keys("ctrl+x ctrl+k")))
        #expect(matcher.handle(keys("a")[0]) == .pending)
        #expect(matcher.handle(keys("b")[0]) == .pending)
        #expect(matcher.handle(keys("c")[0]) == .matched("three", sequence: keys("a b c")))
    }

    @Test func unboundAfterPendingCancelsAndUnboundIdlePassesOn() {
        var matcher = ChordSequenceMatcher<String>([(keys("ctrl+x ctrl+k"), "kill")])
        #expect(matcher.handle(keys("ctrl+y")[0]) == .unmatched)
        #expect(matcher.handle(keys("ctrl+x")[0]) == .pending)
        #expect(matcher.handle(keys("q")[0]) == .cancelled)
        #expect(!matcher.isPending)
    }

    @Test func timeoutDropsStalePendingChord() {
        var matcher = ChordSequenceMatcher<String>(
            [(keys("ctrl+x ctrl+k"), "kill"), (keys("ctrl+k"), "single")], timeout: .seconds(3)
        )
        #expect(matcher.handle(keys("ctrl+x")[0], at: start) == .pending)
        #expect(matcher.handle(keys("ctrl+k")[0], at: start + .seconds(4)) == .matched("single", sequence: keys("ctrl+k")))
        #expect(matcher.handle(keys("ctrl+x")[0], at: start) == .pending)
        #expect(matcher.handle(keys("ctrl+k")[0], at: start + .seconds(2)) == .matched("kill", sequence: keys("ctrl+x ctrl+k")))
    }

    @Test func firstBindingOfASequenceWins() {
        var matcher = ChordSequenceMatcher<String>([(keys("ctrl+g"), "first"), (keys("ctrl+g"), "second")])
        #expect(matcher.handle(keys("ctrl+g")[0]) == .matched("first", sequence: keys("ctrl+g")))
    }
}

@Suite struct ClaudeKeymapTests {
    @Test func parsesClaudeKeystrokeSyntax() {
        #expect(ClaudeKeymap.parseKeystrokes("meta+p") == [KeyChord(.character("p"), modifiers: .alt)])
        #expect(ClaudeKeymap.parseKeystrokes("Control+Shift+Escape") == [KeyChord(.esc, modifiers: [.ctrl, .shift])])
        #expect(ClaudeKeymap.parseKeystrokes("ctrl+x ctrl+e") == [
            KeyChord(.character("x"), modifiers: .ctrl), KeyChord(.character("e"), modifiers: .ctrl),
        ])
        #expect(ClaudeKeymap.parseKeystrokes("win+return") == [KeyChord(.enter, modifiers: .cmd)])
        #expect(ClaudeKeymap.parseKeystrokes("pagedown") == [KeyChord(.pageDown)])
        #expect(ClaudeKeymap.parseKeystrokes("ctrl+shift+-") == [KeyChord(.character("-"), modifiers: [.ctrl, .shift])])
        #expect(ClaudeKeymap.parseKeystrokes("hyper+k") == nil)
        #expect(ClaudeKeymap.parseKeystrokes("") == nil)
    }

    @Test func defaultsParseAndCoverRoutedActions() {
        let defaults = ClaudeKeymap.defaults
        #expect(defaults.issues.isEmpty)
        #expect(defaults.sequences(for: .modelPicker, in: chatContexts) == [keys("meta+p")])
        #expect(defaults.sequences(for: .sendNow, in: chatContexts) == [keys("ctrl+enter"), keys("ctrl+x ctrl+s")])
        #expect(defaults.sequences(for: .taskBackground, in: [.task]) == [keys("ctrl+b"), keys("ctrl+x ctrl+b")])
        #expect(defaults.sequences(for: .historyPrevious, in: chatContexts) == [keys("up")])
    }

    @Test func userBlocksMergePerContext() {
        let keymap = ClaudeKeymap(json: """
        {"bindings": [
          {"context": "Chat", "bindings": {
            "ctrl+e": "chat:externalEditor",
            "ctrl+g": null,
            "meta+p": "command:compact",
            "ctrl+x ctrl+e": null
          }},
          {"context": "Scroll", "bindings": {"alt+k": "scroll:lineUp", "wheelup": "scroll:lineUp"}}
        ]}
        """)
        #expect(keymap.issues.isEmpty)
        #expect(keymap.sequences(for: .externalEditor, in: chatContexts) == [keys("ctrl+e")])
        #expect(keymap.sequences(for: .modelPicker, in: chatContexts).isEmpty)
        #expect(keymap.sequences(for: .command("compact"), in: chatContexts) == [keys("meta+p")])
        #expect(ClaudeKeyAction.command("compact").commandName == "compact")
        #expect(keymap.sequences(for: ClaudeKeyAction(rawValue: "scroll:lineUp"), in: [ClaudeKeyContext(rawValue: "Scroll")])
            == [keys("alt+k")])
        // Other contexts keep their defaults.
        #expect(keymap.sequences(for: .interrupt, in: [.global]) == [keys("ctrl+c")])
    }

    @Test func brokenEntriesWarnAndKeepDefaults() {
        let keymap = ClaudeKeymap(json: """
        {"bindings": [
          {"context": "Chat", "bindings": {"hyper+x": "chat:stash", "ctrl+c": "chat:stash", "ctrl+y": "stash", "ctrl+u": 3}},
          {"bindings": {}}
        ]}
        """)
        #expect(keymap.issues.count == 5)
        #expect(keymap.issues.allSatisfy { $0.severity == .warning })
        #expect(keymap.error == nil)
        #expect(keymap.bindings == ClaudeKeymap.defaults.bindings)
    }

    @Test func invalidJSONKeepsFallbackWithError() {
        let good = ClaudeKeymap(json: #"{"bindings": [{"context": "Chat", "bindings": {"ctrl+e": "chat:externalEditor"}}]}"#)
        let broken = ClaudeKeymap(json: #"{"bindings": [ "#, keepingOnSyntaxError: good)
        #expect(broken.bindings == good.bindings)
        #expect(broken.error != nil)
        #expect(ClaudeKeymap(json: #"{"other": 1}"#).error != nil)
    }

    @Test func matcherPrefersEarlierContextAndTimesOutChords() {
        let keymap = ClaudeKeymap(json: #"{"bindings": [{"context": "Global", "bindings": {"meta+p": "command:help"}}]}"#)
        var matcher = keymap.matcher(contexts: chatContexts)
        #expect(matcher.handle(keys("meta+p")[0]) == .matched(.modelPicker, sequence: keys("meta+p")))
        let start = ContinuousClock.now
        #expect(matcher.handle(keys("ctrl+x")[0], at: start) == .pending)
        #expect(matcher.handle(keys("ctrl+e")[0], at: start + .seconds(4)) == .unmatched)
    }
}

@Suite struct FileClaudeKeymapSourceTests {
    @Test func followsFileAndKeepsLastValidOnInvalidJSON() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "claude-keymap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "keybindings.json")
        let elements = Elements(FileClaudeKeymapSource(fileURL: url).keymaps())
        #expect(try await elements.next() == .defaults)

        try Data(#"{"bindings": [{"context": "Chat", "bindings": {"ctrl+e": "chat:externalEditor"}}]}"#.utf8)
            .write(to: url, options: .atomic)
        let good = try #require(try await elements.next())
        #expect(good.sequences(for: .externalEditor, in: [.chat]).contains(keys("ctrl+e")))

        try Data(#"{"bindings": "#.utf8).write(to: url, options: .atomic)
        let broken = try #require(try await elements.next())
        #expect(broken.bindings == good.bindings)
        #expect(broken.error != nil)

        try FileManager.default.removeItem(at: url)
        #expect(try await elements.next() == .defaults)
    }

    @Test func fakeSourceStreamsUpdates() async throws {
        let source = FakeClaudeKeymapSource()
        var iterator = source.keymaps().makeAsyncIterator()
        #expect(try await iterator.next() == .defaults)
        let next = ClaudeKeymap(bindings: [ClaudeKeyBinding(context: .chat, sequence: keys("ctrl+e"), action: .stash)])
        source.send(next)
        #expect(try await iterator.next() == next)
    }
}
