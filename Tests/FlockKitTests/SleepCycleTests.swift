@testable import FlockKit
import Foundation
import Synchronization
import Testing

struct SleepCycleTests {
    private final class Mac: Sendable {
        struct State {
            var fullWake: Bool?
            var asleep = Duration.zero
            var log: [String] = []
            var holdsSleepHandler = false
        }
        let state: Mutex<State>
        init(fullWake: Bool?) { state = Mutex(State(fullWake: fullWake)) }

        func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
        func add(_ entry: String) { state.withLock { $0.log.append(entry) } }
        var log: [String] { state.withLock(\.log) }

        func logs(_ expected: [String]) async throws -> Bool {
            for _ in 0..<600 {
                if log == expected { return true }
                try await Task.sleep(for: .milliseconds(5))
            }
            return false
        }
    }

    private func cycle(_ mac: Mac, limit: Duration = .seconds(60), cancelledSleep: Duration = .seconds(60)) -> SleepCycle {
        let cycle = SleepCycle(limit: limit, cancelledSleep: cancelledSleep, isFullWake: { mac.state.withLock(\.fullWake) },
                               timeAsleep: { mac.state.withLock(\.asleep) })
        cycle.onWillSleep {
            while mac.state.withLock(\.holdsSleepHandler) { try? await Task.sleep(for: .milliseconds(2)) }
            mac.add("sleep")
        }
        cycle.onFullWake { mac.add("wake") }
        return cycle
    }

    @Test func handlersRunInTheOrderOfTheMessages() async throws {
        let mac = Mac(fullWake: true), cycle = cycle(mac)
        cycle.didWake()
        cycle.willSleep { mac.add("allow") }
        #expect(cycle.isSleeping)
        #expect(try await mac.logs(["sleep", "allow"]))
        cycle.didWake()
        #expect(!cycle.isSleeping)
        #expect(try await mac.logs(["sleep", "allow", "wake"]))
    }

    /// The wake of the first sleep waits for its slow handler, and by then the next sleep has begun.
    @Test func wakeHandlerDoesNotRunInTheNextSleep() async throws {
        let mac = Mac(fullWake: true), cycle = cycle(mac)
        mac.set { $0.holdsSleepHandler = true }
        cycle.willSleep {}
        cycle.didWake()
        cycle.willSleep { mac.add("allow") }
        mac.set { $0.holdsSleepHandler = false }
        #expect(try await mac.logs(["sleep", "sleep", "allow"]))
        cycle.didWake()
        #expect(try await mac.logs(["sleep", "sleep", "allow", "wake"]))
    }

    @Test func slowHandlerDoesNotHoldTheMacAwake() async throws {
        let mac = Mac(fullWake: true), cycle = cycle(mac, limit: .milliseconds(20))
        mac.set { $0.holdsSleepHandler = true }
        cycle.willSleep { mac.add("allow") }
        #expect(try await mac.logs(["allow"]))
        cycle.didWake()
        try await Task.sleep(for: .milliseconds(50))
        #expect(mac.log == ["allow"])
        mac.set { $0.holdsSleepHandler = false }
        #expect(try await mac.logs(["allow", "sleep", "wake"]))
    }

    /// `nil`: the `System Capabilities` are missing.
    @Test(arguments: [true, nil] as [Bool?])
    func cancelledSleepWithoutAMessageCountsAsWake(fullWake: Bool?) async throws {
        let mac = Mac(fullWake: fullWake), cycle = cycle(mac, cancelledSleep: .milliseconds(20))
        cycle.willSleep {}
        #expect(try await mac.logs(["sleep", "wake"]))
        #expect(!cycle.isSleeping)
    }

    @Test(arguments: [false, nil] as [Bool?])
    func darkWakeIsNoWake(fullWake: Bool?) async throws {
        let mac = Mac(fullWake: fullWake), cycle = cycle(mac, cancelledSleep: .milliseconds(20))
        cycle.willSleep {}
        mac.set { $0.asleep = .seconds(600) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(mac.log == ["sleep"] && cycle.isSleeping)
        cycle.didWake()
        #expect(try await mac.logs(["sleep", "wake"]))
    }
}

struct ResumeChoicesTests {
    private let now = Date()

    private func session(_ id: String, cachedFor minutes: Double?) -> (id: String, cachedUntil: Date?) {
        (id, minutes.map { now + $0 * 60 })
    }

    @Test func wakeSetsOnlyUntouchedChoicesAgain() {
        var choices = ResumeChoices()
        choices.update([session("cached", cachedFor: 5), session("kept", cachedFor: 5), session("expired", cachedFor: -5)],
                       slept: 60, now: now)
        #expect(choices.resumed == ["cached", "kept"] && choices.stopped == ["expired"])
        choices.choices[1].resumes = true
        choices.choices[2].resumes = true
        // The next sleep adds a session, whose cache is unknown until the wake.
        let first = [session("cached", cachedFor: 5), session("kept", cachedFor: 5), session("expired", cachedFor: -5)]
        choices.update(first + [session("new", cachedFor: nil)], slept: 60, now: now + 600)
        #expect(choices.resumed == ["cached", "kept", "expired"])
        choices.update(first + [session("new", cachedFor: 30)], slept: 660, now: now + 600)
        #expect(choices.resumed == ["kept", "expired", "new"] && choices.stopped == ["cached"])
    }

    @Test func choicesStayWhileTheMacIsAwake() {
        var choices = ResumeChoices()
        let cached = session("cached", cachedFor: 5)
        choices.update([cached, session("other", cachedFor: 5)], slept: 60, now: now)
        choices.update([cached], slept: 60, now: now + 600)
        #expect(choices.resumed == ["cached"])
    }

    @Test func choiceStaysWhileAnUndecidedSessionIsOffTheList() {
        var choices = ResumeChoices()
        let both = [session("a", cachedFor: 5), session("b", cachedFor: 5)]
        choices.update(both, undecided: ["a", "b"], slept: 0, now: now)
        choices.choices[1].resumes = false
        choices.update([], undecided: ["a", "b"], slept: 0, now: now)
        #expect(choices.resumed.isEmpty && choices.stopped.isEmpty)
        // The cache expired meanwhile, and the check mark still stays.
        choices.update(both, undecided: ["a", "b"], slept: 0, now: now + 600)
        #expect(choices.resumed == ["a"] && choices.stopped == ["b"])
        choices.update([], undecided: ["a"], slept: 0, now: now)
        choices.update(both, undecided: ["a", "b"], slept: 0, now: now)
        #expect(choices.resumed == ["a", "b"])
    }

    /// The status of an interrupted session arrives after the dialog opened.
    @Test func lateCacheEndSetsOnlyUntouchedChoices() {
        var choices = ResumeChoices()
        choices.update([session("cached", cachedFor: nil), session("expired", cachedFor: nil), session("declined", cachedFor: nil)],
                       slept: 0, now: now)
        #expect(choices.resumed.isEmpty)
        choices.choices[2].resumes = false
        choices.update([session("cached", cachedFor: 5), session("expired", cachedFor: -5), session("declined", cachedFor: 5)],
                       slept: 0, now: now)
        #expect(choices.resumed == ["cached"])
    }
}
