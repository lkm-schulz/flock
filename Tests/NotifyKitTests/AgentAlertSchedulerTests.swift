import Foundation
import HerdrKit
import NotifyKit
import ShellKit
import Testing

@Suite struct AgentAlertSchedulerTests {
    private let a = PaneID(rawValue: "w1:p1")
    private let b = PaneID(rawValue: "w1:p2")
    private let policy = AgentAlertPolicy(delay: 1)

    private func input(_ activities: [PaneID: PaneActivity], watched: Set<PaneID> = []) -> AgentAlertInput {
        AgentAlertInput(activities: activities, watched: watched)
    }

    @Test func firstSightingIsBaseline() {
        var scheduler = AgentAlertScheduler()
        #expect(scheduler.update(input([a: .done, b: .waitingOnUser]), policy: policy, at: 0).isEmpty)
        #expect(scheduler.deadline == nil)
        #expect(scheduler.update(input([a: .done, b: .waitingOnUser]), policy: policy, at: 5).isEmpty)
    }

    @Test func alertsAfterDelayWhileStateHolds() {
        var scheduler = AgentAlertScheduler()
        _ = scheduler.update(input([a: .working, b: .working]), policy: policy, at: 0)
        #expect(scheduler.update(input([a: .done, b: .waitingOnUser]), policy: policy, at: 10).isEmpty)
        #expect(scheduler.deadline == 11)
        #expect(scheduler.update(input([a: .done, b: .waitingOnUser]), policy: policy, at: 10.5).isEmpty)
        #expect(scheduler.update(input([a: .done, b: .waitingOnUser]), policy: policy, at: 11) == [
            AgentAlertEvent(pane: a, kind: .finished), AgentAlertEvent(pane: b, kind: .needsAttention),
        ])
        #expect(scheduler.deadline == nil)
        #expect(scheduler.update(input([a: .done, b: .waitingOnUser]), policy: policy, at: 20).isEmpty, "alerts once per change")
    }

    @Test func upkeepOfTheAgentSendsNoAlert() {
        func activity(_ activity: PaneActivity, resting: AgentStatus?, manuallyUnread: Bool = false) -> PaneActivity {
            AgentAlertInput.activity(activity, resting: resting, manuallyUnread: manuallyUnread)
        }
        #expect(activity(.working, resting: .idle) == .idle)
        #expect(activity(.working, resting: .done) == .done)
        #expect(activity(.working, resting: .done, manuallyUnread: true) == .idle)
        #expect(activity(.working, resting: nil) == .working)
        #expect(activity(.done, resting: nil, manuallyUnread: true) == .idle)
    }

    @Test func zeroDelayAlertsAtOnce() {
        var scheduler = AgentAlertScheduler()
        _ = scheduler.update(input([a: .working]), policy: policy, at: 0)
        let instant = AgentAlertPolicy(delay: 0)
        #expect(scheduler.update(input([a: .done]), policy: instant, at: 1) == [AgentAlertEvent(pane: a, kind: .finished)])
    }

    @Test func leavingStateOrClosingDropsAlert() {
        var scheduler = AgentAlertScheduler()
        _ = scheduler.update(input([a: .working, b: .working]), policy: policy, at: 0)
        _ = scheduler.update(input([a: .done, b: .waitingOnUser]), policy: policy, at: 1)
        // a seen (done becomes idle), b closed, both before the deadline.
        _ = scheduler.update(input([a: .idle]), policy: policy, at: 1.5)
        #expect(scheduler.deadline == nil)
        #expect(scheduler.update(input([a: .idle]), policy: policy, at: 3).isEmpty)
    }

    @Test func reenteringStateRestartsDelay() {
        var scheduler = AgentAlertScheduler()
        _ = scheduler.update(input([a: .working]), policy: policy, at: 0)
        _ = scheduler.update(input([a: .waitingOnUser]), policy: policy, at: 1)
        _ = scheduler.update(input([a: .working]), policy: policy, at: 1.5)
        _ = scheduler.update(input([a: .waitingOnUser]), policy: policy, at: 1.8)
        #expect(scheduler.update(input([a: .waitingOnUser]), policy: policy, at: 2).isEmpty)
        #expect(scheduler.update(input([a: .waitingOnUser]), policy: policy, at: 2.8) == [AgentAlertEvent(pane: a, kind: .needsAttention)])
    }

    @Test func doneToWaitingIsANewAlert() {
        var scheduler = AgentAlertScheduler()
        _ = scheduler.update(input([a: .working]), policy: policy, at: 0)
        _ = scheduler.update(input([a: .done]), policy: policy, at: 1)
        _ = scheduler.update(input([a: .waitingOnUser]), policy: policy, at: 1.5)
        #expect(scheduler.update(input([a: .waitingOnUser]), policy: policy, at: 2.5) == [AgentAlertEvent(pane: a, kind: .needsAttention)])
    }

    @Test func watchedPaneIsSuppressedAtDeliveryWhenOnlyHidden() {
        var scheduler = AgentAlertScheduler()
        _ = scheduler.update(input([a: .working, b: .working]), policy: policy, at: 0)
        // Watched when the change happens, hidden at the deadline: still alerts.
        _ = scheduler.update(input([a: .done, b: .done], watched: [a, b]), policy: policy, at: 1)
        #expect(scheduler.update(input([a: .done, b: .done], watched: [b]), policy: policy, at: 2) == [AgentAlertEvent(pane: a, kind: .finished)])

        var always = AgentAlertScheduler()
        let everyPane = AgentAlertPolicy(onlyWhenHidden: false, delay: 1)
        _ = always.update(input([a: .working]), policy: everyPane, at: 0)
        _ = always.update(input([a: .done], watched: [a]), policy: everyPane, at: 1)
        #expect(always.update(input([a: .done], watched: [a]), policy: everyPane, at: 2) == [AgentAlertEvent(pane: a, kind: .finished)])
    }

    @Test func disabledKindIsDropped() {
        var scheduler = AgentAlertScheduler()
        let attentionOnly = AgentAlertPolicy(kinds: [.needsAttention], delay: 1)
        _ = scheduler.update(input([a: .working, b: .working]), policy: attentionOnly, at: 0)
        _ = scheduler.update(input([a: .done, b: .waitingOnUser]), policy: attentionOnly, at: 1)
        #expect(scheduler.update(input([a: .done, b: .waitingOnUser]), policy: attentionOnly, at: 2) == [AgentAlertEvent(pane: b, kind: .needsAttention)])
    }
}

