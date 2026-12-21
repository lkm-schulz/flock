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
        case .codex: CodexIntegration.defaultCodexHome
        case .antigravity: AntigravityIntegration.defaultGeminiHome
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
}

package struct ConfigurationField: Sendable {
    package let key: String
    package let title: String
    package let choices: [String]

    package static func fields(_ provider: Provider, permissions: Bool) -> [Self] {
        let model = Self(key: "model", title: provider == .antigravity ? "Model label" : "Model", choices: [])
        switch (provider, permissions) {
        case (.claude, false):
            return [
                model, Self(key: "effortLevel", title: "Effort", choices: Effort.allCases.filter { $0 != .auto }.map(\.rawValue)),
                Self(key: "alwaysThinkingEnabled", title: "Thinking", choices: ["true", "false"]),
                Self(key: "fastMode", title: "Fast mode", choices: ["true", "false"]),
            ]
        case (.claude, true):
            return [Self(key: "permissions.defaultMode", title: "Permission mode", choices: ["default", "acceptEdits", "plan", "dontAsk"])]
        case (.codex, false):
            return [
                model, Self(key: "model_reasoning_effort", title: "Effort", choices: ["minimal", "low", "medium", "high", "xhigh"]),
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
            guard let value = try? table.string(forKey: key) else { throw RuntimeError("Custom value for \(key)") }
            return value
        }
        let root = try Self.json(data)
        guard let value = try target(root)[leaf] else { return nil }
        if boolean, let flag = value.boolValue { return String(flag) }
        if !boolean, let string = value.stringValue { return string }
        throw RuntimeError("Custom value for \(key)")
    }

    private var boolean: Bool { choices == ["true", "false"] }
    private var path: [String] { key.components(separatedBy: ".") }
    private var leaf: String { path.last ?? key }

    private static func json(_ data: Data) throws -> [String: JSONValue] {
        // JSONText scans UTF-8 bytes. JSONSerialization also accepts UTF-16 and byte order marks.
        guard data.first(where: { ![9, 10, 13, 32].contains($0) }) == 123, !data.contains(0),
              let object = try? JSONValue.parse(data).objectValue else { throw RuntimeError("Expected a UTF-8 JSON object") }
        return object
    }

    private func target(_ root: [String: JSONValue]) throws -> [String: JSONValue] {
        guard path.count > 1 else { return root }
        guard let value = root[path[0]] else { return [:] }
        guard let object = value.objectValue else { throw RuntimeError("Invalid \(path[0]) section") }
        return object
    }

    package func save(_ value: String?, replacing previous: String?, provider: Provider, to url: URL) throws {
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
                var root = try Self.json(data)
                if let value {
                    var settings = try target(root)
                    settings[leaf] = boolean ? .bool(value == "true") : .string(value)
                    if path.count == 1 { root = settings } else { root[path[0]] = .object(settings) }
                    result = try JSONText.edited(data, to: .object(root))
                } else {
                    result = try JSONText.removing(path, from: data)
                }
            }
            guard try read(from: result, provider: provider) == value else { throw RuntimeError("Couldn’t verify \(key)") }
            return result
        }
    }

    /// Restrict replacements to ordinary root strings. A matching line inside a multiline value has an incomplete prefix.
    private func editTOML(_ data: Data, value: String?, replacing previous: String?) throws -> Data {
        var source = String(decoding: data, as: UTF8.self)
        let literal = value.map { JSONText.serialized(.string($0)) }
        if previous == nil, let literal {
            return Data("\(key) = \(literal)\n\(source)".utf8)
        }
        let pattern = #"(?m)^[ \t]*"# + key + #"[ \t]*=[ \t]*("(?:[^"\\\r\n]|\\.)*"|'[^'\r\n]*')[ \t]*(?=#|\r?$)"#
        let regex = try NSRegularExpression(pattern: pattern)
        for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let line = Range(match.range, in: source), let quoted = Range(match.range(at: 1), in: source),
                  let prefix = try? TOMLTable(source: String(source[..<line.lowerBound])),
                  !prefix.keys.contains(key) else { continue }
            if let literal {
                source.replaceSubrange(quoted, with: literal)
            } else {
                source.removeSubrange(line)
            }
            return Data(source.utf8)
        }
        throw RuntimeError("Open the file to edit \(key) in this format.")
    }
}
