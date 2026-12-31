import AgentKit
import AppKit
import ClaudeKit
import Foundation
import HerdrKit
@testable import FlockUI
import StatuslineKit
import SwiftUI
import Testing

/// As `AgentSession.normalizedPromptText` by default.
private func collapsed(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

struct SlashCompletionTests {
    private let commands = [
        SlashCommandInfo(name: "compact", source: .builtIn),
        SlashCommandInfo(name: "review", description: "Review a pull request", source: .builtIn),
        SlashCommandInfo(name: "plugin:compare", source: .plugin("plugin")),
        SlashCommandInfo(name: "config", source: .builtIn),
        SlashCommandInfo(name: "clear", description: "Compact history away", source: .user),
    ]

    private func query(_ draft: String) -> String? {
        SlashCompletion(in: draft, selection: NSRange(location: draft.utf16.count, length: 0))?.query
    }

    @Test func queryOnlyWhileTypingTheName() {
        #expect(query("/com") == "com")
        #expect(query("please /com") == "com")
        #expect(query("/") == "")
        #expect(query("/compact now") == nil)
        #expect(query("hello") == nil)
    }

    @Test func inlineBoundaries() {
        #expect(query("please\n/plugin:co") == "plugin:co")
        #expect(query("use /") == "")
        #expect(query("see https://example.com/rev") == nil)
        #expect(query("open src/com") == nil)
        #expect(query("open /usr/bin") == nil)
        #expect(SlashCompletion(in: "/com", selection: NSRange(location: 2, length: 2)) == nil)
    }

    @Test func exactPrefixInsideLongerNameDoesNotSubmit() throws {
        let caret = NSRange(location: "please /review".utf16.count, length: 0)
        let partial = try #require(SlashCompletion(in: "please /reviewx later", selection: caret))
        #expect(partial.query == "review")
        #expect(!partial.isAtNameEnd)
        #expect(SlashCompletion(in: "please /review later", selection: caret)?.isAtNameEnd == true)
    }

    @Test func replaceOnlyCommandAtCaret() throws {
        let prefix = "👋 /review then /co"
        for suffix in ["mp now", "mp, please", "mp\nnext"] {
            let draft = prefix + suffix
            let token = try #require(SlashCompletion(in: draft, selection: NSRange(location: prefix.utf16.count, length: 0)))
            #expect(token.query == "co")
            let result = (draft as NSString).replacingCharacters(in: token.range, with: token.replacement(commands[0]))
            #expect(result == "👋 /review then /compact" + suffix.dropFirst(2))
        }
    }

    @Test func rankingPrefixThenNamespaceThenContains() {
        let names = SlashCompletion.matches("com", in: commands).map(\.name)
        #expect(names == ["compact", "plugin:compare", "clear"])
    }

    @Test func inlineSuggestionsExcludeCommandsButKeepSystemSkills() {
        let system = SlashCommandInfo(name: "imagegen", source: .builtIn, supportsInline: true)
        let names = SlashCompletion.matches("", in: commands + [system], inline: true).map(\.name)
        #expect(names == ["plugin:compare", "clear", "imagegen"])
    }

    @Test func emptyQueryKeepsCatalogOrder() {
        #expect(SlashCompletion.matches("", in: commands) == commands)
    }

    @Test func matchingIgnoresCase() {
        #expect(SlashCompletion.matches("REV", in: commands).map(\.name) == ["review"])
    }
}

@MainActor struct SettingMenuTests {
    @Test func secondaryOptionsGoToOtherSubmenu() {
        let options = [
            SettingOption(id: "opus", label: "Opus 5.5"), SettingOption(id: "claude-opus-4-8", label: "Opus 4.8", isSecondary: true),
            SettingOption(id: "sonnet", label: "Sonnet 5.5"),
        ]
        let groups = ChatControls.groupedEntries(AgentSetting(id: .model, label: "Model", options: options, current: "sonnet"))
        #expect(groups.primary.map(\.option.id) == ["opus", "sonnet"])
        #expect(groups.other.map(\.option.id) == ["claude-opus-4-8"])
        #expect(groups.primary.map(\.checked) == [false, true])

        let onlySecondary = AgentSetting(id: .model, label: "Model", options: options.map { var o = $0; o.isSecondary = true; return o })
        #expect(ChatControls.groupedEntries(onlySecondary).primary.count == 3)
        #expect(ChatControls.groupedEntries(onlySecondary).other.isEmpty)
    }

    @Test func appKitMenuNestsOtherOptions() {
        let options = [SettingOption(id: "opus", label: "Opus 5.5"), SettingOption(id: "old", label: "Opus 4.8", isSecondary: true)]
        let items = ChatControls.settingMenuItems(AgentSetting(id: .model, label: "Model", options: options)) { _ in }
        #expect(items.map(\.title) == ["Opus 5.5", "Other"])
        #expect(items.last?.submenu?.items.map(\.title) == ["Opus 4.8"])
    }
}

struct StatusFormatTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func itemPerRunWithIconControlsAndHighestLevel() {
        let snapshot = StatusSnapshot(
            modelDisplayName: "Opus 5.5", effort: .high, contextUsedPercentage: 95, contextTokens: 950_000
        )
        let status = ClaudeSettings.sessionStatus(snapshot, transcriptModel: nil, transcriptEffort: nil, mode: .plan)
        let layout = StatuslineLayout(items: [
            StatuslineItem(.model), .text(" ("), StatuslineItem(.effort, showsIcon: true, joinsPrevious: true), .text(")"),
            StatuslineItem(.permissionMode, showsIcon: true),
            StatuslineItem(.contextTokens), StatuslineItem(.contextUsed, joinsPrevious: true),
        ])
        let items = StatusFormat.items(status, layout: layout, now: now)
        #expect(items.map(\.text) == ["Opus 5.5 (high)", "Plan", "950k95%"])
        #expect(items.map(\.id) == [layout.items[0].id, layout.items[4].id, layout.items[5].id])
        #expect(items.map(\.controls) == [[.setting(.model), .setting(.effort)], [.setting(.mode)], [.conversation]])
        #expect(items.map(\.symbol) == [StatuslineWidget.effort.symbol, "list.bullet.clipboard", nil])
        #expect(items.map(\.level) == [.normal, .normal, .critical])
    }

    @Test func modeItemOffersAdditionalSettingsAndShowsTheirMarkedValue() {
        let mode = AgentSetting(
            id: .mode, label: "Permissions", options: [SettingOption(id: "ask", label: "Ask Before Changes", shortLabel: "Ask")],
            current: "ask"
        )
        var collaboration = AgentSetting(
            id: "collaboration", label: "Mode",
            options: [SettingOption(id: "default", label: "Default"), SettingOption(id: "plan", label: "Plan", style: .plan)],
            current: "default"
        )
        let layout = StatuslineLayout(items: [StatuslineItem(.permissionMode, showsIcon: true)])
        let standard = StatusFormat.items(SessionStatus(settings: [mode, collaboration]), layout: layout, now: now)
        #expect(standard.map(\.text) == ["Ask"])
        #expect(standard.map(\.controls) == [[.setting(.mode), .setting("collaboration")]])
        collaboration.current = "plan"
        let planning = StatusFormat.items(SessionStatus(settings: [mode, collaboration]), layout: layout, now: now)
        #expect(planning.map(\.text) == ["Ask \u{00B7} Plan"])
        #expect(planning.map(\.symbol) == ["list.bullet.clipboard"])
    }

    private func item(_ text: String, controls: [StatusFormat.Control] = []) -> StatusFormat.Item {
        StatusFormat.Item(id: UUID(), text: text, help: text, controls: controls)
    }

    @Test func rowsDropFromTheEndIntoOverflowInLayoutOrder() {
        let items = [item("a"), item("b"), item("c")]
        let rows = StatusFormat.rows(items)
        #expect(rows.map { $0.shown.map(\.text) } == [["a", "b", "c"], ["a", "b"], ["a"]])
        #expect(rows.map { $0.dropped.map(\.text) } == [[], ["c"], ["b", "c"]])
    }

    @Test func rowsKeepControlsAndSkipRowsWithoutChange() {
        let items = [item("plain"), item("model", controls: [.setting(.model)]), item("cost"), item("mode", controls: [.setting(.mode)])]
        let rows = StatusFormat.rows(items)
        #expect(rows.map { $0.shown.map(\.text) } == [["plain", "model", "cost", "mode"], ["plain", "model", "mode"]])
        #expect(rows.map { $0.dropped.map(\.text) } == [[], ["cost"]])
    }

    @Test func rowDroppedLevelIsTheMostUrgentOfTheDroppedItems() {
        var warn = item("warn"), crit = item("crit")
        warn.level = .warning
        crit.level = .critical
        let items = [item("a"), warn, crit, item("d")]
        #expect(StatusFormat.rows(items).map(\.droppedLevel) == [.normal, .normal, .critical, .critical])
        let shownCritical = [crit, warn, item("c")]
        #expect(StatusFormat.rows(shownCritical).map(\.droppedLevel) == [.normal, .normal, .warning])
    }

    @Test func fittingRowIsTheFirstRowAtMostTheAvailableWidth() {
        let items = [item("a"), item("b"), item("c")]
        let rows = StatusFormat.rows(items)
        let widths = Dictionary(uniqueKeysWithValues: zip(items.map(\.id), [CGFloat(100), 50, 30]))
        func fit(_ available: CGFloat) -> Int {
            StatusFormat.fittingRow(rows, itemWidths: widths, gap: 10, overflow: 20, available: available)
        }
        // Rows: a, b, c with 2 gaps = 200; a, b, overflow = 180; a, overflow = 120.
        #expect(fit(.infinity) == 0)
        #expect(fit(200) == 0)
        #expect(fit(199) == 1)
        #expect(fit(180) == 1)
        #expect(fit(179) == 2)
        #expect(fit(10) == 2)
    }

    @Test func fittingRowTakesARowWithAnUnmeasuredItemAsFitting() {
        let items = [item("a"), item("b")]
        let rows = StatusFormat.rows(items)
        #expect(StatusFormat.fittingRow(rows, itemWidths: [:], gap: 10, overflow: 20, available: 0) == 0)
        #expect(StatusFormat.fittingRow(rows, itemWidths: [items[0].id: 500], gap: 10, overflow: 20, available: 0) == 0)
        #expect(StatusFormat.fittingRow([], itemWidths: [:], gap: 10, overflow: 20, available: 0) == 0)
    }

    @Test func rowsOfEmptyLineIsOneEmptyRow() {
        #expect(StatusFormat.rows([]) == [StatusFormat.Row(shown: [], dropped: [])])
    }

    @Test func pullRequestLinksToItsURL() throws {
        var status = SessionStatus()
        let url = try #require(URL(string: "https://github.com/me/app/pull/12"))
        status.pullRequest = PullRequestInfo(number: 12, url: url)
        let items = StatusFormat.items(status, layout: StatuslineLayout(items: [StatuslineItem(.pullRequest)]), now: now)
        #expect(items.map(\.text) == ["#12"])
        #expect(items.first?.link == url)
    }
}

