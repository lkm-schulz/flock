import AgentKit
import Foundation
import HerdrKit

/// Files of one gemini home (`~/.gemini`) that the Antigravity integration reads and changes.
///
/// Layout (docs `antigravity.google/docs/hooks.md`, `statusline.md`; Herdr `integration install antigravity-cli`):
/// - `config/hooks.json`: hook definitions by name; the app owns the name `herdr-view`, Herdr owns `herdr`.
/// - `config/hooks/`: hook scripts; the app copies its approval hook and statusline wrapper here, so the entries keep
///   working when the app bundle moves.
/// - `antigravity-cli/settings.json`: CLI settings with `statusLine`.
/// - `antigravity-cli/brain/<conversation>/.system_generated/logs/transcript_full.jsonl`: the transcript.
struct GeminiHome: Sendable, Hashable {
    var url: URL

    var hooksFile: URL { url.appending(path: "config/hooks.json") }
    var hooksDirectory: URL { url.appending(path: "config/hooks") }
    var settingsFile: URL { url.appending(path: "antigravity-cli/settings.json") }
    var hookScript: URL { hooksDirectory.appending(path: AntigravitySetup.hookScriptName) }
    var statuslineScript: URL { hooksDirectory.appending(path: AntigravitySetup.statuslineScriptName) }

    func transcript(conversation: String) -> URL {
        url.appending(path: "antigravity-cli/brain/\(conversation)/.system_generated/logs/transcript_full.jsonl")
    }
}

/// Config changes the integration makes in a gemini home: approval hook entry and statusline wrapper. Pure apart from
/// `install`, which writes files.
///
/// Contract:
/// - `hooks(_:)` returns `hooks.json` with the entry `herdr-view` set to the approval hook; other entries stay as they
///   are. Throws `AntigravitySetupError.unsupported` for a file that is not a JSON object.
/// - `statusLine(_:)` returns the settings with `statusLine.command` wrapped by the capture script; a command already
///   wrapped stays; without a command, the capture runs below the built-in status line (`stack_with_default`). Throws
///   `AntigravitySetupError.unsupported` for settings that are not a JSON object and a `statusLine` the app cannot wrap.
/// - `install` copies the scripts and edits both files through `ConfigFile`: symlink targets, file modes and one backup
///   (`<target>.herdr-view.bak`) are kept, and a concurrent write by the CLI redoes the edit. Only changed members get
///   new text (`JSONText`), so key order and number literals of the rest stay. Returns whether anything changed.
/// - Every error names the file and the reason.
enum AntigravitySetup {
    static let hookScriptName = "herdr-view-agy-hook.py"
    static let statuslineScriptName = "herdr-view-statusline.sh"
    static let hookEntryName = "herdr-view"
    /// Seconds the CLI waits for the approval hook: its own wait (300 s) plus a margin for the fallback answer.
    static let hookTimeout = 330

    static func hookCommand(_ home: GeminiHome) -> String {
        "python3 -I \(shellQuoted(home.hookScript.path))"
    }

    static func statuslinePrefix(_ home: GeminiHome) -> String {
        "\(shellQuoted(home.statuslineScript.path)) --subdirectory antigravity"
    }

    static func hooks(_ existing: JSONValue?, home: GeminiHome) throws(AntigravitySetupError) -> JSONValue {
        var object = try objectValue(existing, file: home.hooksFile)
        object[hookEntryName] = .object([
            "PreToolUse": .array([.object([
                "matcher": "*",
                "hooks": .array([.object([
                    "type": "command", "command": .string(hookCommand(home)), "timeout": .int(hookTimeout),
                ])]),
            ])]),
        ])
        return .object(object)
    }

    static func hooksInstalled(_ existing: JSONValue?, home: GeminiHome) -> Bool {
        existing?[hookEntryName] == (try? hooks(nil, home: home))?[hookEntryName]
    }

    static func statusLine(_ settings: JSONValue?, home: GeminiHome) throws(AntigravitySetupError) -> JSONValue {
        var object = try objectValue(settings, file: home.settingsFile)
        let prefix = statuslinePrefix(home)
        guard let line = object["statusLine"], line != .null else {
            object["statusLine"] = .object([
                "type": "command", "command": .string(prefix), "stack_with_default": true,
            ])
            return .object(object)
        }
        guard var entry = line.objectValue, (entry["type"]?.stringValue ?? "command") == "command" else {
            throw .unsupported("\(home.settingsFile.path): statusLine has a form HerdrView cannot wrap")
        }
        let command: String
        switch entry["command"] {
        case nil, .null?: command = ""
        case let .string(text)?: command = text
        default: throw .unsupported("\(home.settingsFile.path): statusLine.command is not a string, so HerdrView cannot wrap it")
        }
        if command.hasPrefix(prefix) { return .object(object) }
        if command.contains(statuslineScriptName) {
            throw .unsupported(
                "\(home.settingsFile.path): statusLine.command runs \(statuslineScriptName) in an unknown form: \(command)"
            )
        }
        entry["type"] = "command"
        entry["command"] = .string(command.isEmpty ? prefix : "\(prefix) \(shellQuoted(command))")
        if command.isEmpty, entry["stack_with_default"] == nil { entry["stack_with_default"] = true }
        object["statusLine"] = .object(entry)
        return .object(object)
    }

