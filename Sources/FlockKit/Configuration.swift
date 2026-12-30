import AgentKit
import AntigravityKit
import ClaudeKit
import CodexKit
import Foundation
import HerdrKit
import TOMLDecoder

extension Provider {
    package static func projectDirectories(from directory: URL) -> [URL] {
        var folder = directory.standardizedFileURL
        var folders: [URL] = []
        while folder.path != "/" {
            folders.append(folder)
            if FileManager.default.fileExists(atPath: folder.appending(path: ".git").path) { return folders }
            folder.deleteLastPathComponent()
        }
        return [directory]
    }

    package var configurationHome: URL {
        switch self {
        case .codex: CodexHome.defaultURL
        case .antigravity: GeminiHome.defaultURL
        case .claude:
            if let path = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !path.isEmpty {
                URL(filePath: path)
            } else {
                URL.homeDirectory.appending(path: ".claude")
            }
        case .terminal: URL.homeDirectory
        }
    }

    package var userConfiguration: URL {
        switch self {
        case .codex: configurationHome.appending(path: "config.toml")
        case .antigravity: configurationHome.appending(path: "antigravity-cli/settings.json")
        case .claude: configurationHome.appending(path: "settings.json")
        case .terminal: configurationHome
        }
    }

    static let managedClaudeSettings = URL(filePath: "/Library/Application Support/ClaudeCode/managed-settings.json")

    /// Settings files of the projects containing `directory`; they need not exist.
    func projectConfigurations(from directory: URL) -> [URL] {
        switch self {
        case .claude: ["settings.json", "settings.local.json"].map { directory.appending(path: ".claude/\($0)") }
        case .codex: Self.projectDirectories(from: directory).map { $0.appending(path: ".codex/config.toml") }
        case .antigravity, .terminal: []
        }
    }
}

