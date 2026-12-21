import AgentKit
import ClaudeKit
import Foundation
import HerdrKit

struct ClaudeStatus {
    var model: String?
    var mode: PermissionMode?
    var effort: Effort?
    var commands: [SlashCommandInfo] = []
    var status = SessionStatus()
    private var models: [SettingOption] = []
    private var efforts: [String: Set<String>] = [:]
    /// Display names by model id (`value` and `resolvedModel` of the `initialize` models).
    private var names: [String: String] = [:]

    mutating func directory(_ path: String) {
        guard path != status.currentDirectory else { return }
        status.currentDirectory = path
        status.worktree = Self.linkedWorktree(in: path)
    }

    private static func linkedWorktree(in path: String) -> String? {
        var root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        while root.path != "/" {
            let marker = root.appending(path: ".git")
            if FileManager.default.fileExists(atPath: marker.path) {
                guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let size = values.fileSize, size <= 4096,
                      let text = try? String(contentsOf: marker, encoding: .utf8),
                      text.hasPrefix("gitdir: ") else { return nil }
                let components = text.dropFirst("gitdir: ".count).split(separator: "/")
                guard components.dropLast().last == "worktrees" else { return nil }
                return root.lastPathComponent
            }
            root.deleteLastPathComponent()
        }
        return nil
    }

    mutating func settings(_ reply: JSONValue) {
        model = reply["applied"]?["model"]?.stringValue ?? model
        effort = reply["applied"]?["effort"]?.stringValue.flatMap(Effort.init) ?? effort
        status.thinkingEnabled = reply["settings"]?["alwaysThinkingEnabled"]?.boolValue ?? status.thinkingEnabled
        if status.fastMode == nil { status.fastMode = reply["settings"]?["fastMode"]?.boolValue }
    }

    mutating func usage(_ reply: JSONValue) {
        status.linesAdded = reply["session"]?["total_lines_added"]?.intValue ?? status.linesAdded
        status.linesRemoved = reply["session"]?["total_lines_removed"]?.intValue ?? status.linesRemoved
        if let limit = StatusSnapshot(statusline: reply, capturedAt: Date()).spendLimit {
            status.spendLimit = limit
        } else if let extra = reply["rate_limits"]?["extra_usage"] {
            let usd = extra["currency"]?.stringValue?.uppercased() == "USD"
            status.spendLimit = extra["is_enabled"]?.boolValue == true
                ? SpendLimit(usedPercentage: extra["utilization"]?.doubleValue,
                             usedUSD: usd ? extra["used_credits"]?.doubleValue.map { $0 / 100 } : nil,
                             limitUSD: usd ? extra["monthly_limit"]?.doubleValue.map { $0 / 100 } : nil, period: "monthly")
                : nil
        }
    }

    private mutating func fastMode(_ object: JSONValue) {
        switch object["fast_mode_state"]?.stringValue {
        case "on": status.fastMode = true
        case "off", "cooldown": status.fastMode = false
        default: break
        }
    }

    mutating func initialize(_ reply: JSONValue) {
        fastMode(reply)
        mode = reply["current_permission_mode"]?.stringValue.flatMap(PermissionMode.init) ?? mode
        status.version = reply["claude_code_version"]?.stringValue
        status.outputStyle = reply["output_style"]?.stringValue
        for entry in reply["models"]?.arrayValue ?? [] {
            guard let id = entry["value"]?.stringValue else { continue }
            let name = entry["displayName"]?.stringValue
            models.append(.init(id: id, label: name ?? id, detail: entry["description"]?.stringValue,
                                isSecondary: entry["overflow"]?.boolValue == true))
            // The `default` entry names itself "Default (recommended)", not the model it resolves to.
            if let name, id != "default" {
                names[id] = name
                if let resolved = entry["resolvedModel"]?.stringValue, names[resolved] == nil { names[resolved] = name }
            }
            if let values = entry["supportedEffortLevels"]?.arrayValue {
                let levels = Set(values.compactMap(\.stringValue))
                efforts[id] = levels
                if let resolved = entry["resolvedModel"]?.stringValue { efforts[resolved] = levels }
            }
        }
        var names = Set<String>()
        for command in reply["commands"]?.arrayValue ?? [] {
            guard let name = command["name"]?.stringValue, !name.hasPrefix("__"), names.insert(name).inserted else { continue }
            commands.append(.init(name: name, description: command["description"]?.stringValue,
                                  argumentHint: command["argumentHint"]?.stringValue,
                                  source: command["builtin"]?.boolValue == true ? .builtIn : .user))
        }
        for name in ["mode", "model", "effort", "compact", "rewind", "diff"] where names.insert(name).inserted {
            commands.append(.init(name: name, source: .builtIn))
        }
    }