@MainActor struct SpinnerClockTests {
    @Test func runsUntilLastReaderLeaves() async throws {
        let clock = SpinnerClock()
        clock.appear()
        clock.appear()
        clock.disappear()
        let initial = clock.phase
        let deadline = ContinuousClock.now + .seconds(2)
        while clock.phase == initial && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(clock.phase != initial)
        clock.disappear()
        let stopped = clock.phase
        try await Task.sleep(for: .milliseconds(250))
        #expect(clock.phase == stopped)
    }
}

@MainActor struct PromptMotionTests {
    @Test func confirmationContinuesTheSendSpring() throws {
        let elapsed = 0.06
        let remaining = try #require(PromptMotion.remainder(after: elapsed))
        let step = 0.04
        let continued = PromptMotion.spring.value(target: 1.0, initialVelocity: remaining.velocity, time: step)
        let uninterrupted = PromptMotion.spring.value(target: 1.0, time: elapsed + step)
        #expect(abs(1 - remaining.distance * (1 - continued) - uninterrupted) < 0.0001)
        #expect(PromptMotion.remainder(after: 1) == nil)
    }
}

struct PromptReceiptTests {
    private let earlier = ConversationItem(id: "old", content: .userPrompt(UserPrompt(text: "Reply with pong")))

    @Test func earlierPromptWithSameTextDoesNotConfirm() {
        let receipt = PromptReceipt(text: "Reply with pong", files: [], before: [earlier])
        #expect(!receipt.isConfirmed(by: [earlier], normalize: collapsed))
        let landed = ConversationItem(id: "new", content: .userPrompt(UserPrompt(text: "Reply with pong")))
        #expect(receipt.isConfirmed(by: [earlier, landed], normalize: collapsed))
    }

