import AgentKit
import Foundation
import HerdrKit
@testable import HerdrViewUI
import Synchronization
import Testing
import TestSupport

@MainActor @Suite struct ChatFeedsTests {
    private let a = CountingSession(FakeAgentSession(id: AgentSessionID(kind: "fake", value: "a")))
    private let b = CountingSession(FakeAgentSession(id: AgentSessionID(kind: "fake", value: "b")))
    private let c = CountingSession(FakeAgentSession(id: AgentSessionID(kind: "fake", value: "c")))

    private func feeds(
        capacity: Int = 6, idleExpiry: Duration = .seconds(600), batchInterval: Duration = .milliseconds(100)
    ) -> ChatFeeds {
        ChatFeeds(capacity: capacity, idleExpiry: idleExpiry, batchInterval: batchInterval)
    }

    private func shell(_ id: String, _ state: BackgroundShell.State) -> BackgroundShell {
        BackgroundShell(id: id, entryID: "e-\(id)", taskID: id, title: "swift test", state: state)
    }

    private func status(version: String) -> SessionStatus {
        var status = SessionStatus()
        status.version = version
        return status
    }

    @Test func cachedBlocksMatchReconstructionAcrossStreamChanges() async throws {
        let feed = feeds(batchInterval: .zero).open(a)
        try await eventually { feed.loaded }
        let live = ConversationItem(id: "live", content: .assistantText("A"), isProvisional: true)
        let saved = ConversationItem(id: "saved", content: .assistantText("B"))
        let updates: [ConversationUpdate] = [
            .upsert([live, saved]),
            .appendText(itemID: live.id, part: .assistantText, text: "1"),
            .appendText(itemID: saved.id, part: .assistantText, text: "2"),
            .remove([live.id]),
            .reset([saved, live], isComplete: true),
            .upsert([ConversationItem(id: live.id, content: .assistantText("final"))]),
        ]
        for update in updates {
            let before = feed.appliedBatches
            a.fake.send(update)
            try await eventually { feed.appliedBatches > before }
            let items = feed.conversation.items
            #expect(feed.provisionalReplies == ConversationTurns.provisionalReplies(items))
            #expect(feed.blocks(running: true, replaced: []) == ConversationTurns.blocks(items, isWorking: true))
            #expect(feed.blocks(running: false, replaced: [saved.id]) ==
                ConversationTurns.blocks(items.filter { $0.id != saved.id }, isWorking: false))
            #expect(feed.blocks(running: true, replaced: []) == ConversationTurns.blocks(items, isWorking: true))
        }
    }

    @Test func subagentCompletionRegroupsCachedBlocks() async throws {
        let feed = feeds(batchInterval: .zero).open(a)
        try await eventually { feed.loaded }
        let call = ToolUse(id: "tool", name: "Agent", kind: .subagent(SubagentCall()))
        let item = ConversationItem(id: "entry", content: .tool(call))
        a.fake.send(.reset([item], isComplete: true))
        try await eventually { feed.conversation.items == [item] }
        let before = feed.blocks(running: false, replaced: [])
        a.fake.send(.subagents([Subagent(id: "tool", entryID: item.id, description: "Review", state: .completed)]))
        try await eventually { feed.conversation.subagents.first?.isFinished == true }
        let after = feed.blocks(running: false, replaced: [])
        #expect(after != before)
        #expect(after == ConversationTurns.blocks([item], isWorking: false, finishedSubagents: [item.id]))
    }

    @Test func runningShellsFollowShellChanges() async throws {
        let feed = feeds().open(a)
        try await eventually { feed.loaded }
        #expect(feed.runningShells.isEmpty)
        a.fake.send(.backgroundShells([shell("b1", .running), shell("b2", .completed)]))
        try await eventually { feed.runningShells.map(\.taskID) == ["b1"] }
        a.fake.send(.backgroundShells([shell("b1", .completed)]))
        try await eventually { feed.runningShells.isEmpty }
    }

    @Test func viewsOfOneSessionShareOneSubscription() async throws {
        let feeds = feeds()
        let first = feeds.open(a)
        let second = feeds.open(a)
        #expect(first === second)
        try await eventually { first.loaded }
        #expect(a.subscriptions == 1)
    }

    @Test func hiddenFeedKeepsFollowingAndReopensWithoutReading() async throws {
        let feeds = feeds()
        let feed = feeds.open(a)
        try await eventually { feed.loaded }
        feeds.close(feed)
        a.fake.send(.title("While hidden"))
        try await eventually { feed.conversation.title == "While hidden" }
        #expect(feeds.open(a) === feed)
        #expect(a.subscriptions == 1)
    }

    @Test func evictsLeastRecentlyHiddenBeyondCapacity() async throws {
        let feeds = feeds(capacity: 1)
        let first = feeds.open(a)
        try await eventually { first.loaded }
        feeds.close(first)
        feeds.close(feeds.open(b))
        #expect(feeds.sessions == [b.id])
        try await eventually { a.active == 0 }
        let reopened = feeds.open(a)
        #expect(reopened !== first)
        try await eventually { reopened.loaded }
        #expect(a.subscriptions == 2)
    }

    @Test func shownFeedIsNeverEvicted() {
        let feeds = feeds(capacity: 0)
        let shown = feeds.open(a)
        feeds.close(feeds.open(b))
        #expect(feeds.sessions == [a.id])
        #expect(feeds.feed(for: a.id) === shown)
    }

    @Test func idleHiddenFeedExpires() async throws {
        let feeds = feeds(idleExpiry: .milliseconds(50))
        feeds.close(feeds.open(a))
        try await eventually { feeds.sessions.isEmpty }
    }

    @Test func reopenCancelsExpiry() async throws {
        let feeds = feeds(idleExpiry: .milliseconds(50))
        let feed = feeds.open(a)
        feeds.close(feed)
        _ = feeds.open(a)
        try await Task.sleep(for: .milliseconds(200))
        #expect(feeds.feed(for: a.id) === feed)
    }

    @Test func statusFollowedOnlyWhileShown() async throws {
        let feeds = feeds()
        a.fake.setStatus(status(version: "shown"))
        let feed = feeds.open(a)
        try await eventually { feed.status?.version == "shown" }
        feeds.close(feed)
        a.fake.setStatus(status(version: "hidden"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(feed.status?.version == "shown")
        _ = feeds.open(a)
        try await eventually { feed.status?.version == "hidden" }
    }

    @Test func requestsFollowedOnlyWhileShown() async throws {
        let feeds = feeds()
        let feed = feeds.open(a)
        try await eventually { feed.loaded }
        feeds.close(feed)
        let subject = Approval.Subject.tool(name: "WebFetch", kind: .other, summary: "Fetch", input: .null)
        a.fake.add(AgentRequest(id: "q1", session: a.id, created: Date(), kind: .approval(Approval(subject: subject, options: []))))
        try await Task.sleep(for: .milliseconds(100))
        #expect(feed.requests.isEmpty)
        _ = feeds.open(a)
        try await eventually { feed.requests.map(\.id) == ["q1"] }
    }

    /// Live text and compaction arrive in the conversation stream, so a hidden feed keeps them current.
    @Test func hiddenFeedFollowsLiveTextAndCompaction() async throws {
        let feeds = feeds()
        let feed = feeds.open(a)
        try await eventually { feed.loaded }
        let live = ConversationItem(id: "m", content: .assistantText("Stream"), isProvisional: true)
        a.fake.send(.upsert([live]))
        try await eventually { feed.conversation.items.count == 1 }
        feeds.close(feed)
        a.fake.send(.appendText(itemID: "m", part: .assistantText, text: "ing"))
        a.fake.send(.compacting(Compacting(trigger: .manual, started: Date())))
        try await eventually { feed.conversation.compacting != nil }
        #expect(feed.conversation.items.first?.content == .assistantText("Streaming"))
        #expect(feeds.open(a) === feed)
        #expect(a.subscriptions == 1)
    }

    /// A stream of deltas changes the conversation once per batch interval, not once per delta.
    @Test func burstOfUpdatesAppliesInFewBatches() async throws {
        let feed = feeds(batchInterval: .milliseconds(200)).open(a)
        try await eventually { feed.loaded }
        a.fake.send(.upsert([ConversationItem(id: "m", content: .assistantText(""), isProvisional: true)]))
        try await eventually { feed.conversation.items.count == 1 }
        let before = feed.appliedBatches
        for index in 0..<50 { a.fake.send(.appendText(itemID: "m", part: .assistantText, text: "\(index) ")) }
        let text = (0..<50).map { "\($0) " }.joined()
        try await eventually { feed.conversation.items.first?.content == .assistantText(text) }
        #expect(feed.appliedBatches - before <= 2)
    }

    /// The first delta after a quiet interval shows at once; one within the interval waits for its end.
    @Test func deltaWithinIntervalWaitsForItsEnd() async throws {
        let feed = feeds(batchInterval: .seconds(60)).open(a)
        try await eventually { feed.loaded }
        a.fake.send(.upsert([ConversationItem(id: "m", content: .assistantText("A"), isProvisional: true)]))
        try await eventually { feed.conversation.items.count == 1 }
        a.fake.send(.appendText(itemID: "m", part: .assistantText, text: "B"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(feed.conversation.items.first?.content == .assistantText("A"))
    }

    /// Updates other than deltas (history pages, new items) apply at once within the interval, with the waiting deltas.
    @Test func nonDeltaWithinIntervalAppliesAtOnce() async throws {
        let feed = feeds(batchInterval: .seconds(60)).open(a)
        try await eventually { feed.loaded }
        a.fake.send(.upsert([ConversationItem(id: "m", content: .assistantText("A"), isProvisional: true)]))
        try await eventually { feed.conversation.items.count == 1 }
        a.fake.send(.appendText(itemID: "m", part: .assistantText, text: "B"))
        a.fake.send(.title("Later"))
        try await eventually { feed.conversation.title == "Later" }
        #expect(feed.conversation.items.first?.content == .assistantText("AB"))
        let page = ConversationItem(id: "p", content: .assistantText("Page"))
        a.fake.send(.reset([page], isComplete: false))
        try await eventually { feed.conversation.items == [page] }
    }

    @Test func failedConversationIsReadAgainOnReopen() async throws {
        a.failNext.withLock { $0 = true }
        let feeds = feeds()
        let feed = feeds.open(a)
        try await eventually { feed.failure != nil }
        #expect(!feed.loaded)
        feeds.close(feed)
        _ = feeds.open(a)
        try await eventually { feed.loaded }
        #expect(feed.failure == nil)
        #expect(a.subscriptions == 2)
    }

    @Test func failedConversationExposesReason() async throws {
        a.failNext.withLock { $0 = true }
        let feed = feeds().open(a)
        try await eventually { feed.failure != nil }
        #expect(feed.failure == AgentError.unsupported("Unreadable conversation").localizedDescription)
    }

    @Test func retryReadsFailedConversationAgain() async throws {
        a.failNext.withLock { $0 = true }
        let feeds = feeds()
        let feed = feeds.open(a)
        try await eventually { feed.failure != nil }
        feeds.retry(feed)
        try await eventually { feed.loaded }
        #expect(feed.failure == nil)
        #expect(a.subscriptions == 2)
    }

    @Test func retryOfHealthyFeedChangesNothing() async throws {
        let feeds = feeds()
        let feed = feeds.open(a)
        try await eventually { feed.loaded }
        feeds.retry(feed)
        try await Task.sleep(for: .milliseconds(50))
        #expect(a.subscriptions == 1)
    }

    @Test func preloadReadsConversationWithoutShownStreams() async throws {
        let feeds = feeds()
        a.fake.setStatus(status(version: "replayed"))
        a.fake.send(.title("Preloaded"))
        feeds.preload(a)
        let feed = try #require(feeds.feed(for: a.id))
        try await eventually { feed.conversation.title == "Preloaded" }
        try await Task.sleep(for: .milliseconds(100))
        #expect(feed.status == nil)
        #expect(a.statusSubscriptions == 0)
        #expect(feeds.open(a) === feed)
        #expect(a.subscriptions == 1)
        try await eventually { feed.status?.version == "replayed" }
    }

    @Test func preloadOfCachedSessionChangesNothing() async throws {
        let feeds = feeds(capacity: 2)
        let hidden = feeds.open(a)
        try await eventually { hidden.loaded }
        feeds.close(hidden)
        feeds.close(feeds.open(b))
        feeds.preload(a)
        #expect(feeds.feed(for: a.id) === hidden)
        #expect(a.subscriptions == 1)
        // Hidden order stays a, b: preloading c evicts a, not b.
        feeds.preload(c)
        #expect(feeds.sessions == [b.id, c.id])
    }

    @Test func preloadRanksAsMostRecentlyHidden() {
        let feeds = feeds(capacity: 1)
        feeds.close(feeds.open(a))
        feeds.preload(b)
        #expect(feeds.sessions == [b.id])
        feeds.close(feeds.open(c))
        #expect(feeds.sessions == [c.id])
    }

    @Test func preloadNeverEvictsShownFeed() {
        let feeds = feeds(capacity: 0)
        let shown = feeds.open(a)
        feeds.preload(b)
        #expect(feeds.sessions == [a.id])
        #expect(feeds.feed(for: a.id) === shown)
    }

    @Test func idlePreloadedFeedExpires() async throws {
        let feeds = feeds(idleExpiry: .milliseconds(50))
        feeds.preload(a)
        try await eventually { feeds.sessions.isEmpty }
        try await eventually { a.active == 0 }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
}

/// Counts conversation subscriptions and open conversation streams of `fake`; `failNext` makes the next conversation
/// stream fail at once.
private final class CountingSession: AgentSession {
    let fake: FakeAgentSession
    let failNext = Mutex(false)
    private let counts = Mutex((total: 0, active: 0, status: 0))

    init(_ fake: FakeAgentSession) { self.fake = fake }

    var subscriptions: Int { counts.withLock { $0.total } }
    var active: Int { counts.withLock { $0.active } }
    var statusSubscriptions: Int { counts.withLock { $0.status } }

    var id: AgentSessionID { fake.id }
    var pane: PaneID { fake.pane }
    var capabilities: AgentCapabilities { fake.capabilities }

    func conversation() -> AsyncThrowingStream<ConversationUpdate, Error> {
        counts.withLock { $0.total += 1; $0.active += 1 }
        let fails = failNext.withLock { value in defer { value = false }; return value }
        let inner = fake.conversation()
        return AsyncThrowingStream { continuation in
            let task = Task {
                if fails {
                    continuation.finish(throwing: AgentError.unsupported("Unreadable conversation"))
                    return
                }
                do {
                    for try await update in inner { continuation.yield(update) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [self] _ in
                task.cancel()
                self.counts.withLock { $0.active -= 1 }
            }
        }
    }

    func status() -> AsyncStream<SessionStatus> {
        counts.withLock { $0.status += 1 }
        return fake.status()
    }

    func requests() -> AsyncStream<[AgentRequest]> { fake.requests() }

    func respond(to request: AgentRequest.ID, with response: RequestResponse) async throws -> RequestOutcome {
        try await fake.respond(to: request, with: response)
    }

    func send(_ prompt: PromptSubmission) async throws { try await fake.send(prompt) }
    func interrupt() async throws { try await fake.interrupt() }
    func setSetting(_ setting: AgentSettingID, to value: String) async throws { try await fake.setSetting(setting, to: value) }
}