    mutating func consume(_ object: JSONValue) {
        fastMode(object)
        switch object["type"]?.stringValue {
        case "system":
            model = object["model"]?.stringValue ?? model
            mode = object["permissionMode"]?.stringValue.flatMap(PermissionMode.init) ?? mode
            if let cwd = object["cwd"]?.stringValue { directory(cwd) }
            if object["subtype"] == "thinking_tokens" { status.thinkingEnabled = true }
        case "assistant":
            if let value = object["message"]?["model"]?.stringValue, value != "<synthetic>" { model = value }
            if object["message"]?["content"]?.arrayValue?.contains(where: { $0["type"] == "thinking" }) == true {
                status.thinkingEnabled = true
            }
            let usage = object["message"]?["usage"]
            let counts = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
                .compactMap { usage?[$0]?.intValue }
            if !counts.isEmpty { status.contextTokens = counts.reduce(0, +) }
            if let hits = usage?["cache_read_input_tokens"]?.intValue {
                let total = hits + (usage?["cache_creation_input_tokens"]?.intValue ?? 0)
                status.promptCache = PromptCache(isWarm: hits > 0, hitRatio: total > 0 ? Double(hits) / Double(total) : nil)
            }
        case "rate_limit_event":
            guard let info = object["rate_limit_info"] else { return }
            let minutes: Int
            switch info["rateLimitType"]?.stringValue {
            case "five_hour": minutes = RateLimit.fiveHours
            case "seven_day": minutes = RateLimit.sevenDays
            default: return
            }
            let window = RateLimitWindow(usedPercentage: info["utilization"]?.doubleValue.map { $0 * 100 },
                                         resetsAt: info["resetsAt"]?.doubleValue.map(Date.init(timeIntervalSince1970:)))
            status.rateLimits.removeAll { $0.windowMinutes == minutes }
            status.rateLimits.append(.init(windowMinutes: minutes, usage: window))
        case "result":
            let usage = object["usage"]
            status.inputTokens = usage?["input_tokens"]?.intValue ?? status.inputTokens
            status.outputTokens = usage?["output_tokens"]?.intValue ?? status.outputTokens
            status.cachedInputTokens = usage?["cache_read_input_tokens"]?.intValue ?? status.cachedInputTokens
            status.costUSD = object["total_cost_usd"]?.doubleValue ?? status.costUSD
            status.apiDurationMilliseconds = object["duration_api_ms"]?.intValue ?? status.apiDurationMilliseconds
            if let model { status.contextWindowSize = object["modelUsage"]?[model]?["contextWindow"]?.intValue ?? status.contextWindowSize }
            status.idleSince = Date()
        default: break
        }
    }

    mutating func snapshot() -> SessionStatus {
        var settings = ClaudeSettings.settings(
            modelID: model, modelDisplayName: model.map { ClaudeSettings.modelName(of: $0, names: names) },
            effort: effort, mode: mode
        )
        for i in settings.indices {
            switch settings[i].id {
            case .model where !models.isEmpty: settings[i].options = models
            case .effort:
                if let model, let allowed = efforts[model] {
                    settings[i].options.removeAll { $0.id != Effort.auto.rawValue && !allowed.contains($0.id) }
                }
            default: break
            }
        }
        status.settings = settings
        status.capturedAt = Date()
        status.exceeds200kTokens = status.contextTokens.map { $0 > 200_000 }
        if let tokens = status.contextTokens, let window = status.contextWindowSize, window > 0 {
            let used = 100 * Double(tokens) / Double(window)
            status.contextUsedPercentage = used
            status.contextRemainingPercentage = max(0, 100 - used)
        }
        return status
    }
}