    @Test func otherNewPromptDoesNotConfirm() {
        let receipt = PromptReceipt(text: "first\nsecond", files: [], before: [])
        #expect(!receipt.isConfirmed(by: [ConversationItem(id: "x", content: .userPrompt(UserPrompt(text: "something else")))], normalize: collapsed))
        #expect(receipt.isConfirmed(by: [ConversationItem(id: "y", content: .userPrompt(UserPrompt(text: "first\nsecond")))], normalize: collapsed))
    }

    @Test func pastedPathsBeforeTheTextStillConfirm() {
        let receipt = PromptReceipt(text: "what is this", files: [URL(filePath: "/tmp/a.txt")], before: [])
        let landed = ConversationItem(id: "n", content: .userPrompt(UserPrompt(text: "/tmp/a.txt what is this")))
        #expect(receipt.isConfirmed(by: [landed], normalize: collapsed))
    }

    @Test func slashCommandConfirmsByNameAndArguments() {
        let receipt = PromptReceipt(text: "/model  opus", files: [], before: [])
        #expect(receipt.isConfirmed(by: [ConversationItem(id: "c", content: .slashCommand(SlashCommand("model", arguments: "opus")))], normalize: collapsed))
        #expect(!receipt.isConfirmed(by: [ConversationItem(id: "d", content: .slashCommand(SlashCommand("effort", arguments: "high")))], normalize: collapsed))
    }
}

