import AgentKit
import Foundation
import HerdrKit

/// Maps the statusline JSON of Antigravity CLI (docs `antigravity.google/docs/statusline.md`, fixture
/// `status-tool-pending.json`) to `SessionStatus`. Pure.
///
/// Settings:
/// - `model`: read-only; the CLI has no documented way to pick a model by name from outside its picker.
/// - `effort`: editable through `/effort <level>`; the levels a model offers vary, so the session confirms a change by
///   reading the status back.
/// - `mode`: editable through Shift+Tab, which cycles `modes` in order; the statusline omits `cycle_mode` in the default
///   mode.
package enum StatusMapper {
    static let efforts = ["low", "medium", "high", "xhigh", "max"]
    /// Shift+Tab order of the CLI (docs `modes.md`); the CLI skips `auto` where the account or platform lacks it.
    static let modes = ["default", "accept-edits", "auto", "plan"]

    static func status(_ json: JSONValue, capturedAt: Date = Date()) -> SessionStatus {
        var status = SessionStatus(capturedAt: capturedAt)
        let model = json["model"]
        status.settings = [
            AgentSetting(
                id: .model, label: "Model", current: model?["id"]?.stringValue,
                currentLabel: model?["display_name"]?.stringValue, isEditable: false
            ),
            AgentSetting(
                id: .effort, label: "Effort",
                options: efforts.map { SettingOption(id: $0, label: effortLabel($0)) },
                current: model?["effort"]?.stringValue
            ),
            AgentSetting(id: .mode, label: "Mode", options: modeOptions, current: mode(json)),
        ]
        status.sessionID = json["conversation_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        status.sessionName = json["conversation_title"]?.stringValue
        let context = json["context_window"]
        status.contextUsedPercentage = context?["used_percentage"]?.doubleValue
        status.contextRemainingPercentage = context?["remaining_percentage"]?.doubleValue
        status.contextWindowSize = context?["context_window_size"]?.intValue
        status.inputTokens = context?["total_input_tokens"]?.intValue
        status.outputTokens = context?["total_output_tokens"]?.intValue
        if let usage = context?["current_usage"] {
            let parts = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                .compactMap { usage[$0]?.intValue }
            status.contextTokens = parts.isEmpty ? nil : parts.reduce(0, +)
            status.cachedInputTokens = usage["cache_read_input_tokens"]?.intValue
        }
        status.costUSD = json["cost"]?["total_usd"]?.doubleValue
        status.currentDirectory = json["workspace"]?["current_dir"]?.stringValue ?? json["cwd"]?.stringValue
        applyMetadata(json, to: &status)
        status.rateLimits = rateLimits(json["quota"])
        status.planType = json["plan_tier"]?.stringValue
        status.version = json["version"]?.stringValue
        return status
    }

    package static func applyMetadata(_ json: JSONValue, to status: inout SessionStatus) {
        status.projectDirectory = json["workspace"]?["project_dir"]?.stringValue ?? status.projectDirectory
        status.agentName = json["agent"]?["name"]?.stringValue ?? status.agentName
        status.vimMode = json["vim"]?["mode"]?.stringValue ?? status.vimMode
        status.exceeds200kTokens = json["exceeds_200k_tokens"]?.boolValue ?? status.exceeds200kTokens
    }

    /// The `cycle_mode` of the statusline, `default` when omitted.
    static func mode(_ json: JSONValue) -> String {
        json["cycle_mode"]?.stringValue ?? "default"
    }

    package static let modeOptions = [
        SettingOption(id: "default", label: "Default", detail: "Asks before edits and commands"),
        SettingOption(id: "accept-edits", label: "Accept Edits", detail: "Workspace edits run without asking", style: .autoEdit, shortLabel: "Edits"),
        SettingOption(id: "auto", label: "Auto", detail: "Workspace edits and safe commands run without asking", style: .automatic),
        SettingOption(id: "plan", label: "Plan", detail: "Outlines steps before writing code", style: .plan),
    ]

    private static func effortLabel(_ id: String) -> String {
        switch id {
        case "xhigh": "Extra High"
        default: id.prefix(1).uppercased() + id.dropFirst()
        }
    }

    /// `quota` holds one entry per quota with `remaining_fraction` and `reset_time`; only the weekly quota has a known
    /// window length, so other entries are dropped.
    package static func rateLimits(_ quota: JSONValue?) -> [RateLimit] {
        guard let entries = quota?.objectValue else { return [] }
        return entries.keys.sorted().compactMap { key in
            guard key.hasSuffix("-weekly"), let entry = entries[key] else { return nil }
            let used = entry["remaining_fraction"]?.doubleValue.map { (1 - $0) * 100 }
            let reset = entry["reset_time"]?.stringValue.flatMap { try? Date.ISO8601FormatStyle().parse($0) }
            return RateLimit(windowMinutes: RateLimit.sevenDays, usage: RateLimitWindow(usedPercentage: used, resetsAt: reset))
        }
    }
}
