import Foundation
import HerdrKit

/// Installation state of the HerdrView hooks in the Claude Code user settings, as written by
/// `scripts/install-hooks.sh`.
public struct HookInstallation: Sendable, Hashable {
    public enum Component: String, Sendable, Hashable, CaseIterable {
        /// `hooks.PermissionRequest` running `herdr-view-hook.py`.
        case permissions
        /// `hooks.MessageDisplay` running `herdr-view-stream.py`.
        case stream
        /// `hooks.PreCompact`, `hooks.PostCompact` and `hooks.SessionStart` running `herdr-view-event.py`.
        case events
        /// `statusLine.command` running `herdr-view-statusline.sh`.
        case statusline

        public var script: String {
            switch self {
            case .permissions: "herdr-view-hook.py"
            case .stream: "herdr-view-stream.py"
            case .events: "herdr-view-event.py"
            case .statusline: "herdr-view-statusline.sh"
            }
        }
    }

    public enum State: Sendable, Hashable {
        /// No settings entry runs the script.
        case missing
        /// The entry runs the script at `path`, which exists and can run.
        case installed(path: String)
        /// The entry exists but cannot work; `reason` is shown to the user.
        case broken(path: String, reason: String)
    }

    public var states: [Component: State]

    public init(states: [Component: State]) {
        self.states = states
    }

    public static var defaultSettings: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/settings.json")
    }

    /// Reads `settings`; a missing file means nothing is installed. A statusline whose capture fails (failure log
    /// `logs/statusline.log` in `bridge`, see `hooks/herdr-view-statusline.sh`) is `broken` with the logged reason.
    /// Throws `ClaudeError.io` when the settings file cannot be read or is no JSON object.
    public static func read(
        settings: URL = defaultSettings, bridge: URL = BridgeDirectory.url
    ) throws(ClaudeError) -> HookInstallation {
        let json: JSONValue
        do {
            json = try JSONValue.parse(Data(contentsOf: settings))
        } catch CocoaError.fileReadNoSuchFile {
            json = .object([:])
        } catch {
            throw .io(path: settings.path, reason: error.localizedDescription)
        }
        guard json.objectValue != nil else { throw .io(path: settings.path, reason: "not a JSON object") }
        func hookCommands(_ event: String) -> [String] {
            (json["hooks"]?[event]?.arrayValue ?? []).flatMap { entry in
                (entry["hooks"]?.arrayValue ?? []).compactMap { $0["command"]?.stringValue }
            }
        }
        var states: [Component: State] = [:]
        states[.permissions] = state(of: .permissions, commands: hookCommands("PermissionRequest"))
        states[.stream] = state(of: .stream, commands: hookCommands("MessageDisplay"))
        // Without the PostCompact entry a compaction ends only at its transcript boundary or a timeout; without the
        // SessionStart entry a chat keeps the old conversation after /clear or /resume.
        var events = state(of: .events, commands: hookCommands("PreCompact"))
        if case let .installed(path) = events {
            let missing = ["PostCompact", "SessionStart"].filter { state(of: .events, commands: hookCommands($0)) == .missing }
            if !missing.isEmpty {
                let names = missing.joined(separator: " and ")
                events = .broken(path: path, reason: "\(names) \(missing.count == 1 ? "runs" : "run") no herdr-view-event.py; run the installer again")
            }
        }
        states[.events] = events
        var statusline = state(of: .statusline, commands: json["statusLine"]?["command"]?.stringValue.map { [$0] } ?? [])
        if case let .installed(path) = statusline,
           let log = try? String(contentsOf: bridge.appending(path: "logs/statusline.log"), encoding: .utf8) {
            statusline = .broken(path: path, reason: "Capture fails: \(log.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        states[.statusline] = statusline
        return HookInstallation(states: states)
    }

    private static func state(of component: Component, commands: [String]) -> State {
        let paths = commands.flatMap(shellWords).filter { ($0 as NSString).lastPathComponent == component.script }
        guard let path = paths.first else { return .missing }
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) { return .broken(path: path, reason: "\(path) does not exist") }
        // Python hooks run as `python3 -I <path>`, so they need read access only; the statusline runs directly.
        let runnable = component == .statusline ? fm.isExecutableFile(atPath: path) : fm.isReadableFile(atPath: path)
        if !runnable {
            return .broken(path: path, reason: "\(path) is not \(component == .statusline ? "executable" : "readable")")
        }
        return .installed(path: path)
    }

    /// Splits a POSIX shell command into words (single and double quotes, backslash escapes); no expansion.
    static func shellWords(_ command: String) -> [String] {
        var words: [String] = []
        var word = "", inWord = false
        var quote: Character?
        var escaped = false
        for char in command {
            if escaped {
                word.append(char)
                escaped = false
            } else if quote == "'" {
                if char == "'" { quote = nil } else { word.append(char) }
            } else if char == "\\" {
                escaped = true
                inWord = true
            } else if quote == "\"" {
                if char == "\"" { quote = nil } else { word.append(char) }
            } else if char == "'" || char == "\"" {
                quote = char
                inWord = true
            } else if char.isWhitespace {
                if inWord { words.append(word) }
                word = ""
                inWord = false
            } else {
                word.append(char)
                inWord = true
            }
        }
        if inWord { words.append(word) }
        return words
    }
}
