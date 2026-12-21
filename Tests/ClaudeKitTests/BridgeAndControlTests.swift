@testable import ClaudeKit
import Foundation
import HerdrKit
import Synchronization
import Testing
import TestSupport

@Suite struct HookDecisionTests {
    static let editInput: JSONValue = ["file_path": "/tmp/a.txt", "old_string": "a", "new_string": "b"]
    static let suggestion: JSONValue = ["type": "setMode", "mode": "acceptEdits", "destination": "session"]

    static func decision(_ output: JSONValue) -> JSONValue? { output["hookSpecificOutput"]?["decision"] }

    @Test func decodesToolUseIDAndSuggestions() throws {
        let file: JSONValue = ["id": "r1", "created": 1, "tool_use_id": "toolu_9", "hook": [
            "session_id": "s1", "hook_event_name": "PermissionRequest", "tool_name": "Edit", "tool_input": Self.editInput,
            "permission_suggestions": [Self.suggestion],
        ]]
        let request = try #require(HookRequest(requestFile: file))
        #expect(request.toolUseID == "toolu_9")
        #expect(request.permissionSuggestions == [Self.suggestion])
    }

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

    @Test func fileBridgeWritesResponseAndDropsOrphans() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "bridge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let requests = directory.appending(path: "requests"), responses = directory.appending(path: "responses")
        try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        let file: JSONValue = ["id": "r1", "created": 1, "hook": [
            "session_id": "s1", "hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "ls"],
        ]]
        try file.data().write(to: requests.appending(path: "r1.json"))
        let bridge = FileHookBridge(directory: directory)
        var iterator = bridge.requests().makeAsyncIterator()
        let pending = try #require(await iterator.next())
        #expect(pending.map(\.id) == ["r1"])
        try await bridge.respond(to: pending[0], with: .allow)
        let response = try JSONValue.parse(Data(contentsOf: responses.appending(path: "r1.json")))
        #expect(Self.decision(response)?["behavior"] == "allow")
        #expect(await iterator.next() == [])
        // The hook exited without reading the response (dialog answered in the terminal): both files go.
        try FileManager.default.removeItem(at: requests.appending(path: "r1.json"))
        for _ in 0..<20 where FileManager.default.fileExists(atPath: responses.appending(path: "r1.json").path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(!FileManager.default.fileExists(atPath: responses.appending(path: "r1.json").path))
    }
}

/// Probe whose mode advances through `cycle` with each Shift+Tab recorded by `input`.
private struct CyclingProbe: PermissionModeProbe {
    let input: FakeHerdrCommands
    let cycle: [PermissionMode]?

    func permissionMode(of pane: PaneID) async throws -> PermissionMode? {
        guard let cycle else { return nil }
        let presses = input.calls.filter { $0 == .sendKeys([.shiftTab], pane) }.count
        return cycle[presses % cycle.count]
    }
}

@Suite struct PermissionModeTests {
    static func controller(_ cycle: [PermissionMode]?) -> (PaneAgentController, FakeHerdrCommands) {
        let input = FakeHerdrCommands()
        var controller = PaneAgentController(input: input, modeProbe: CyclingProbe(input: input, cycle: cycle))
        controller.pollInterval = .milliseconds(1)
        return (controller, input)
    }

    @Test func readsFooterLabels() {
        #expect(PaneFooterModeProbe.mode(footer: "> \n  ⏵⏵ accept edits on (shift+tab to cycle)\n") == .acceptEdits)
        #expect(PaneFooterModeProbe.mode(footer: "  ⏸\u{00A0}plan mode on") == .plan)
        #expect(PaneFooterModeProbe.mode(footer: "  ⏸ manual mode on") == .default)
        #expect(PaneFooterModeProbe.mode(footer: "the footer said accept edits on") == nil)
        #expect(PaneFooterModeProbe.mode(footer: "⏸ plan mode on\nline\nline\nline") == nil)
    }

    @Test func cyclesUntilModeShows() async throws {
        let (controller, input) = Self.controller([.default, .acceptEdits, .plan])
        try await controller.setPermissionMode(.plan, for: AgentTarget(pane: "w1:p1"))
        #expect(input.calls == [.sendKeys([.shiftTab], "w1:p1"), .sendKeys([.shiftTab], "w1:p1")])
    }

    @Test func failsForUnreachableOrUnreadableMode() async throws {
        let target = AgentTarget(pane: "w1:p1")
        await #expect(throws: ClaudeError.permissionModeUnreachable(.bypassPermissions)) {
            try await Self.controller([.default, .acceptEdits, .plan]).0.setPermissionMode(.bypassPermissions, for: target)
        }
        let (controller, input) = Self.controller(nil)
        await #expect(throws: ClaudeError.permissionModeUnreadable) {
            try await controller.setPermissionMode(.plan, for: target)
        }
        #expect(input.calls.isEmpty)
    }

    @Test func cycleReturnsTheModeShownAfterOnePress() async throws {
        let target = AgentTarget(pane: "w1:p1")
        let (controller, input) = Self.controller([.default, .acceptEdits, .plan])
        #expect(try await controller.cyclePermissionMode(pressing: [.shiftTab], for: target) == .acceptEdits)
        #expect(input.calls == [.sendKeys([.shiftTab], "w1:p1")])
        // Without a readable footer the keys still reach the pane.
        let (unreadable, sent) = Self.controller(nil)
        #expect(try await unreadable.cyclePermissionMode(pressing: [.shiftTab], for: target) == nil)
        #expect(sent.calls == [.sendKeys([.shiftTab], "w1:p1")])
    }

    @Test func footerModeShowsUntilTheTranscriptRecordsAnother() {
        var shown = ShownPermissionMode()
        #expect(shown.mode(transcript: .default) == .default)
        shown.footerRead(.acceptEdits, transcript: .default)
        #expect(shown.mode(transcript: .default) == .acceptEdits)
        // The next prompt writes the current mode; a mode changed in the terminal since then wins.
        #expect(shown.mode(transcript: .plan) == .plan)
        shown.footerRead(.plan, transcript: nil)
        #expect(shown.mode(transcript: nil) == .plan)
    }
}