struct PendingPromptsTests {
    private func prompt(_ id: String, _ text: String) -> ConversationItem {
        ConversationItem(id: id, content: .userPrompt(UserPrompt(text: text)))
    }

    @Test func workingSpaceFollowsIdlePromptThroughConfirmation() {
        var pending = PendingPrompts()
        let send = PromptReceipt(text: "start", files: [], before: [])
        pending.add(send)
        let queued = QueuedPrompt(id: "q", text: send.text, clientID: send.clientID)
        #expect(pending.workingReservation(queued: [queued], lastItem: nil) == nil)
        #expect(pending.workingReservation(queued: [], lastItem: nil) == .pending(send.id.uuidString))
        pending.remove(send.id)
        #expect(pending.workingReservation(queued: [], lastItem: nil) == nil)

        pending.add(send)
        let recorded = prompt("id", send.text)
        pending.reconcile(with: [recorded], normalize: collapsed)
        #expect(pending.workingReservation(queued: [], lastItem: recorded) == .confirmed)
        #expect(pending.workingReservation(queued: [], lastItem: prompt("other", "another")) == nil)
        pending.confirmedStart = nil
        #expect(pending.workingReservation(queued: [], lastItem: recorded) == nil)
    }

    @Test func queuedAndSteeringPromptsNeverReserveWorkingSpace() {
        var pending = PendingPrompts()
        var send = PromptReceipt(text: "continue", files: [], before: [])
        send.submissionState = .queued
        pending.add(send)
        var steer = PromptReceipt(text: "steer", files: [], before: [])
        steer.submissionState = .working
        pending.add(steer)
        #expect(pending.workingReservation(queued: [], lastItem: nil) == nil)
        let recorded = [prompt("q", send.text), prompt("s", steer.text)]
        pending.reconcile(with: recorded, normalize: collapsed)
        #expect(pending.workingReservation(queued: [], lastItem: recorded.last) == nil)
    }

    @Test func followUpAwaitsRecordingOnlyWhenSentFromIdle() {
        let history = [prompt("first", "start")]
        var pending = PendingPrompts()
        let followUp = PromptReceipt(text: "continue", files: [], before: history)
        pending.add(followUp)
        #expect(pending.awaitsTurnStart(queued: []))
        let queue = [QueuedPrompt(id: "q", text: followUp.text, clientID: followUp.clientID)]
        #expect(!pending.awaitsTurnStart(queued: queue))

        var steering = PromptReceipt(text: "steer", files: [], before: history)
        steering.submissionState = .working
        pending.add(steering)
        let recorded = history + [prompt("second", "continue")]
        pending.reconcile(with: recorded, normalize: collapsed)
        #expect(!pending.awaitsTurnStart(queued: []))
    }

