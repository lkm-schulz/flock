import AgentKit
import Foundation
import HerdrKit

/// Settings of a Codex thread as `AgentSetting`s, and `thread/settings/update` params for a choice. Pure.
///
/// Contract:
/// - `mode` offers the presets of the TUI `/permissions` picker; settings matching none show as `Custom`.
/// - `collaboration` holds Default or Plan; model and effort come from `model/list`, efforts per model.
/// - Settings without an approval policy offer model and effort only.
/// - `update` throws `AgentError.invalidResponse` for an unknown setting or option.
enum SettingsMapper {
    static let collaboration: AgentSettingID = "collaboration"

    struct Preset: Sendable, Hashable {
        var id: String
        var label: String
        var detail: String
        var approvalPolicy: String
        var reviewer: String
        var sandbox: String
        var style: SettingStyle
    }

    static let presets: [Preset] = [
        Preset(
            id: "read-only", label: "Read Only",
            detail: "Codex can read files in the current workspace. Approval is required to edit files or access the internet.",
            approvalPolicy: "on-request", reviewer: "user", sandbox: "readOnly", style: .readOnly
        ),
        Preset(
            id: "auto", label: "Default",
            detail: "Codex can read and edit files in the current workspace, and run commands. Approval is required to access the internet or edit other files.",
            approvalPolicy: "on-request", reviewer: "user", sandbox: "workspaceWrite", style: .autoEdit
        ),
        Preset(
            id: "auto-review", label: "Approve for me",
            detail: "Codex can edit workspace files and run commands. An automated reviewer evaluates requests for additional access.",
            approvalPolicy: "on-request", reviewer: "auto_review", sandbox: "workspaceWrite", style: .automatic
        ),
        Preset(
            id: "full-access", label: "Full Access",
            detail: "Codex can edit files outside this workspace and access the internet without asking for approval. Exercise caution when using.",
            approvalPolicy: "never", reviewer: "user", sandbox: "dangerFullAccess", style: .unrestricted
        ),
    ]

    static func preset(of settings: WireThreadSettings) -> Preset? {
        guard let policy = settings.approvalPolicy?.stringValue, let sandbox = settings.sandboxPolicy?["type"]?.stringValue else {
            return nil
        }
        let reviewer = settings.approvalsReviewer == "guardian_subagent" ? "auto_review" : settings.approvalsReviewer ?? "user"
        return presets.first { preset in
            preset.approvalPolicy == policy && preset.sandbox == sandbox
                && (preset.approvalPolicy == "never" || preset.reviewer == reviewer)
        }
    }

    static func settings(_ settings: WireThreadSettings, models: [WireModel]) -> [AgentSetting] {
        let current = preset(of: settings)
        let modeOptions = presets.map { SettingOption(id: $0.id, label: $0.label, detail: $0.detail, style: $0.style) }
        let mode = AgentSetting(
            id: .mode, label: "Permissions", options: modeOptions, current: current?.id,
            currentLabel: current == nil ? "Custom" : nil
        )

        let collaborationMode = settings.collaborationMode?.mode ?? "default"
        let collaboration = AgentSetting(
            id: Self.collaboration, label: "Mode",
            options: [SettingOption(id: "default", label: "Default"), SettingOption(id: "plan", label: "Plan", style: .plan)],
            current: collaborationMode
        )

        let modelID = self.model(of: settings)
        var modelOptions = models.filter { $0.hidden != true }.map {
            SettingOption(id: $0.model, label: $0.displayName ?? $0.model, detail: $0.description)
        }
        if let modelID, !modelOptions.contains(where: { $0.id == modelID }) {
            modelOptions.append(SettingOption(id: modelID, label: modelID))
        }
        let model = AgentSetting(id: .model, label: "Model", options: modelOptions, current: modelID)

        let info = models.first { $0.model == modelID }
        let efforts = info?.supportedReasoningEfforts ?? []
        let effortID = effort(of: settings) ?? info?.defaultReasoningEffort
        let effort = AgentSetting(
            id: .effort, label: "Effort",
            options: efforts.map { SettingOption(id: $0.reasoningEffort, label: $0.reasoningEffort.capitalized, detail: $0.description) },
            current: effortID, isEditable: !efforts.isEmpty
        )
        // Without the approval policy (seeded before the first turn) mode and collaboration mode are unknown.
        return settings.approvalPolicy == nil ? [model, effort] : [model, effort, mode, collaboration]
    }

