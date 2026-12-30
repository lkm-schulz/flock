import AgentKit
import Foundation
import HerdrKit

/// Settings an agent reads once when it starts or loads a session, so that a change reaches a running session only
/// through a reload. Model, effort, and permissions are left out: a reload keeps those of the session.
package enum LoadedSettings {
    /// The values a session loaded now in `directory` would read, by setting; nil when a file is unreadable.
    package static func current(_ provider: Provider, directory: String) -> [String: String]? {
        current(provider, directory: directory, user: provider.userConfiguration, managed: Provider.managedClaudeSettings)
    }

    static func current(_ provider: Provider, directory: String, user: URL, managed: URL) -> [String: String]? {
        guard provider.canReload else { return nil }
        var result: [String: String] = [:]
        // Lowest precedence first.
        let project = provider.projectConfigurations(from: URL(filePath: directory))
        // Codex lists the folder of the session first, whose file takes precedence over those of its parents.
        let files = [user] + (provider == .codex ? project.reversed() : project)
            + (provider == .claude ? [managed] : [])
        do {
            for file in files {
                guard let data = try ConfigFile.contents(of: file) else { continue }
                if provider == .codex {
                    let threshold = ConfigurationField.codexThreshold
                    if let value = try threshold.read(from: data, provider: provider) { result[threshold.key] = value }
                    continue
                }
                let root = try JSONValue.parse(data)
                for key in ["alwaysThinkingEnabled", "autoCompactWindow"] {
                    if let value = root[key] { result[key] = JSONText.serialized(value) }
                }
                for (model, settings) in root["modelSettings"]?.objectValue ?? [:] {
                    if let value = settings["autoCompactWindow"] {
                        result["modelSettings.\(model).autoCompactWindow"] = JSONText.serialized(value)
                    }
                }
                for (plugin, enabled) in root["enabledPlugins"]?.objectValue ?? [:] {
                    // A plugin turned off equals a plugin never installed.
                    result["enabledPlugins.\(plugin)"] = enabled.boolValue == false ? nil : JSONText.serialized(enabled)
                }
            }
        } catch { return nil }
        return result
    }

    /// Connected sessions of `catalog` loaded with other values than the files hold now.
    @concurrent
    package static func outdated(in catalog: Catalog) async -> Set<String> {
        outdated(in: catalog) { current($0, directory: $1) }
    }

    static func outdated(in catalog: Catalog, current: (Provider, String) -> [String: String]?) -> Set<String> {
        var values: [String: [String: String]?] = [:]
        return Set(catalog.openWorkspaces.flatMap(\.openSessions).compactMap { session in
            guard let loaded = session.loadedSettings, session.status != "disconnected",
                  let provider = session.provider.flatMap(Provider.init), let directory = session.directory else { return nil }
            let key = provider.rawValue + directory
            let now = values[key] ?? current(provider, directory)
            values[key] = .some(now)
            return now == nil || now == loaded ? nil : session.id
        })
    }
}