    @Test func rapidSendsBeforeActivityUpdateStartOneTurn() {
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "start", files: [], before: []))
        pending.add(PromptReceipt(text: "also", files: [], before: []))
        #expect(pending.awaitsTurnStart(queued: []))
        pending.reconcile(with: [prompt("first", "start")], normalize: collapsed)
        #expect(pending.receipts.map(\.text) == ["also"])
        #expect(pending.workingReservation(queued: [], lastItem: prompt("first", "start")) == .confirmed)
        #expect(!pending.awaitsTurnStart(queued: []))
    }

    @Test func queuedPromptStaysUntilRecorded() {
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "also check tests", files: [], before: [prompt("u", "start")]))
        pending.reconcile(with: [prompt("u", "start")], normalize: collapsed)
        #expect(pending.receipts.map(\.text) == ["also check tests"])
        // Claude Code records a prompt queued mid-turn as a queued_command attachment, parsed to a user prompt.
        pending.reconcile(with: [prompt("u", "start"), prompt("q", "also check tests")], normalize: collapsed)
        #expect(pending.isEmpty)
    }

    @Test func recallTargetsNewestQueuedReceiptAndPreservesFiles() throws {
        var pending = PendingPrompts()
        let first = PromptReceipt(text: "same", files: [], before: [])
        pending.add(first)
        #expect(pending.latestQueued(queued: [], items: []) == nil)
        var last = PromptReceipt(text: "same", files: [URL(filePath: "/tmp/image.png")], before: [])
        last.submissionState = .queued
        pending.add(last)
        let target = try #require(pending.latestQueued(queued: [], items: []))
        #expect(target.clientID == last.clientID)
        var draft = PromptDrafts.Draft()
        pending.restore(target, into: &draft)
        #expect(draft.attachments == last.files)
        #expect(pending.receipts == [first])
    }

    @Test func editRestoresOnlySelectedQueuedMessageBeforeDraft() throws {
        var pending = PendingPrompts()
        for index in 0..<3 {
            var receipt = PromptReceipt(text: "same", files: [URL(filePath: "/tmp/\(index).png")], before: [])
            receipt.submissionState = .queued
            pending.add(receipt)
        }
        let original = pending.receipts
        let entry = pending.entries(queued: [], items: [])[1]
        let target = try #require(pending.submission(for: entry))
        let existing = URL(filePath: "/tmp/draft.png")
        var draft = PromptDrafts.Draft(text: "draft", attachments: [existing])
        pending.restore(target, into: &draft)
        #expect(draft.text == "same\ndraft")
        #expect(draft.attachments == original[1].files + [existing])
        #expect(pending.receipts == [original[0], original[2]])
    }

    @Test func dismissTargetsOneOfThreeIdenticalQueuedMessages() throws {
        var pending = PendingPrompts()
        for _ in 0..<3 {
            var receipt = PromptReceipt(text: "same", files: [], before: [])
            receipt.submissionState = .queued
            pending.add(receipt)
        }
        let original = pending.receipts
        let target = try #require(pending.entries(queued: [], items: [])[1].queuedClientID)
        pending.dismiss(clientID: target)
        #expect(pending.receipts == [original[0], original[2]])
    }

    @Test func localQueueRestoresAttachmentsAfterReopeningChat() throws {
        let files = [URL(filePath: "/tmp/shot.png")]
        let queue = [QueuedPrompt(id: "q", text: "look", clientID: "original", files: files)]
        let prompt = try #require(PendingPrompts().latestQueued(queued: queue, items: []))
        #expect(prompt == PromptSubmission(text: "look", files: files, clientID: "original"))
    }

    @Test func listedAttachmentCanBeDismissedWithoutLocalFiles() {
        let pending = PendingPrompts()
        let queue = [QueuedPrompt(id: "q", text: "", clientID: "client", fileCount: 1)]
        #expect(pending.entries(queued: queue, items: []).first?.queuedClientID == "client")
        #expect(pending.latestQueued(queued: queue, items: []) == nil)
    }

    @Test func recallSkipsStartedQueueEntries() {
        let pending = PendingPrompts()
        let queue = [QueuedPrompt(id: "q", text: "queued", clientID: "client")]
        #expect(pending.latestQueued(queued: queue, items: [])?.clientID == "client")
        var started = UserPrompt(text: "queued")
        started.clientID = "client"
        let item = ConversationItem(id: "u", content: .userPrompt(started))
        #expect(pending.latestQueued(queued: queue, items: [item]) == nil)
    }

    @Test func recallTakesAllQueuedPromptsJoinedOldestFirst() {
        var pending = PendingPrompts()
        for text in ["queued alpha", "queued beta"] {
            var receipt = PromptReceipt(text: text, files: [], before: [])
            receipt.submissionState = .queued
            pending.add(receipt)
        }
        #expect(pending.recallQueued(working: false) == nil)
        #expect(pending.receipts.count == 2)
        #expect(pending.recallQueued(working: true) == "queued alpha\nqueued beta")
        #expect(pending.isEmpty)
        #expect(pending.recallQueued(working: true) == nil)
    }

    /// Codex: the agent queue lists the prompt with the client id of its receipt; the drained prompt carries that id.
    @Test func agentQueueShowsReceiptsByClientIDAndDrainConfirmsByClientID() {
        var pending = PendingPrompts()
        let mine = PromptReceipt(text: "also check tests", files: [], before: [])
        let unlisted = PromptReceipt(text: "and the docs", files: [], before: [])
        pending.add(mine)
        pending.add(unlisted)
        let queued = [
            QueuedPrompt(id: "q0", text: "from the CLI"),
            QueuedPrompt(id: "q1", text: "also check tests", clientID: mine.clientID),
        ]
        #expect(pending.entries(queued: queued, items: []) == [
            PendingPromptEntry(id: "queued:q0", text: "from the CLI", fileCount: 0, isListed: true, queuedClientID: nil),
            PendingPromptEntry(id: mine.id.uuidString, text: "also check tests", fileCount: 0, isListed: true, queuedClientID: mine.clientID),
            PendingPromptEntry(id: unlisted.id.uuidString, text: "and the docs", fileCount: 0, isListed: false, queuedClientID: nil),
        ])
        // A prompt with the same text but another client id (typed in the TUI) confirms nothing.
        let typed = ConversationItem(id: "t", content: .userPrompt(UserPrompt(parts: [.typed("also check tests")], clientID: "tui")))
        pending.reconcile(with: [typed], normalize: collapsed)
        #expect(pending.receipts.count == 2)
        // The drained entry starts a turn whose prompt carries the client id, before the queue reads empty.
        let drained = ConversationItem(id: "m", content: .userPrompt(UserPrompt(parts: [.typed("also check tests (edited by a hook)")], clientID: mine.clientID)))
        #expect(pending.entries(queued: queued, items: [typed, drained]).map(\.id) == ["queued:q0", unlisted.id.uuidString])
        pending.reconcile(with: [typed, drained], normalize: collapsed)
        #expect(pending.receipts.map(\.id) == [unlisted.id])
    }

    @Test func recallLeavesSteeredMessagesInFlight() {
        var pending = PendingPrompts()
        let mine = PromptReceipt(text: "mine", files: [], before: [])
        pending.add(mine)
        var steer = PromptReceipt(text: "in flight", files: [], before: [])
        steer.submissionState = .working
        pending.add(steer)
        let queued = [QueuedPrompt(id: "q0", text: "from the CLI"), QueuedPrompt(id: "q1", text: "mine", clientID: mine.clientID)]
        #expect(pending.recallQueued(working: true, queued: [QueuedPrompt(id: "q2", text: "image", fileCount: 1)]) == nil)
        #expect(pending.recallQueued(working: true, queued: queued) == "from the CLI\nmine")
        #expect(pending.receipts == [steer])
    }

    @Test func recallLeavesQueuedPromptsWithFiles() {
        var pending = PendingPrompts()
        var text = PromptReceipt(text: "text", files: [], before: [])
        var image = PromptReceipt(text: "look", files: [URL(filePath: "/tmp/shot.png")], before: [])
        text.submissionState = .queued
        image.submissionState = .queued
        pending.add(text)
        pending.add(image)
        #expect(pending.recallQueued(working: true) == nil)
        #expect(pending.receipts.count == 2)
    }

    @Test func oneRecordConfirmsOneOfTwoEqualSends() {
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "again", files: [], before: []))
        pending.add(PromptReceipt(text: "again", files: [], before: []))
        pending.reconcile(with: [prompt("a", "again")], normalize: collapsed)
        #expect(pending.receipts.count == 1)
        pending.reconcile(with: [prompt("a", "again")], normalize: collapsed)
        #expect(pending.receipts.count == 1)
        pending.reconcile(with: [prompt("a", "again"), prompt("b", "again")], normalize: collapsed)
        #expect(pending.isEmpty)
    }

    @Test func withdrawnDraftPreservesNewEditsAndAttachments() {
        var pending = PendingPrompts()
        let file = URL(filePath: "/tmp/image.png")
        let receipt = PromptReceipt(text: "original", files: [file], before: [])
        pending.add(receipt)
        let next = PromptReceipt(text: "next", files: [], before: [])
        pending.add(next)
        let other = URL(filePath: "/tmp/second.png")
        var draft = PromptDrafts.Draft(text: "typing", attachments: [other])
        let prompt = PromptSubmission(text: receipt.text, files: receipt.files, clientID: receipt.clientID)
        pending.restore(prompt, into: &draft)
        #expect(pending.receipts == [next])
        #expect(draft.text == "original\ntyping")
        #expect(draft.attachments == [file, other])
    }

    @Test func escapeWithdrawsSentPromptUntilReply() {
        let earlier = [prompt("u", "earlier"), ConversationItem(id: "a", content: .assistantText("done"))]
        var pending = PendingPrompts()
        #expect(!pending.awaitsReply(in: earlier))
        pending.add(PromptReceipt(text: "write a story", files: [], before: earlier))
        #expect(pending.awaitsReply(in: earlier))
        let recorded = earlier + [prompt("p", "write a story")]
        pending.reconcile(with: recorded, normalize: collapsed)
        #expect(pending.isEmpty)
        #expect(pending.awaitsReply(in: recorded))
        #expect(!pending.awaitsReply(in: recorded + [ConversationItem(id: "t", content: .reasoning(Reasoning(durationMilliseconds: 900)))]))
        #expect(!pending.awaitsReply(in: recorded + [ConversationItem(id: "r", content: .assistantText("Once"))]))
        // The chat hides a withdrawn prompt; the prompt before it was not sent from this chat.
        #expect(!pending.awaitsReply(in: earlier))
    }

    @Test func promptTypedInTerminalIsNoWithdrawal() {
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "from the app", files: [], before: []))
        let entries = [prompt("p", "from the app")]
        pending.reconcile(with: entries, normalize: collapsed)
        #expect(!pending.awaitsReply(in: entries + [ConversationItem(id: "r", content: .assistantText("ok")), prompt("q", "typed")]))
    }

    @Test func withdrawRemovesOneReceiptIgnoringWrap() {
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "a long prompt that wraps", files: [], before: []))
        pending.add(PromptReceipt(text: "a long prompt that wraps", files: [], before: []))
        pending.withdraw("a long prompt\nthat wraps")
        #expect(pending.receipts.count == 1)
        pending.withdraw("other")
        #expect(pending.receipts.count == 1)
    }

    /// Herdr pastes the prompt, so Claude Code wraps it in `pasted_content` tags; an attached image becomes a
    /// placeholder plus an image block (shape of Claude Code 2.1.326 records).
    @Test func pastedPromptWithImageConfirms() {
        let lines = [
            #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Image #13]\n\n<pasted_content id=\"7d19\">\nfirst line\n\nsecond  line\n</pasted_content id=\"7d19\">\n"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]},"uuid":"u1"}"#,
            #"{"type":"attachment","attachment":{"type":"queued_command","prompt":[{"type":"text","text":"[Image #15] <pasted_content id=\"7d19\">\nqueued\ntext\n</pasted_content id=\"7d19\">"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}],"commandMode":"prompt","origin":{"kind":"human"}},"uuid":"q1"}"#,
        ]
        let entries = Transcript(records: lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) }).entries
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "first line\n\nsecond  line", files: [URL(filePath: "/tmp/shot.png")], before: []))
        pending.add(PromptReceipt(text: "queued\ntext", files: [URL(filePath: "/tmp/shot.png")], before: []))
        pending.reconcile(with: ClaudeConversation.items(entries), normalize: collapsed)
        #expect(pending.isEmpty)
    }

    /// `/clear` queued mid-turn runs once the turn ends; Claude Code records the command only as the first records of
    /// the transcript of the new session (shape of Claude Code 2.1.326), which the chat follows with the same receipts.
    @Test func clearConfirmsFromTranscriptOfNewSession() {
        let old = [prompt("u", "write a story"), prompt("v", "/clear")]
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "/clear", files: [], before: old))
        pending.reconcile(with: old, normalize: collapsed)
        #expect(pending.receipts.map(\.text) == ["/clear"])
        let lines = [
            #"{"type":"user","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>The command below was run directly in Claude Code.</local-command-caveat>"},"uuid":"c0"}"#,
            #"{"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>\n            <command-message>clear</command-message>\n            <command-args></command-args>"},"uuid":"c1"}"#,
            #"{"type":"system","subtype":"local_command","content":"<local-command-stdout></local-command-stdout>","uuid":"c2"}"#,
        ]
        let fresh = Transcript(records: lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) }).entries
        #expect(fresh.map(\.content) == [.slashCommand(name: "/clear", arguments: "")])
        pending.reconcile(with: ClaudeConversation.items(fresh), normalize: collapsed)
        #expect(pending.isEmpty)
    }

    /// Claude Code 2.1.327 records a local command (`/rename`, `/model`, `/diff`) as two `local_command` system records,
    /// the command line and its output, without a user record.
    @Test func localCommandConfirmsFromSystemRecord() {
        let lines = [
            #"{"type":"system","subtype":"local_command","content":"<command-name>/rename</command-name>\n            <command-message>rename</command-message>\n            <command-args>ui-rework</command-args>","uuid":"r1","commandRun":{"command":"rename","args":"ui-rework"}}"#,
            #"{"type":"system","subtype":"local_command","content":"<local-command-stdout>Session renamed to: ui-rework</local-command-stdout>","uuid":"r2","commandRun":{"command":"rename","args":"ui-rework"}}"#,
        ]
        let entries = Transcript(records: lines.flatMap { TranscriptParser.records(line: Data($0.utf8)) }).entries
        #expect(entries.map(\.content) == [
            .slashCommand(name: "/rename", arguments: "ui-rework"),
            .commandOutput(StyledText(ansi: "Session renamed to: ui-rework")),
        ])
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "/rename ui-rework", files: [], before: []))
        pending.reconcile(with: ClaudeConversation.items(entries), normalize: collapsed)
        #expect(pending.isEmpty)
    }

    @Test func laterSendKeepsOrderAndEarlierRecordConfirmsNothingNew() {
        var pending = PendingPrompts()
        pending.add(PromptReceipt(text: "first", files: [], before: []))
        pending.add(PromptReceipt(text: "second", files: [], before: []))
        pending.reconcile(with: [prompt("s", "second")], normalize: collapsed)
        #expect(pending.receipts.map(\.text) == ["first"])
    }
}

