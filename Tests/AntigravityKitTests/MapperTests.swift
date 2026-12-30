@testable import AntigravityKit
import AgentKit
import Foundation
import HerdrKit
import Testing

@Suite struct StatusMapperTests {
    @Test func readsTheWeeklyQuotaOnly() throws {
        let limits = StatusMapper.rateLimits([
            "gemini-weekly": ["remaining_fraction": 0.9362816, "reset_time": "2026-12-11T11:01:09Z"],
            "gemini-burst": ["remaining_fraction": 0.5],
        ])
        #expect(limits.count == 1)
        let weekly = try #require(limits.first)
        #expect(weekly.windowMinutes == RateLimit.sevenDays)
        #expect(abs((weekly.usage.usedPercentage ?? 0) - 6.37184) < 0.001)
        #expect(weekly.usage.resetsAt == Date(timeIntervalSince1970: 1_796_986_869))
        #expect(StatusMapper.rateLimits(nil).isEmpty)
    }

    @Test func metadataKeepsValuesTheUpdateOmits() {
        var status = SessionStatus()
        status.agentName = "reviewer"
        StatusMapper.applyMetadata(["workspace": ["project_dir": "/w"], "exceeds_200k_tokens": true], to: &status)
        #expect(status.projectDirectory == "/w")
        #expect(status.exceeds200kTokens == true)
        #expect(status.agentName == "reviewer")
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
