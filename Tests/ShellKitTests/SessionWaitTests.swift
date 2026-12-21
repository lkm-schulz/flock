import ShellKit
import Testing

@Suite struct SessionWaitTests {
    @Test func agentWithoutSessionStartsThenGoesMissingAfterTimeout() {
        var wait = SessionWait()
        wait.observe(hasAgent: true, hasSession: false, at: 100)
        #expect(wait.phase == .starting)
        wait.observe(hasAgent: true, hasSession: false, at: 100 + SessionWait.timeout - 0.5)
        #expect(wait.phase == .starting)
        wait.observe(hasAgent: true, hasSession: false, at: 100 + SessionWait.timeout)
        #expect(wait.phase == .missing)
    }

    @Test func sessionEndsTheWait() {
        var wait = SessionWait()
        wait.observe(hasAgent: true, hasSession: false, at: 0)
        wait.observe(hasAgent: true, hasSession: true, at: 0.6)
        #expect(wait.phase == .none)
    }

    @Test func noAgentIsNoWait() {
        var wait = SessionWait()
        wait.observe(hasAgent: false, hasSession: false, at: 0)
        #expect(wait.phase == .none)
    }

    @Test func aLaterWaitStartsAnew() {
        var wait = SessionWait()
        wait.observe(hasAgent: true, hasSession: false, at: 0)
        wait.observe(hasAgent: true, hasSession: false, at: 20)
        #expect(wait.phase == .missing)
        // Claude Code exited and a new one started in the same pane.
        wait.observe(hasAgent: false, hasSession: false, at: 30)
        wait.observe(hasAgent: true, hasSession: false, at: 40)
        #expect(wait.phase == .starting)
    }
}