struct PromptHeightLimitTests {
    @Test func defaultUsesUpperBoundWithThreeLineFloor() {
        let limit = PromptHeightLimit()
        #expect(limit.maximum(available: 1000, lineHeight: 18) == 750)
        #expect(limit.maximum(available: 60, lineHeight: 18) == 54)
    }

    @Test func shortDragBelowMinimumKeepsSavedLimit() {
        let limit = PromptHeightLimit(fraction: 0.6)
        let preview = limit.dragged(from: 28, by: -2, available: 1000, lineHeight: 18)
        #expect(preview.height == 30)
        #expect(preview.limit == limit)
        #expect(limit.dragged(from: 28, by: 2, available: 1000, lineHeight: 18).limit == limit)
        #expect(limit.dragged(from: 28, by: -172, available: 1000, lineHeight: 18).limit.fraction == 0.2)
    }

    @Test func dragUpRaisesFractionWithinRange() {
        let limit = PromptHeightLimit()
        #expect(limit.dragged(from: 400, by: -100, available: 1000, lineHeight: 18).limit.fraction == 0.5)
        #expect(limit.dragged(from: 400, by: -900, available: 1000, lineHeight: 18).limit.fraction == PromptHeightLimit.fractionRange.upperBound)
        #expect(limit.dragged(from: 400, by: 900, available: 1000, lineHeight: 18).limit.fraction == PromptHeightLimit.fractionRange.lowerBound)
        #expect(limit.dragged(from: 400, by: 10, available: 0, lineHeight: 18).limit == limit)
    }

