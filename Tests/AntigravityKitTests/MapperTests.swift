@testable import AntigravityKit
import AgentKit
import Foundation
import HerdrKit
import HookBridgeKit
import Testing

@Suite struct StatusMapperTests {
    @Test func mapsStatuslineFixture() throws {
        let status = StatusMapper.status(try fixtureJSON("status-tool-pending"))
        #expect(status.sessionID == "00000000-0000-4000-8000-000000000003")
        let model = try #require(status.setting(.model))
        #expect(model.displayValue == "Gemini 4 Hydrogen (High)")
        #expect(!model.isEditable)
        #expect(status.setting(.effort)?.current == "high")
        #expect(status.setting(.effort)?.isEditable == true)
        // The statusline omits cycle_mode in the default mode.
        #expect(status.setting(.mode)?.current == "default")
        #expect(status.contextWindowSize == 1_048_576)
        #expect(status.contextUsedPercentage == 1.3754844665527344)
        #expect(status.contextTokens == 2340 + 7908)
        #expect(status.inputTokens == 14423)
        #expect(status.version == "1.5.24")
        #expect(status.planType == "Antigravity Starter Quota")
        #expect(status.currentDirectory == "/tmp/agylab/ws")
        let weekly = try #require(status.rateLimit(windowMinutes: RateLimit.sevenDays))
        #expect(abs((weekly.usedPercentage ?? 0) - 6.37184) < 0.001)
        #expect(weekly.resetsAt == Date(timeIntervalSince1970: 1_796_986_869))
    }

    @Test func readsCycleModeAndMissingModel() {
        let status = StatusMapper.status(["cycle_mode": "accept-edits", "model": .null, "conversation_id": ""])
        #expect(status.setting(.mode)?.currentOption?.style == .autoEdit)
        #expect(status.setting(.model)?.current == nil)
        #expect(status.sessionID == nil)
    }
}

@Suite struct RequestMapperTests {
    private func file(_ fixture: String) throws -> BridgeRequest {
        BridgeRequest(
            id: "r1", created: Date(timeIntervalSince1970: 10), pid: 1,
            body: ["id": "r1", "created": 10, "pane": "w1:p1", "hook": try fixtureJSON(fixture)]
        )
    }

    @Test func mapsCommandApproval() throws {
        let request = try #require(RequestMapper.request(try file("pretooluse-run-command")))
        #expect(request.session == AgentSessionID(kind: .antigravity, value: "00000000-0000-4000-8000-000000000003"))
        // stepIdx names the result step, which is the id of the tool item.
        #expect(request.itemID == "tool-8")
        guard case let .approval(approval) = request.kind else { Issue.record("no approval"); return }
        #expect(approval.subject == .command(CommandRun(command: "ls -l")))
        #expect(approval.options.map(\.role) == [.allowOnce, .deny])
    }

    @Test func mapsWriteApprovalAsFileChange() throws {
        let request = try #require(RequestMapper.request(try file("pretooluse-write-file")))
        guard case let .approval(approval) = request.kind, case let .fileChange(changes) = approval.subject else {
            Issue.record("no file change")
            return
        }
        #expect(changes.count == 1)
    }

    @Test func dropsRequestWithoutConversation() {
        #expect(RequestMapper.request(BridgeRequest(id: "r", created: .now, body: ["id": "r", "hook": [:]])) == nil)
    }

    @Test func mapsResponsesToHookDecisions() throws {
        #expect(try RequestMapper.output(for: .choose(optionID: "allow")) == ["decision": "auto_approve"])
        #expect(try RequestMapper.output(for: .choose(optionID: "deny"))["decision"] == "deny")
        #expect(try RequestMapper.output(for: .deny(message: "no")) == ["decision": "deny", "reason": "no"])
        // Release shows the terminal dialog.
        #expect(try RequestMapper.output(for: .release) == ["decision": "ask"])
        #expect(throws: AgentError.self) { try RequestMapper.output(for: .answer([:])) }
    }
}

@Suite struct ToolCallTests {
    @Test func keepsJSONLookingArgumentsAsText() {
        let write = ToolCall(name: "write_file", args: ["Path": "/w/a.json", "Content": #"{"a": 1}"#])
        #expect(write.kind == .edit([FileChange(path: "/w/a.json", operation: .add, patch: .write(#"{"a": 1}"#))]))
        let edit = ToolCall(name: "edit_file", args: ["Path": "/w/a", "Target": "[1]", "Replacement": #""Hello""#])
        #expect(edit.kind == .edit([FileChange(path: "/w/a", patch: .replace(old: "[1]", new: #""Hello""#))]))
        let command = ToolCall(name: "run_command", args: ["CommandLine": #"["ls"]"#])
        #expect(command.kind == .command(CommandRun(command: #"["ls"]"#)))
        let encoded = ToolCall(name: "run_command", args: ["CommandLine": #""ls -l""#])
        #expect(encoded.kind == .command(CommandRun(command: "ls -l")))
    }
}