package struct ConfigurationField: Sendable {
    package let key: String
    package let title: String
    package let choices: [String]
    package private(set) var windowModelID: String?

    private static let claudeWindow = Self(
        key: "autoCompactWindow", title: "Auto-compact window",
        choices: (1...10).map { String($0 * 100_000) }
    )
    package var isClaudeWindow: Bool { key == Self.claudeWindow.key || windowModelID != nil }

    package static func modelWindows(from data: Data?) throws -> [Self] {
        guard let data, let settings = try json(data)["modelSettings"] else { return [] }
        guard let models = settings.objectValue else { throw RuntimeError("Invalid modelSettings section") }
        let names = Dictionary(grouping: models.keys) { ClaudeSettings.modelName(of: $0) }
        return models.keys.sorted().map { id in
            let name = ClaudeSettings.modelName(of: id)
            let label = names[name]?.count == 1 ? name : id
            return Self(key: "modelSettings.\(id).\(claudeWindow.key)", title: label,
                        choices: ["auto"] + claudeWindow.choices, windowModelID: id)
        }
    }

    static let codexThreshold = Self(
        key: "model_auto_compact_token_limit", title: "Auto-compaction threshold (tokens)", choices: []
    )

    package static func all(_ provider: Provider) -> [Self] {
        fields(provider, permissions: false) + fields(provider, permissions: true)
    }

    /// Values the menu of a free-text field offers, with their titles; empty when the agent has no fixed list.
    package func suggestions(_ provider: Provider) -> [(value: String, title: String)] {
        guard key == "model", provider == .claude else { return [] }
        return ClaudeSettings.models.filter { $0.alias != "default" }.map { ($0.alias, $0.title) }
    }

    /// Title of `value` in menus; values the app doesn't know stay as stored.
    package func label(_ value: String, provider: Provider) -> String {
        if isClaudeWindow, let tokens = Int(value) {
            if tokens == 1_000_000 { return "1M tokens" }
            return tokens.isMultiple(of: 1_000) ? "\(tokens / 1_000)k tokens" : "\(tokens.formatted()) tokens"
        }
        if let suggestion = suggestions(provider).first(where: { $0.value == value }) { return suggestion.title }
        // Claude Code has modes the app names but doesn't offer as a default.
        guard choices.contains(value) else {
            return key == "permissions.defaultMode" ? PermissionMode(rawValue: value)?.title ?? value : value
        }
        return switch value {
        case "true": "On"
        case "false": "Off"
        case "": "Ask Before Edits"
        case "acceptEdits": "Accept Edits"
        case "dontAsk": "Don’t Ask"
        case "default": "Ask"
        default: value.replacingOccurrences(of: "-", with: " ").localizedCapitalized
        }
    }

    /// Effect of a permission value, for display below the field.
    package func detail(_ value: String) -> String? {
        switch (key, value) {
        case ("permissions.defaultMode", "default"): "Asks before editing files and running commands."
        case ("permissions.defaultMode", "acceptEdits"): "Edits files without asking."
        case ("permissions.defaultMode", "plan"): "Explores and proposes a plan before editing."
        case ("permissions.defaultMode", "dontAsk"): "Denies tools that aren’t already allowed."
        case ("approval_policy", "untrusted"): "Asks before running commands that aren’t trusted."
        case ("approval_policy", "on-request"): "Codex decides when to ask."
        case ("approval_policy", "never"): "Never asks for approval."
        case ("sandbox_mode", "read-only"): "Reads files without changing them."
        case ("sandbox_mode", "workspace-write"): "Changes files in the working directory only."
        default: nil
        }
    }

    /// The setting has no effect in sessions Flock starts: Claude Code ignores the `fastMode` of the files in
    /// stream-json sessions, and `agy acp` ignores the model and the agent mode.
    package func isTerminalOnly(_ provider: Provider) -> Bool {
        switch provider {
        case .claude: key == "fastMode"
        case .antigravity: key == "model" || key == "agentMode"
        case .codex, .terminal: false
        }
    }

    package static func fields(_ provider: Provider, permissions: Bool) -> [Self] {
        let model = Self(key: "model", title: provider == .antigravity ? "Model label" : "Model", choices: [])
        switch (provider, permissions) {
        case (.claude, false):
            return [
                model, Self(key: "effortLevel", title: "Effort", choices: Effort.allCases.filter { $0 != .auto }.map(\.rawValue)),
                Self(key: "alwaysThinkingEnabled", title: "Thinking", choices: ["true", "false"]),
                claudeWindow,
                Self(key: "fastMode", title: "Fast mode", choices: ["true", "false"]),
            ]
        case (.claude, true):
            return [Self(key: "permissions.defaultMode", title: "Permission mode", choices: ["default", "acceptEdits", "plan", "dontAsk"])]
        case (.codex, false):
            return [
                model, Self(key: "model_reasoning_effort", title: "Effort", choices: ["minimal", "low", "medium", "high", "xhigh"]),
                codexThreshold,
            ]
        case (.codex, true):
            return [
                Self(key: "approval_policy", title: "Approval policy", choices: ["untrusted", "on-request", "never"]),
                Self(key: "sandbox_mode", title: "Sandbox", choices: ["read-only", "workspace-write"]),
            ]
        case (.antigravity, false): return [model]
        case (.antigravity, true):
            return [
                Self(key: "agentMode", title: "Agent mode", choices: ["", "accept-edits", "auto", "plan"]),
                Self(key: "toolPermission", title: "Tool permission", choices: ["strict", "request-review", "proceed-in-sandbox"]),
                Self(key: "enableTerminalSandbox", title: "Terminal sandbox", choices: ["true", "false"]),
            ]
        case (.terminal, _): return []
        }
    }

    package func read(from data: Data?, provider: Provider) throws -> String? {
        guard let data else { return nil }
        if provider == .codex {
            guard let source = String(data: data, encoding: .utf8), let table = try? TOMLTable(source: source) else {
                throw RuntimeError("Invalid TOML")
            }
            guard table.keys.contains(key) else { return nil }
            if key == Self.codexThreshold.key {
                guard let value = try? table.integer(forKey: key) else { throw RuntimeError("Expected a token count") }
                return String(value)
            }
            guard let value = try? table.string(forKey: key) else { throw RuntimeError("Custom value for \(key)") }
            return value
        }
        let root = try Self.json(data)
        guard let value = try target(root)[leaf] else { return nil }
        if isClaudeWindow {
            if windowModelID != nil, value.stringValue == "auto" { return "auto" }
            guard let tokens = value.intValue, tokens >= 100_000 else {
                throw RuntimeError("Expected at least 100,000 tokens")
            }
            return String(tokens)
        }
        if boolean, let flag = value.boolValue { return String(flag) }
        if !boolean, let string = value.stringValue { return string }
        throw RuntimeError("Custom value for \(key)")
    }

    private var boolean: Bool { choices == ["true", "false"] }
    private var path: [String] {
        if let windowModelID { return ["modelSettings", windowModelID, Self.claudeWindow.key] }
        return key.components(separatedBy: ".")
    }
    private var leaf: String { path.last ?? key }

    private static func json(_ data: Data) throws -> [String: JSONValue] {
        // JSONText scans UTF-8 bytes. JSONSerialization also accepts UTF-16 and byte order marks.
        guard data.first(where: { ![9, 10, 13, 32].contains($0) }) == 123, !data.contains(0),
              let object = try? JSONValue.parse(data).objectValue else { throw RuntimeError("Expected a UTF-8 JSON object") }
        return object
    }

    private func target(_ root: [String: JSONValue]) throws -> [String: JSONValue] {
        var object = root
        for component in path.dropLast() {
            guard let value = object[component] else { return [:] }
            guard let child = value.objectValue else { throw RuntimeError("Invalid \(component) section") }
            object = child
        }
        return object
    }

    private func setting(_ value: JSONValue, in root: JSONValue, at path: ArraySlice<String>) throws -> JSONValue {
        guard let component = path.first else { return value }
        guard var object = root.objectValue else { throw RuntimeError("Invalid settings for \(key)") }
        object[component] = try setting(value, in: object[component] ?? .object([:]), at: path.dropFirst())
        return .object(object)
    }

    @discardableResult
    package func save(_ value: String?, replacing previous: String?, provider: Provider, to url: URL) throws -> String? {
        var value = value
        if let input = value, key == Self.codexThreshold.key {
            guard let number = Int(input), number > 0 else {
                throw RuntimeError("Enter a positive whole number of tokens.")
            }
            value = String(number)
        }
        if let value, choices.isEmpty ? value.isEmpty || value.contains(where: \.isNewline) : !choices.contains(value) {
            throw RuntimeError("Invalid value for \(key)")
        }
        try ConfigFile.update(url) { current in
            guard try read(from: current, provider: provider) == previous else {
                throw RuntimeError("Setting changed on disk. Refresh before editing.")
            }
            guard value != previous else { return nil }
            let result: Data
            if provider == .codex {
                result = try editTOML(current ?? Data(), value: value, replacing: previous)
            } else {
                let data = current ?? Data("{}\n".utf8)
                let root = try Self.json(data)
                if let value {
                    let stored: JSONValue
                    if isClaudeWindow, let tokens = Int(value) {
                        stored = .int(tokens)
                    } else {
                        stored = boolean ? .bool(value == "true") : .string(value)
                    }
                    result = try JSONText.edited(data, to: setting(stored, in: .object(root), at: path[...]))
                } else {
                    result = try JSONText.removing(path, from: data)
                }
            }
            guard try read(from: result, provider: provider) == value else { throw RuntimeError("Couldn’t verify \(key)") }
            return result
        }
        return value
    }

    /// Restrict replacements to ordinary root strings and integers. A matching line inside a multiline value has an incomplete prefix.
    private func editTOML(_ data: Data, value: String?, replacing previous: String?) throws -> Data {
        var source = String(decoding: data, as: UTF8.self)
        let integer = key == Self.codexThreshold.key
        let literal = value.map { integer ? $0 : JSONText.serialized(.string($0)) }
        if previous == nil, let literal {
            return Data("\(key) = \(literal)\n\(source)".utf8)
        }
        let assignmentKey = integer ? #"(?:\#(key)|"\#(key)"|'\#(key)')"# : key
        let scalar = integer ? #"[+-]?[0-9][0-9A-Fa-f_oxb]*"# : #""(?:[^"\\\r\n]|\\.)*"|'[^'\r\n]*'"#
        let pattern = #"(?m)^[ \t]*"# + assignmentKey + #"[ \t]*=[ \t]*("# + scalar + #")[ \t]*(?=#|\r?$)"#
        let regex = try NSRegularExpression(pattern: pattern)
        for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let line = Range(match.range, in: source), let token = Range(match.range(at: 1), in: source),
                  let prefix = try? TOMLTable(source: String(source[..<line.lowerBound])),
                  !prefix.keys.contains(key) else { continue }
            if let literal {
                source.replaceSubrange(token, with: literal)
            } else {
                source.removeSubrange(line)
            }
            return Data(source.utf8)
        }
        throw RuntimeError("Open the file to edit \(key) in this format.")
    }
}
