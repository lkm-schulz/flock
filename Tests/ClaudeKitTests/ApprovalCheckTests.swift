import ClaudeKit
import HerdrKit
import Testing

@Suite struct ApprovalCheckTests {
    @Test func approvingDecisionsAreChecked() {
        #expect(HookDecision.allow.approves)
        #expect(HookDecision.allowApplying([]).approves)
        #expect(HookDecision.answer(["Q": ["A"]]).approves)
        #expect(HookDecision.approvePlan(mode: .default).approves)
        #expect(!HookDecision.deny(message: "no").approves)
        #expect(!HookDecision.release.approves)
    }

    @Test func agentLeavingBlockedAcceptsTheApproval() {
        let start = ContinuousClock.now
        var check = ApprovalCheck(sent: start)
        #expect(check.observe(agentStatus: .blocked, otherRequests: 0, at: start + .milliseconds(300)) == .pending)
        #expect(check.observe(agentStatus: .working, otherRequests: 0, at: start + .milliseconds(600)) == .accepted)
        #expect(check.observe(agentStatus: .blocked, otherRequests: 0, at: start + .seconds(5)) == .accepted)
    }

    /// Live, Claude Code 2.1.327, auto mode: `rm -f *` raised a dangerous-removal dialog; the hook printed `allow`, the
    /// dialog stayed and Herdr kept the pane `blocked`.
    @Test func agentStillBlockedAfterGraceMeansIgnored() {
        let start = ContinuousClock.now
        var check = ApprovalCheck(sent: start)
        #expect(check.observe(agentStatus: .blocked, otherRequests: 0, at: start + .seconds(1)) == .pending)
        #expect(check.observe(agentStatus: .blocked, otherRequests: 0, at: start + ApprovalCheck.grace) == .pending)
        #expect(check.observe(agentStatus: .blocked, otherRequests: 0, at: start + .seconds(3)) == .ignored)
        #expect(check.observe(agentStatus: .working, otherRequests: 0, at: start + .seconds(4)) == .ignored)
    }

    /// The next dialog of the turn keeps the pane blocked; its card answers it.
    @Test func nextRequestAcceptsTheApproval() {
        let start = ContinuousClock.now
        var check = ApprovalCheck(sent: start)
        #expect(check.observe(agentStatus: .blocked, otherRequests: 1, at: start + .seconds(3)) == .accepted)
    }

    /// Without Herdr agent status the check cannot tell; it never claims an ignored approval.
    @Test func unknownStatusAccepts() {
        let start = ContinuousClock.now
        var check = ApprovalCheck(sent: start)
        #expect(check.observe(agentStatus: .unknown, otherRequests: 0, at: start + .seconds(3)) == .accepted)
    }
}