    /// Nil when the statusline wrapper is in place; otherwise why not.
    static func statusLineProblem(_ settings: JSONValue?, home: GeminiHome) -> String? {
        guard let line = settings?["statusLine"], let command = line["command"]?.stringValue,
              command.hasPrefix(statuslinePrefix(home)) else { return "statusLine does not run the capture script" }
        if line["enabled"]?.boolValue == false { return "statusLine is disabled (enabled: false) in settings.json" }
        return nil
    }

    /// The object of a config file; empty for a missing file.
    private static func objectValue(_ value: JSONValue?, file: URL) throws(AntigravitySetupError) -> [String: JSONValue] {
        guard let value else { return [:] }
        guard let object = value.objectValue else { throw .unsupported("\(file.path) is not a JSON object") }
        return object
    }

    /// Copies `scripts` (by file name) into the hooks directory and merges both config files.
    static func install(home: GeminiHome, scripts: [String: URL]) throws -> Bool {
        var changed = false
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: home.hooksDirectory, withIntermediateDirectories: true)
        } catch {
            throw AntigravitySetupError.io(path: home.hooksDirectory.path, reason: error.localizedDescription)
        }
        for name in [hookScriptName, statuslineScriptName] {
            let data = try bundledScript(name, scripts: scripts)
            let target = home.hooksDirectory.appending(path: name)
            if try ConfigFile.contents(of: target) == data { continue }
            // App-owned files: replaced whole, executable.
            do {
                try data.write(to: target, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            } catch {
                throw AntigravitySetupError.io(path: target.path, reason: error.localizedDescription)
            }
            changed = true
        }
        if try ConfigFile.update(home.hooksFile, edit: { try edited($0, of: home.hooksFile, hooks(_:home:), home: home) }) { changed = true }
        if try ConfigFile.update(home.settingsFile, edit: { try edited($0, of: home.settingsFile, statusLine(_:home:), home: home) }) { changed = true }
        return changed
    }

    /// Whether the copy of the script `name` in the hooks directory equals the bundled one.
    static func scriptCurrent(_ name: String, home: GeminiHome, scripts: [String: URL]) throws -> Bool {
        try ConfigFile.contents(of: home.hooksDirectory.appending(path: name)) == bundledScript(name, scripts: scripts)
    }

    private static func bundledScript(_ name: String, scripts: [String: URL]) throws(AntigravitySetupError) -> Data {
        guard let source = scripts[name] else { throw .missingScript(name) }
        do {
            return try Data(contentsOf: source)
        } catch {
            throw .io(path: source.path, reason: error.localizedDescription)
        }
    }

    /// `transform` applied to the JSON of `data`, the content of `url`; nil when nothing changes. Only the changed
    /// members get new text (`JSONText`); a missing or blank file gets the whole document.
    private static func edited(
        _ data: Data?, of url: URL, _ transform: (JSONValue?, GeminiHome) throws(AntigravitySetupError) -> JSONValue,
        home: GeminiHome
    ) throws -> Data? {
        let value = try parse(data, path: url.path)
        let updated = try transform(value, home)
        guard updated != value else { return nil }
        guard let data, value != nil else { return Data((JSONText.serialized(updated) + "\n").utf8) }
        do {
            return try JSONText.edited(data, to: updated)
        } catch {
            throw AntigravitySetupError.unsupported("\(url.path): \(error.localizedDescription)")
        }
    }

    /// Nil when the file does not exist or holds only white space.
    static func read(_ url: URL) throws -> JSONValue? {
        try parse(ConfigFile.contents(of: url), path: url.path)
    }

    private static func parse(_ data: Data?, path: String) throws(AntigravitySetupError) -> JSONValue? {
        guard let data, !data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) else { return nil }
        do {
            return try JSONValue.parse(data)
        } catch {
            throw .unsupported("\(path) is not valid JSON")
        }
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Failure of `AntigravitySetup`; every case carries the text shown in settings.
enum AntigravitySetupError: Error, Sendable, Hashable, LocalizedError {
    case io(path: String, reason: String)
    /// A config file has a form the app does not change.
    case unsupported(String)
    /// The app bundle lacks a hook script.
    case missingScript(String)

    var errorDescription: String? {
        switch self {
        case let .io(path, reason): "\(path): \(reason)"
        case let .unsupported(reason): reason
        case let .missingScript(name): "HerdrView is missing its hook script \(name)"
        }
    }
}
