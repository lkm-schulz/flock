import AgentKit
import AntigravityKit
import Foundation
import HerdrKit

struct AntigravityStatus {
    var status = SessionStatus()
    var commands: [SlashCommandInfo] = []
    private var configIDs: [AgentSettingID: String] = [:]

    mutating func configure(_ result: JSONValue) {
        guard let config = result["configOptions"]?.arrayValue else { return }
        configIDs.removeAll()
        status.settings = config.compactMap { setting in
            guard let key = setting["id"]?.stringValue else { return nil }
            let id: AgentSettingID
            switch setting["category"]?.stringValue ?? key {
            case "model": id = .model
            case "mode": id = .mode
            case "thought_level", "thoughtLevel", "effort": id = .effort
            default: return nil
            }
            guard configIDs[id] == nil else { return nil }
            configIDs[id] = key
            let choices = setting["options"]?.arrayValue?.flatMap { $0["options"]?.arrayValue ?? [$0] } ?? []
            let options = choices.compactMap { option -> SettingOption? in
                guard let value = option["value"]?.stringValue else { return nil }
                let mode = id == .mode ? StatusMapper.modeOptions.first { $0.id == value } : nil
                return SettingOption(
                    id: value, label: option["name"]?.stringValue ?? value,
                    detail: option["description"]?.stringValue ?? mode?.detail,
                    style: mode?.style ?? .standard, shortLabel: mode?.shortLabel
                )
            }
            return AgentSetting(
                id: id, label: setting["name"]?.stringValue ?? id.rawValue.capitalized,
                options: options, current: setting["currentValue"]?.stringValue, isEditable: !options.isEmpty
            )
        }
    }

    func setting(_ id: AgentSettingID) throws -> AgentSetting {
        guard let setting = status.settings.first(where: { $0.id == id }) else {
            throw AgentError.unsupported(id.rawValue)
        }
        return setting
    }

    func configID(_ id: AgentSettingID, value: String) throws -> String {
        let setting = try setting(id)
        guard let key = configIDs[id], setting.options.contains(where: { $0.id == value }) else {
            throw AgentError.invalidResponse("Choose an available value for \(setting.label).")
        }
        return key
    }

    mutating func updateCommands(_ update: JSONValue) {
        commands = (update["availableCommands"]?.arrayValue ?? []).compactMap {
            guard let name = $0["name"]?.stringValue else { return nil }
            return SlashCommandInfo(
                name: name, description: $0["description"]?.stringValue,
                argumentHint: $0["input"]?["hint"]?.stringValue, source: .builtIn
            )
        }
    }

    var offeredCommands: [SlashCommandInfo] {
        var names = Set<String>()
        let settings = status.settings.map { SlashCommandInfo(name: $0.id.rawValue, source: .builtIn) }
        return (commands + settings).filter { names.insert($0.name).inserted }
    }

    mutating func usage(_ update: JSONValue) {
        if let size = update["size"]?.intValue, size > 0, let used = update["used"]?.intValue, used >= 0 {
            status.contextTokens = used
            status.contextWindowSize = size
            let percentage = Double(used) * 100 / Double(size)
            status.contextUsedPercentage = percentage
            status.contextRemainingPercentage = max(0, 100 - percentage)
            status.exceeds200kTokens = used > 200_000
        }
        if let cost = update["cost"], cost["currency"]?.stringValue?.uppercased() == "USD" {
            status.costUSD = cost["amount"]?.doubleValue
        }
        if let usage = update["usage"] {
            status.inputTokens = usage["inputTokens"]?.intValue
            status.outputTokens = usage["outputTokens"]?.intValue
            status.cachedInputTokens = usage["cachedReadTokens"]?.intValue
            status.reasoningOutputTokens = usage["thoughtTokens"]?.intValue
        }
        if let metadata = update["_meta"]?["antigravity"] {
            StatusMapper.applyMetadata(metadata, to: &status)
            if let tier = metadata["tier"]?.stringValue { status.planType = tier }
            if let quota = metadata["quota"] { status.rateLimits = StatusMapper.rateLimits(quota) }
        }
    }
}
