import AgentKit
@testable import FlockUI
import Testing

@Suite struct TerminalInputTextTests {
    private struct ReadFailure: Error {}

    @Test func emptyInputShowsNoText() {
        #expect(!TerminalInputText.isShown(in: .success(nil)))
    }

    @Test func failedReadCountsAsText() {
        #expect(TerminalInputText.isShown(in: .failure(ReadFailure())))
    }
}