    static func update(
        _ setting: AgentSettingID, to value: String, threadID: String, current settings: WireThreadSettings, models: [WireModel]
    ) throws -> JSONValue {
        var params: [String: JSONValue] = ["threadId": .string(threadID)]
        switch setting {
        case .mode:
            guard let preset = presets.first(where: { $0.id == value }) else {
                throw AgentError.invalidResponse("unknown permissions preset \(value)")
            }
            params["approvalsReviewer"] = .string(preset.reviewer)
            if settings.approvalPolicy?.stringValue != preset.approvalPolicy {
                params["approvalPolicy"] = .string(preset.approvalPolicy)
            }
            // Resending just the sandbox type would reset writable roots, network access, and temporary directory restrictions.
            if settings.sandboxPolicy?["type"]?.stringValue != preset.sandbox {
                params["sandboxPolicy"] = ["type": .string(preset.sandbox)]
            }
        case .model:
            let info = models.first { $0.model == value }
            let supported = info?.supportedReasoningEfforts?.map(\.reasoningEffort) ?? []
            let effort = effort(of: settings).flatMap { supported.contains($0) ? $0 : nil } ?? info?.defaultReasoningEffort
            params["model"] = .string(value)
            if let effort { params["effort"] = .string(effort) }
            params["collaborationMode"] = try collaborationMode(settings.collaborationMode?.mode ?? "default", model: value, effort: effort)
        case .effort:
            params["effort"] = .string(value)
            if let model = model(of: settings) {
                params["collaborationMode"] = try collaborationMode(settings.collaborationMode?.mode ?? "default", model: model, effort: value)
            }
        case collaboration:
            guard value == "default" || value == "plan" else { throw AgentError.invalidResponse("unknown mode \(value)") }
            guard let model = model(of: settings) else { throw AgentError.unavailable("the thread reports no model yet") }
            params["collaborationMode"] = try collaborationMode(value, model: model, effort: effort(of: settings))
        default:
            throw AgentError.unsupported("Setting \(setting.rawValue)")
        }
        return .object(params)
    }

    /// The collaboration mode carries its own model and effort, which win over the thread values; both stay in step.
    private static func collaborationMode(_ mode: String, model: String, effort: String?) throws -> JSONValue {
        try JSONValue(encoding: WireCollaborationMode(
            mode: mode, settings: .init(model: model, reasoning_effort: effort, developer_instructions: nil)
        ))
    }

    private static func model(of settings: WireThreadSettings) -> String? {
        settings.collaborationMode?.settings?.model ?? settings.model
    }

    private static func effort(of settings: WireThreadSettings) -> String? {
        settings.collaborationMode?.settings?.reasoning_effort ?? settings.effort
    }

    static func updateContext(tokens: Int?, window: Int?, in status: inout SessionStatus) {
        // Usage after compaction can omit the model limit even when the token count is current.
        if let window, window > 0 { status.contextWindowSize = window }
        status.contextTokens = tokens
        if let tokens, let limit = status.contextWindowSize, limit > 0 {
            status.contextUsedPercentage = min(100, Double(tokens) / Double(limit) * 100)
        } else {
            status.contextUsedPercentage = nil
        }
    }

    static func updateModel(_ model: String?, previous: inout String?, in status: inout SessionStatus) {
        guard let model else { return }
        defer { previous = model }
        guard let previous, previous != model else { return }
        status.contextWindowSize = nil
        status.contextUsedPercentage = nil
    }

    /// Status values from `thread/tokenUsage/updated`.
    static func apply(_ usage: WireTokenUsage, to status: inout SessionStatus) {
        updateContext(tokens: usage.last.totalTokens, window: usage.modelContextWindow, in: &status)
        status.inputTokens = usage.total.inputTokens
        status.cachedInputTokens = usage.total.cachedInputTokens
        status.outputTokens = usage.total.outputTokens
        status.reasoningOutputTokens = usage.total.reasoningOutputTokens
    }

    /// Status values from `account/rateLimits/updated` or `account/rateLimits/read`.
    static func apply(_ limits: WireRateLimits, to status: inout SessionStatus) {
        status.rateLimits = [limits.primary, limits.secondary].compactMap { window in
            window.map {
                RateLimit(
                    windowMinutes: $0.windowDurationMins,
                    usage: RateLimitWindow(usedPercentage: $0.usedPercent, resetsAt: $0.resetsAt.map { Date(timeIntervalSince1970: $0) })
                )
            }
        }
        if let plan = limits.planType { status.planType = plan }
    }
}
