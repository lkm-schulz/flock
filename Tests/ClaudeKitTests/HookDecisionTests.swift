@testable import ClaudeKit
import Foundation
import HerdrKit
import Testing

@Suite struct HookDecisionTests {
    static let editInput: JSONValue = ["file_path": "/tmp/a.txt", "old_string": "a", "new_string": "b"]
    static let suggestion: JSONValue = ["type": "setMode", "mode": "acceptEdits", "destination": "session"]

    static func decision(_ output: JSONValue) -> JSONValue? { output["hookSpecificOutput"]?["decision"] }

    @Test func allowRepeatsInputAndAppliesPermissions() throws {
        let kind = HookRequest.Kind.permission(tool: "Edit", summary: "", input: Self.editInput)
        let allow = try #require(Self.decision(HookDecision.allow.hookOutput(for: kind)))
        #expect(allow == ["behavior": "allow", "updatedInput": Self.editInput])
        let applying = try #require(Self.decision(HookDecision.allowApplying([Self.suggestion]).hookOutput(for: kind)))
        #expect(applying["updatedPermissions"] == [Self.suggestion])
        #expect(applying["updatedInput"] == Self.editInput)
    }

    @Test func planApprovalSetsModeAndRepeatsInput() throws {
        let input: JSONValue = ["plan": "Do it", "planFilePath": "/tmp/plan.md"]
        let output = try HookDecision.approvePlan(mode: .default).hookOutput(for: .plan("Do it", input: input))
        let decision = try #require(Self.decision(output))
        #expect(decision["updatedInput"] == input)
        #expect(decision["updatedPermissions"] == [["type": "setMode", "mode": "default", "destination": "session"]])
    }
}