    @Test func heightFollowsContentUpToMaximum() {
        #expect(PromptHeightLimit.height(used: 0, lineHeight: 18, maximum: 400) == 18)
        #expect(PromptHeightLimit.height(used: 90.2, lineHeight: 18, maximum: 400) == 91)
        #expect(PromptHeightLimit.height(used: 900, lineHeight: 18, maximum: 400) == 400)
    }
}

@MainActor struct PromptTextMeasureTests {
    private func textView(_ text: String) -> NSTextView {
        let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 10))
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.font = .systemFont(ofSize: 13)
        view.string = text
        return view
    }

    @Test func countsLinesIncludingEmptyLastLineAndStaysOnTextKit2() throws {
        let line = PromptTextMeasure.lineHeight(of: .systemFont(ofSize: 13))
        let cases: [(String, CGFloat)] = [("", 1), ("one", 1), ("one\ntwo", 2), ("one\n", 2), ("one\ntwo\n\n", 4)]
        for (text, lines) in cases {
            let view = textView(text)
            #expect(try #require(PromptTextMeasure.contentHeight(of: view)) == lines * line, "\(text.debugDescription)")
            #expect(view.textLayoutManager != nil)
        }
    }

    @Test func shrinksWhenTextShrinks() throws {
        let view = textView(String(repeating: "line\n", count: 20))
        let tall = try #require(PromptTextMeasure.contentHeight(of: view))
        view.string = "line"
        #expect(try #require(PromptTextMeasure.contentHeight(of: view)) < tall)
    }

    @Test func waitsForEditToFinish() throws {
        let view = textView("one")
        let storage = try #require(view.textContentStorage)
        storage.performEditingTransaction {
            view.textStorage?.append(NSAttributedString(string: "\ntwo"))
            #expect(PromptTextMeasure.contentHeight(of: view) == nil)
        }
        #expect(PromptTextMeasure.contentHeight(of: view) != nil)
    }
}
