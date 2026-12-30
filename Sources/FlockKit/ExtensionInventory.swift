import Foundation
import HerdrKit

package struct InstalledPlugin: Sendable {
    package let selector: String
    package let scope: String?
    package let enabled: Bool?
    package let version: String?

    package var name: String { selector.split(separator: "@", maxSplits: 1).first.map(String.init) ?? selector }
    package var marketplace: String? {
        let parts = selector.split(separator: "@", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : nil
    }

    package static func list(_ data: Data, provider: Provider) throws -> [Self] {
        let document = try JSONValue.parse(data)
        guard let entries = document.arrayValue ?? document["installed"]?.arrayValue ?? document["plugins"]?.arrayValue else {
            throw RuntimeError("Unexpected plugin list format")
        }
        return try entries.map { entry in
            let plugin = entry["plugin"] ?? entry
            guard var name = plugin["id"]?.stringValue ?? plugin["name"]?.stringValue ?? plugin.stringValue else {
                throw RuntimeError("Missing plugin identifier")
            }
            if provider == .codex, !name.contains("@"),
               let marketplace = entry["marketplaceName"]?.stringValue ?? entry["marketplace"]?.stringValue {
                name += "@" + marketplace
            }
            return Self(selector: name, scope: entry["scope"]?.stringValue, enabled: plugin["enabled"]?.boolValue,
                        version: plugin["version"]?.stringValue.flatMap { $0 == "unknown" ? nil : $0 })
        }
    }

    package enum Action: String, Sendable {
        case install = "Install", remove = "Uninstall", enable = "Enable", disable = "Disable", update = "Update"

        package func arguments(provider: Provider, selector: String, scope: String?) throws -> [String] {
            guard selector.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_.-]*(@[a-zA-Z0-9_][a-zA-Z0-9_.-]*)?/) != nil else {
                throw RuntimeError("Enter a plugin name or name@marketplace")
            }
            var verb = rawValue.lowercased()
            if provider == .codex {
                guard selector.contains("@") else { throw RuntimeError("Enter name@marketplace") }
                switch self {
                case .install: verb = "add"
                case .remove: verb = "remove"
                default: throw RuntimeError("Unsupported Codex plugin action")
                }
            }
            var result = ["plugin", verb, selector]
            if provider == .claude {
                guard let scope, ["local", "project", "user"].contains(scope) else {
                    throw RuntimeError("Unsupported plugin scope")
                }
                result += ["--scope", scope]
                if self == .remove { result.append("--keep-data") }
            }
            return result
        }
    }
}

package struct ExtensionSource: Sendable {
    package enum Kind: String, CaseIterable, Sendable {
        case skills = "Skills", hooks = "Hooks", agents = "Agent Definitions"
    }

    package let kind: Kind
    package let scope: String
    package let url: URL
    package let names: [String]
    package let error: String?

    @concurrent
    package static func load(provider: Provider, directory: String) async -> [Self] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let project = URL(filePath: directory)
        switch provider {
        case .claude:
            return sources(.claude, root: provider.configurationHome, scope: "User")
                + sources(.claude, root: project.appending(path: ".claude"), scope: "Project")
        case .codex:
            return sources(.codex, root: provider.configurationHome, scope: "User")
                + [read(.skills, "User", home.appending(path: ".agents/skills"), provider)].compactMap { $0 }
                + Provider.projectDirectories(from: project).flatMap { folder in
                    sources(.codex, root: folder.appending(path: ".codex"), scope: "Project")
                        + [read(.skills, "Project", folder.appending(path: ".agents/skills"), provider)].compactMap { $0 }
                }
        case .antigravity:
            return sources(.antigravity, root: provider.configurationHome.appending(path: "config"), scope: "User")
                + [read(.skills, "Project", project.appending(path: ".agents/skills"), provider)].compactMap { $0 }
        case .terminal: return []
        }
    }

    static func sources(_ provider: Provider, root: URL, scope: String) -> [Self] {
        var files = [read(.skills, scope, root.appending(path: "skills"), provider),
                     read(.agents, scope, root.appending(path: "agents"), provider),
                     read(.hooks, scope, root.appending(path: provider == .claude ? "settings.json" : "hooks.json"), provider)]
        if provider == .claude && scope == "Project" {
            files.append(read(.hooks, "Local", root.appending(path: "settings.local.json"), provider))
        }
        return files.compactMap { $0 }
    }

    static func read(_ kind: Kind, _ scope: String, _ url: URL, _ provider: Provider) -> Self? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return nil }
        do {
            let names: [String]
            if kind == .hooks {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize, size <= 4_194_304 else {
                    throw RuntimeError("Expected a regular file up to 4 MB")
                }
                let document = try JSONValue.parse(Data(contentsOf: url))
                let hooks = provider == .antigravity ? document : document["hooks"]
                names = (hooks?.objectValue ?? [:]).keys.sorted()
            } else {
                let children = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                names = children.compactMap { child -> String? in
                    if kind == .agents && provider != .antigravity {
                        return child.pathExtension == (provider == .codex ? "toml" : "md") ? child.deletingPathExtension().lastPathComponent : nil
                    }
                    return manager.fileExists(atPath: child.appending(path: kind == .skills ? "SKILL.md" : "agent.md").path)
                        ? child.lastPathComponent : nil
                }.sorted()
            }
            return Self(kind: kind, scope: scope, url: url, names: names, error: nil)
        } catch {
            return Self(kind: kind, scope: scope, url: url, names: [], error: error.localizedDescription)
        }
    }
}
