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
    /// Model ID of the last request, with the context suffix (`[1m]`) once Claude Code names it.
    private var requestModel: String? { didSet { updateWindow() } }
    /// Context windows by model ID, as `result` events report them.
    private var windows: [String: Int] = [:] { didSet { updateWindow() } }
    private var models: [SettingOption] = []
    private var efforts: [String: Set<String>] = [:]
    /// Display names by model id (`value` and `resolvedModel` of the `initialize` models).
    private var names: [String: String] = [:]

    /// Values of the last request in a transcript.
    mutating func restore(model: String?, tokens: Int?) {
        self.model = model
        requestModel = model
        if let tokens { status.contextTokens = tokens }
    }

    /// A window counts only for the model that reported it.
    private mutating func updateWindow() {
        status.contextModel = requestModel
        status.contextWindowSize = requestModel.flatMap { model in
            if let window = windows[model] { return window }
            // `modelUsage` keeps the suffix, messages leave it out.
            guard ClaudeSettings.baseModel(model) == model else { return nil }
            let matches = windows.filter { ClaudeSettings.baseModel($0.key) == model }
            return matches.count == 1 ? matches.first?.value : nil
        }
    }

    mutating func directory(_ path: String) {
        guard path.hasPrefix("/"), !path.utf8.contains(0), path != status.currentDirectory else { return }
        status.currentDirectory = path
        status.worktree = GitStatus.linkedWorktree(in: path)
    }

    mutating func restoreActivity(_ entries: [TranscriptEntry]) {
        status.clearActivity()
        for entry in entries {
            guard case let .toolCall(call) = entry.content, call.result?.isError == false else { continue }
            postToolUse(["tool_name": .string(call.name), "tool_input": call.input])
        }
    }

    mutating func postToolUse(_ input: JSONValue) {
        let cwd = input["cwd"]?.stringValue
        let result = input["tool_response"]
        let main = input["agent_id"]?.stringValue == nil
        switch input["tool_name"]?.stringValue {
        case "Bash":
            guard let cwd else { return }
            if main { directory(cwd) }
            status.recordActivity(directory: cwd)
        case "EnterWorktree" where main:
            if let path = result?["worktreePath"]?.stringValue ?? cwd { directory(path) }
        case "ExitWorktree" where main:
            // Exit also reports worktreePath, which names the checkout Claude just left.
            if let path = result?["restoredCwd"]?.stringValue ?? cwd { directory(path) }
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            let arguments = input["tool_input"]
            guard let path = result?["filePath"]?.stringValue ?? arguments?["file_path"]?.stringValue
                    ?? arguments?["notebook_path"]?.stringValue,
                  path.hasPrefix("/"), !path.utf8.contains(0) else { return }
            status.recordActivity(directory: URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent().path)
        default: break
        }
    }

    mutating func settings(_ reply: JSONValue) {
        model = reply["applied"]?["model"]?.stringValue ?? model
        effort = reply["applied"]?["effort"]?.stringValue.flatMap(Effort.init) ?? effort
        status.thinkingEnabled = reply["settings"]?["alwaysThinkingEnabled"]?.boolValue ?? status.thinkingEnabled
        if status.fastMode == nil { status.fastMode = reply["settings"]?["fastMode"]?.boolValue }
    }

    /// Stores a 5-hour or weekly window. A report without a percentage keeps the last known value.
    private mutating func rateLimit(_ type: String, percentage: Double?, resetsAt: Date?) {
        let minutes: Int
        switch type {
        case "five_hour": minutes = RateLimit.fiveHours
        case "seven_day": minutes = RateLimit.sevenDays
        default: return
        }
        guard let percentage else { return }
        status.rateLimits.removeAll { $0.windowMinutes == minutes }
        status.rateLimits.append(.init(windowMinutes: minutes, usage: .init(usedPercentage: percentage, resetsAt: resetsAt)))
        status.rateLimits.sort { ($0.windowMinutes ?? 0) < ($1.windowMinutes ?? 0) }
    }

    mutating func usage(_ reply: JSONValue) {
        for type in ["five_hour", "seven_day"] {
            // Percentages from 0 to 100 and ISO 8601 dates here; fractions and epoch seconds in `rate_limit_event`.
            let window = reply["rate_limits"]?[type]
            rateLimit(type, percentage: window?["utilization"]?.doubleValue,
                      resetsAt: window?["resets_at"]?.stringValue.flatMap(TranscriptParser.parseDate))
        }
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
            // Claude fills usage with zeros in replies no model wrote (API failures, cancelled turns), even when the
            // context is unchanged.
            guard !TranscriptParser.isAPIError(object), object["message"]?["model"] != "<synthetic>" else { return }
            if let value = object["message"]?["model"]?.stringValue {
                // Messages leave out the context suffix of the model in use.
                if model.map(ClaudeSettings.baseModel) != value { model = value }
                requestModel = model
            }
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
            // `unifiedWindows` holds every window; the top-level fields describe one and often omit `utilization`.
            var windows = info["unifiedWindows"]?.objectValue ?? [:]
            if let type = info["rateLimitType"]?.stringValue, windows[type] == nil { windows[type] = info }
            for (type, window) in windows {
                rateLimit(type, percentage: window["utilization"]?.doubleValue.map { $0 * 100 },
                          resetsAt: window["resetsAt"]?.doubleValue.map(Date.init(timeIntervalSince1970:)))
            }
        case "result":
            let usage = object["usage"]
            status.inputTokens = usage?["input_tokens"]?.intValue ?? status.inputTokens
            status.outputTokens = usage?["output_tokens"]?.intValue ?? status.outputTokens
            status.cachedInputTokens = usage?["cache_read_input_tokens"]?.intValue ?? status.cachedInputTokens
            status.costUSD = object["total_cost_usd"]?.doubleValue ?? status.costUSD
            status.apiDurationMilliseconds = object["duration_api_ms"]?.intValue ?? status.apiDurationMilliseconds
            let reported = object["modelUsage"]?.objectValue?.compactMapValues { $0["contextWindow"]?.intValue } ?? [:]
            windows.merge(reported) { $1 }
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
                if let model, let allowed = efforts[model] ?? efforts[ClaudeSettings.baseModel(model)] {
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
        } else {
            status.contextUsedPercentage = nil
            status.contextRemainingPercentage = nil
        }
        return status
    }
}
