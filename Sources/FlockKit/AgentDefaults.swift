import AgentKit
import Foundation

/// Settings an agent reads from its configuration files: the user defaults, and the files that take precedence.
package struct AgentDefaults: Sendable {
    /// Content of one setting in one file; `problem` replaces a value the app cannot interpret.
    package struct Value: Sendable, Equatable {
        package var stored: String?
        package var problem: String?

        package init(stored: String? = nil, problem: String? = nil) {
            self.stored = stored
            self.problem = problem
        }
    }

    /// A project file that sets a field.
    package struct Override: Sendable, Identifiable {
        package let field: ConfigurationField
        package let project: URL
        package let file: URL
        package let value: Value
        package var id: [String] { [file.path, field.key] }
    }

    /// Why the user configuration is unreadable; `values` is empty then.
    package private(set) var problem: String?
    /// User defaults by `ConfigurationField.key`, one entry per field.
    package private(set) var values: [String: Value] = [:]
    /// Auto-compact windows of single models in the user configuration of Claude Code; their values are in `values`.
    package private(set) var windows: [ConfigurationField] = []
    /// Why the windows of single models are unreadable.
    package private(set) var windowsProblem: String?
    /// Values set by the administrator of the Mac, by field key. No other file changes them.
    package private(set) var managed: [String: Value] = [:]
    /// Fields set in project files.
    package private(set) var overrides: [Override] = []

    /// Reads the defaults of `provider` and the overrides in the projects of `directories`.
    @concurrent
    package static func load(_ provider: Provider, directories: [String]) async -> Self {
        load(provider, directories: directories, user: provider.userConfiguration, managed: Provider.managedClaudeSettings)
    }

    static func load(_ provider: Provider, directories: [String], user: URL, managed: URL) -> Self {
        let fields = ConfigurationField.all(provider)
        var result = Self()
        do {
            let data = try ConfigFile.contents(of: user)
            if provider == .claude {
                do { result.windows = try ConfigurationField.modelWindows(from: data) } catch {
                    result.windowsProblem = error.localizedDescription
                }
            }
            for field in fields + result.windows { result.values[field.key] = value(field, in: data, provider) }
        } catch { result.problem = error.localizedDescription }
        if provider == .claude, let data = try? ConfigFile.contents(of: managed) {
            for field in fields + windows(in: data, provider) {
                let value = value(field, in: data, provider)
                if value != Value() { result.managed[field.key] = value }
            }
        }
        // A session in the home directory reads the user file as its project file.
        var seen: Set = [user.standardizedFileURL.path]
        for directory in directories {
            for file in provider.projectConfigurations(from: URL(filePath: directory, directoryHint: .isDirectory))
            where seen.insert(file.standardizedFileURL.path).inserted {
                guard let data = try? ConfigFile.contents(of: file) else { continue }
                let project = file.deletingLastPathComponent().deletingLastPathComponent()
                for field in fields + windows(in: data, provider) {
                    let value = value(field, in: data, provider)
                    guard value != Value() else { continue }
                    result.overrides.append(Override(field: field, project: project, file: file, value: value))
                }
            }
        }
        return result
    }

    private static func windows(in data: Data?, _ provider: Provider) -> [ConfigurationField] {
        provider == .claude ? (try? ConfigurationField.modelWindows(from: data)) ?? [] : []
    }

    private static func value(_ field: ConfigurationField, in data: Data?, _ provider: Provider) -> Value {
        do {
            return Value(stored: try field.read(from: data, provider: provider))
        } catch { return Value(problem: error.localizedDescription) }
    }
}

/// A file or folder an agent reads its configuration or instructions from.
package struct AgentFile: Sendable, Identifiable {
    package enum Scope: Sendable { case user, project, managed }

    package let url: URL
    package let scope: Scope
    package let isFolder: Bool
    package var id: URL { url }
    /// Claude Code keeps the memory of every project below `projects`.
    package var title: String { url.lastPathComponent == "projects" ? "Project Memory" : url.lastPathComponent }

    /// Settings files that exist, for a session in `directory`.
    @concurrent
    package static func configuration(_ provider: Provider, directory: String) async -> [Self] {
        existing([(provider.userConfiguration, .user)]
            + provider.projectConfigurations(from: URL(filePath: directory)).map { ($0, .project) }
            + (provider == .claude
                ? [(Provider.managedClaudeSettings, .managed)] : []))
    }

    /// Instruction and memory files that exist, for a session in `directory`.
    @concurrent
    package static func instructions(_ provider: Provider, directory: String) async -> [Self] {
        let user: [String]
        let project: [String]
        switch provider {
        case .claude:
            user = ["CLAUDE.md", "rules", "projects"]
            project = ["CLAUDE.md", "CLAUDE.local.md", ".claude/CLAUDE.md", ".claude/rules"]
        case .codex:
            user = ["AGENTS.override.md", "AGENTS.md", "memories"]
            project = ["AGENTS.override.md", "AGENTS.md"]
        case .antigravity:
            user = ["GEMINI.md"]
            project = ["GEMINI.md", "AGENTS.md", ".agents/rules"]
        case .terminal: return []
        }
        var candidates = user.map { (provider.configurationHome.appending(path: $0), Scope.user) }
        var folder = URL(filePath: directory).standardizedFileURL
        while folder.path != "/" {
            candidates += project.map { (folder.appending(path: $0), .project) }
            if provider == .codex, FileManager.default.fileExists(atPath: folder.appending(path: ".git").path) { break }
            folder.deleteLastPathComponent()
        }
        return existing(candidates)
    }

    private static func existing(_ candidates: [(URL, Scope)]) -> [Self] {
        var seen = Set<String>()
        return candidates.compactMap { url, scope in
            var folder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &folder),
                  seen.insert(url.standardizedFileURL.path).inserted else { return nil }
            return Self(url: url, scope: scope, isFolder: folder.boolValue)
        }
    }
}
