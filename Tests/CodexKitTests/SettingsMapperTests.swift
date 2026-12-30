import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct SettingsMapperTests {
    private let fixture: Fixture
    private let threadSettings: WireThreadSettings
    private let models: [WireModel]

    init() throws {
        fixture = try Fixture("settings-model-skills")
        let event = try #require(fixture.notifications.first { $0.0 == "thread/settings/updated" }?.1)
        threadSettings = try event.decode(WireThreadSettingsEvent.self).threadSettings
        models = try #require(fixture.result(of: "model/list")).decode(WirePage<WireModel>.self).data
    }

    private func setting(_ id: AgentSettingID, _ settings: WireThreadSettings? = nil) throws -> AgentSetting {
        try #require(SettingsMapper.settings(settings ?? threadSettings, models: models).first { $0.id == id })
    }

    @Test func modeMatchesTUIPreset() throws {
        let mode = try setting(.mode)
        #expect(mode.current == "auto")
        #expect(mode.options.map(\.id) == ["read-only", "auto", "auto-review", "full-access"])
        var custom = threadSettings
        custom.approvalPolicy = "untrusted"
        let customMode = try setting(.mode, custom)
        #expect(customMode.current == nil)
        #expect(customMode.currentLabel == "Custom")
    }

    @Test(arguments: ["auto_review", "guardian_subagent"])
    func recognizesAutoReview(_ reviewer: String) throws {
        var settings = threadSettings
        settings.approvalsReviewer = reviewer
        let mode = try setting(.mode, settings)
        #expect(mode.current == "auto-review")
        #expect(mode.options.map(\.id).contains("auto-review"))
    }

    @Test func readOnlyWithAutoReviewStaysCustomUntilAPresetIsChosen() throws {
        var settings = threadSettings
        settings.approvalsReviewer = "auto_review"
        settings.sandboxPolicy = ["type": "readOnly"]
        let mode = try setting(.mode, settings)
        #expect(mode.current == nil)
        #expect(mode.currentLabel == "Custom")
        #expect(mode.options.map(\.id) == ["read-only", "auto", "auto-review", "full-access"])
        let params = try SettingsMapper.update(.mode, to: "auto-review", threadID: "t", current: settings, models: models)
        #expect(params == [
            "threadId": "t", "approvalsReviewer": "auto_review", "sandboxPolicy": ["type": "workspaceWrite"],
        ])
    }

    @Test func modeAndCollaborationOptionsCarryStyles() throws {
        let styles = Dictionary(uniqueKeysWithValues: try setting(.mode).options.map { ($0.id, $0.style) })
        #expect(styles == ["read-only": .readOnly, "auto": .autoEdit, "auto-review": .automatic, "full-access": .unrestricted])
        #expect(try setting(SettingsMapper.collaboration).options.map(\.style) == [.standard, .plan])
    }

    @Test func modelAndEffortComeFromModelList() throws {
        let model = try setting(.model)
        #expect(model.current == "mock-model")
        #expect(model.options.contains { $0.id == "mock-model" })
        #expect(model.options.contains { $0.id == "gpt-6.1-sol" && $0.label == "GPT-6.1 Sol" })
        #expect(model.options.contains { $0.id == "gpt-6.1-terra" && $0.label == "GPT-6.1 Terra" })
        #expect(model.options.contains { $0.id == "gpt-6-astra" && $0.label == "GPT-6 Astra" })
        var settings = threadSettings
        settings.model = "gpt-6.1-sol"
        settings.collaborationMode = nil
        let effort = try setting(.effort, settings)
        #expect(effort.isEditable)
        #expect(effort.mayInvalidatePromptCache == true)
        #expect(effort.options.map(\.id).contains("high"))
        #expect(try !setting(.effort).isEditable)
    }

    @Test func fastModeRequiresAnAdvertisedPriorityTier() throws {
        #expect(!SettingsMapper.settings(threadSettings, models: models).contains { $0.id == .fastMode })
        #expect(throws: AgentError.self) {
            try SettingsMapper.update(.fastMode, to: "on", threadID: "t", current: threadSettings, models: models)
        }
        var settings = threadSettings
        settings.model = "gpt-6.1-sol"
        settings.collaborationMode = nil
        #expect(try setting(.fastMode, settings).current == "off")
        settings.serviceTier = "priority"
        #expect(try setting(.fastMode, settings).current == "on")
        let clear = try SettingsMapper.update(.fastMode, to: "off", threadID: "t", current: settings, models: [])
        #expect(clear == ["threadId": "t", "serviceTier": .null])
    }

    @Test func collaborationReadsMode() throws {
        #expect(try setting(SettingsMapper.collaboration).current == "default")
    }

    @Test func modeUpdateSendsPolicyReviewerAndSandbox() throws {
        let params = try SettingsMapper.update(.mode, to: "full-access", threadID: "t", current: threadSettings, models: models)
        #expect(params == [
            "threadId": "t", "approvalPolicy": "never", "approvalsReviewer": "user", "sandboxPolicy": ["type": "dangerFullAccess"],
        ])
    }

    @Test func collaborationUpdateCarriesModelAndNullInstructions() throws {
        let params = try SettingsMapper.update(
            SettingsMapper.collaboration, to: "plan", threadID: "t", current: threadSettings, models: models
        )
        #expect(params["collaborationMode"] == [
            "mode": "plan", "settings": ["model": "mock-model", "reasoning_effort": .null, "developer_instructions": .null],
        ])
    }

    @Test func modelUpdateKeepsSupportedEffortInStep() throws {
        var settings = threadSettings
        settings.effort = "xhigh"
        settings.collaborationMode = nil
        let params = try SettingsMapper.update(.model, to: "gpt-6.1-sol", threadID: "t", current: settings, models: models)
        #expect(params["model"] == "gpt-6.1-sol")
        #expect(params["effort"] == "xhigh")
        #expect(params["collaborationMode"]?["settings"]?["model"] == "gpt-6.1-sol")
        #expect(params["collaborationMode"]?["mode"] == "default")
    }

    @Test func unknownValuesThrow() {
        #expect(throws: AgentError.self) {
            try SettingsMapper.update(.mode, to: "yolo", threadID: "t", current: threadSettings, models: models)
        }
        #expect(throws: AgentError.self) {
            try SettingsMapper.update("sandbox", to: "x", threadID: "t", current: threadSettings, models: models)
        }
    }

    @Test func contextWindowSurvivesPartialUsageAfterCompaction() throws {
        var usage = try #require(try Fixture("resume-paged").notifications.first { $0.0 == "thread/tokenUsage/updated" }?.1)
            .decode(WireTokenUsageEvent.self).tokenUsage
        var status = SessionStatus()
        SettingsMapper.apply(usage, to: &status)
        usage.last.totalTokens = 2584
        usage.modelContextWindow = nil
        SettingsMapper.apply(usage, to: &status)
        #expect(status.contextWindowSize == 258_400)
        #expect(status.contextUsedPercentage == 1)
        usage.modelContextWindow = 0
        SettingsMapper.apply(usage, to: &status)
        #expect(status.contextWindowSize == 258_400)
        usage.modelContextWindow = 129_200
        SettingsMapper.apply(usage, to: &status)
        #expect(status.contextWindowSize == 129_200)
        #expect(status.contextUsedPercentage == 2)
    }

    @Test func tokenUsageFillsStatus() throws {
        let usage = try #require(try Fixture("resume-paged").notifications.first { $0.0 == "thread/tokenUsage/updated" }?.1)
            .decode(WireTokenUsageEvent.self).tokenUsage
        var status = SessionStatus()
        SettingsMapper.apply(usage, to: &status)
        #expect(status.contextTokens == 1050)
        #expect(status.contextWindowSize == 258_400)
        #expect(status.inputTokens == 17000)
    }
}
