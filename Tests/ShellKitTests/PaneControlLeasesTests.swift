import HerdrKit
import ShellKit
import Testing

@Suite struct PaneControlLeasesTests {
    private let pane = PaneID(rawValue: "w1:p1")

    @Test func oneHolderPerPane() {
        var leases = PaneControlLeases<String>()
        let first = leases.acquire(pane, for: "a")
        let other = leases.acquire(pane, for: "b")
        let again = leases.acquire(pane, for: "a")
        #expect(first && !other && !again)
        #expect(leases.mayControl(pane, "a") && !leases.mayControl(pane, "b"))
        leases.release(pane, by: "b")
        #expect(leases.holder(of: pane) == "a")
        leases.release(pane, by: "a")
        let afterRelease = leases.acquire(pane, for: "b")
        let otherPane = leases.acquire("w1:p2", for: "a")
        #expect(afterRelease && otherPane)
    }

    @Test func claimMakesHolderYieldAndClaimantAcquireNext() {
        var leases = PaneControlLeases<String>()
        _ = leases.acquire(pane, for: "a")
        leases.claim(pane, for: "b")
        #expect(!leases.mayControl(pane, "a"))
        // The claimant waits until the holder released.
        #expect(!leases.mayControl(pane, "b"))
        let thirdWhileHeld = leases.acquire(pane, for: "c")
        leases.release(pane, by: "a")
        let formerHolder = leases.acquire(pane, for: "a")
        let claimant = leases.acquire(pane, for: "b")
        #expect(!thirdWhileHeld && !formerHolder && claimant)
        #expect(leases.holder(of: pane) == "b")
        #expect(leases.mayControl(pane, "b"))
    }

    @Test func latestClaimWinsAndWithdrawOnlyDropsOwnClaim() {
        var leases = PaneControlLeases<String>()
        _ = leases.acquire(pane, for: "a")
        leases.claim(pane, for: "b")
        leases.claim(pane, for: "c")
        leases.withdraw(pane, by: "b")
        #expect(!leases.mayControl(pane, "a"))
        leases.withdraw(pane, by: "c")
        #expect(leases.mayControl(pane, "a"))
        // A claim of the holder cancels the claim against it.
        leases.claim(pane, for: "b")
        leases.claim(pane, for: "a")
        #expect(leases.mayControl(pane, "a"))
    }
}
