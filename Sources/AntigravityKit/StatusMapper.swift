import AgentKit
import Foundation
import HerdrKit

/// Maps status JSON of Antigravity CLI (docs `antigravity.google/docs/statusline.md`) to `SessionStatus` values. Pure.
package enum StatusMapper {
    package static func applyMetadata(_ json: JSONValue, to status: inout SessionStatus) {
        status.projectDirectory = json["workspace"]?["project_dir"]?.stringValue ?? status.projectDirectory
        status.agentName = json["agent"]?["name"]?.stringValue ?? status.agentName
        status.vimMode = json["vim"]?["mode"]?.stringValue ?? status.vimMode
        status.exceeds200kTokens = json["exceeds_200k_tokens"]?.boolValue ?? status.exceeds200kTokens
    }

    package static let modeOptions = [
        SettingOption(id: "default", label: "Default", detail: "Asks before edits and commands"),
        SettingOption(id: "accept-edits", label: "Accept Edits", detail: "Workspace edits run without asking", style: .autoEdit, shortLabel: "Edits"),
        SettingOption(id: "auto", label: "Auto", detail: "Workspace edits and safe commands run without asking", style: .automatic),
        SettingOption(id: "plan", label: "Plan", detail: "Outlines steps before writing code", style: .plan),
    ]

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