@Suite struct HerdrNotificationConfigTests {
    @Test func flockUsesOnlyTheSelectedSoundOrSystemAlert() {
        for kind in AgentAlertKind.allCases {
            #expect(AlertSound.resolve(kind, userChoice: "Pearl", herdr: nil, bundled: ["Pearl"]) == .bundled("Pearl"))
            #expect(AlertSound.resolve(kind, userChoice: nil, herdr: nil, bundled: ["Pearl"]) == .system)
        }
    }

    private let directory = URL(filePath: "/Users/u/.config/herdr")

    @Test func readsDelayAndSoundPathsRelativeToConfigDirectory() {
        let config = HerdrNotificationConfig(toml: """
            [ui.toast]
            delivery = "system"
            delay_seconds = 3

            [ui.sound]
            enabled = true
            path = "sounds/Heart.mp3"
            request_path = "/abs/request.mp3"

            [keys]
            prefix = "ctrl+b"
            """, directory: directory)
        #expect(config.delaySeconds == 3)
        #expect(config.soundFile(for: .finished) == URL(filePath: "/Users/u/.config/herdr/sounds/Heart.mp3"))
        #expect(config.soundFile(for: .needsAttention) == URL(filePath: "/abs/request.mp3"))
    }

    @Test func defaultsForMissingOrBrokenConfig() {
        #expect(HerdrNotificationConfig(toml: "", directory: directory) == HerdrNotificationConfig())
        #expect(HerdrNotificationConfig(toml: "[ui.sound\npath = ", directory: directory) == HerdrNotificationConfig())
        #expect(HerdrNotificationConfig.load(URL(filePath: "/nonexistent/config.toml")).delaySeconds == 1)
    }

    @Test func userChoiceWinsOverHerdrSoundOverSystemSound() {
        let herdr = HerdrNotificationConfig(soundFile: URL(filePath: "/s/Heart.mp3"), finishedSoundFile: URL(filePath: "/s/Done.mp3"))
        let bundled: Set = ["Heart", "Done", "Keys"]
        #expect(AlertSound.resolve(.finished, userChoice: "Keys", herdr: herdr, bundled: bundled) == .bundled("Keys"))
        #expect(AlertSound.resolve(.finished, userChoice: nil, herdr: herdr, bundled: bundled) == .bundled("Done"))
        #expect(AlertSound.resolve(.needsAttention, userChoice: nil, herdr: herdr, bundled: bundled) == .bundled("Heart"))
        #expect(AlertSound.resolve(.needsAttention, userChoice: nil, herdr: HerdrNotificationConfig(), bundled: bundled) == .system)
    }

    @Test func skipsSoundsTheBundleLacks() {
        let herdr = HerdrNotificationConfig(soundFile: URL(filePath: "/s/Custom.mp3"))
        #expect(AlertSound.resolve(.finished, userChoice: "Removed", herdr: herdr, bundled: ["Heart"]) == .system)
        #expect(AlertSound.resolve(.finished, userChoice: "Removed", herdr: herdr, bundled: ["Custom"]) == .bundled("Custom"))
    }
}

@Suite struct AgentAlertSoundTests {
    private func alert(_ pane: String, _ kind: AgentAlertKind) -> AgentAlert {
        AgentAlert(pane: PaneID(rawValue: pane), kind: kind, title: "", subtitle: "", body: "")
    }

    @Test func onlyFirstAlertOfBatchSounds() {
        let batch = AgentAlert.sounding([alert("p1", .needsAttention), alert("p2", .finished)]) { kind in
            kind == .needsAttention ? .bundled("Heart") : .system
        }
        #expect(batch.map(\.sound) == [.bundled("Heart"), nil])
    }

    @Test func soundOffLeavesBatchSilent() {
        let batch = AgentAlert.sounding([alert("p1", .finished), alert("p2", .finished)]) { _ in nil }
        #expect(batch.map(\.sound) == [nil, nil])
        #expect(AgentAlert.sounding([]) { _ in .system }.isEmpty)
    }
}
