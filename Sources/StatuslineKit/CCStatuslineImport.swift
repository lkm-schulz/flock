import Foundation
import HerdrKit

/// One-shot conversion of a ccstatusline configuration (`~/.config/ccstatusline/settings.json`, format version 4) into
/// a `StatuslineLayout`. Pure; the app never reads the ccstatusline file except on an explicit import.
///
/// Mapping: widgets of `lines[0]` in order; `separator` and `flex-separator` start a new run, every other widget joins
/// the run before it, as ccstatusline prints widgets between separators without gaps. `custom-text` and
/// `custom-symbol` become text items. The separator style follows the `character` of the first separator widget
/// (`|` when absent). Widget types without an app widget are left out and listed in `skippedTypes`; colors, padding,
/// powerline and further lines are ignored.
public struct CCStatuslineImport: Sendable, Hashable {
    public var layout: StatuslineLayout
    /// ccstatusline widget types without an app widget, each once, in order of appearance.
    public var skippedTypes: [String]

    public static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".config/ccstatusline/settings.json")

    /// App widget of each ccstatusline widget type that has one.
    static let widgets: [String: StatuslineWidget] = [
        "model": .model,
        "thinking-effort": .effort,
        "context-length": .contextTokens,
        "context-percentage": .contextUsed,
        "context-window": .contextWindow,
        "tokens-input": .inputTokens,
        "tokens-output": .outputTokens,
        "session-cost": .cost,
        "session-clock": .sessionDuration,
        "cache-timer": .cacheTimer,
        "session-usage": .fiveHourUsage,
        "weekly-usage": .sevenDayUsage,
        "reset-timer": .fiveHourReset,
        "weekly-reset-timer": .sevenDayReset,
        "git-branch": .gitBranch,
        "git-status": .gitStatus,
        "git-staged": .gitStatus,
        "git-unstaged": .gitStatus,
        "git-untracked": .gitStatus,
        "git-ahead-behind": .gitAheadBehind,
        "git-worktree": .worktree,
        "current-working-dir": .directory,
        "claude-session-id": .sessionID,
        "session-name": .sessionName,
        "version": .version,
        "output-style": .outputStyle,
        "vim-mode": .vimMode,
    ]

    /// Throws `StatuslineError.invalidImport` naming `path` when `data` is no JSON object with a `lines` array.
    public init(settings data: Data, path: String = defaultURL.path) throws(StatuslineError) {
        let json: JSONValue
        do {
            json = try JSONValue.parse(data)
        } catch {
            throw .invalidImport(path: path, reason: "no valid JSON (\(error.localizedDescription))")
        }
        guard let lines = json["lines"]?.arrayValue else { throw .invalidImport(path: path, reason: "no \"lines\" array") }
        var items: [StatuslineItem] = []
        var skipped: [String] = []
        var separator: StatuslineSeparator?
        var startsRun = true
        for widget in lines.first?.arrayValue ?? [] {
            let type = widget["type"]?.stringValue ?? ""
            switch type {
            case "separator", "flex-separator":
                if separator == nil, type == "separator" { separator = Self.separator(widget["character"]?.stringValue ?? "|") }
                startsRun = true
                continue
            case "custom-text", "custom-symbol":
                let text = widget[type == "custom-text" ? "customText" : "customSymbol"]?.stringValue ?? ""
                items.append(.text(text, joinsPrevious: !startsRun))
            default:
                guard let mapped = Self.widgets[type] else {
                    if !skipped.contains(type) { skipped.append(type) }
                    continue
                }
                items.append(StatuslineItem(mapped, joinsPrevious: !startsRun))
            }
            startsRun = false
        }
        layout = StatuslineLayout(items: items, separator: separator ?? .bar).normalized()
        skippedTypes = skipped
    }

    /// Reads and converts the file at `url`. Throws `StatuslineError.io` when the file cannot be read (also when it
    /// is missing), `invalidImport` when it is malformed.
    public static func read(from url: URL = defaultURL) throws(StatuslineError) -> CCStatuslineImport {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .io(path: url.path, reason: error.localizedDescription)
        }
        return try CCStatuslineImport(settings: data, path: url.path)
    }

    private static func separator(_ character: String) -> StatuslineSeparator {
        switch character.trimmingCharacters(in: .whitespaces) {
        case "": .space
        case "\u{00B7}", "\u{2022}", "\u{2219}": .dot
        case "/", "\u{2215}": .slash
        default: .bar
        }
    }
}
