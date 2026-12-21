import AgentKit
import Foundation
import HerdrKit

/// Button titles for the `permission_suggestions` of a permission request, the "Yes, and ..." options of the terminal
/// dialog. Shapes per Claude Code 2.1.326: `setMode {mode, destination}`, `addRules {rules: [{toolName, ruleContent?}],
/// behavior, destination}` and `addDirectories {directories, destination}`.
public enum PermissionSuggestion {
    public static func title(for suggestion: JSONValue) -> String {
        let scope = suggestion["destination"]?.stringValue.flatMap(Self.scope) ?? ""
        switch suggestion["type"]?.stringValue {
        case "setMode":
            let mode = suggestion["mode"]?.stringValue.flatMap(PermissionMode.init(rawValue:))
            if mode == .acceptEdits { return "Allow and Accept Edits" + scope }
            return "Allow and Switch to " + (mode.map(\.title) ?? suggestion["mode"]?.stringValue ?? "Mode") + scope
        case "addRules", "replaceRules":
            let rules = (suggestion["rules"]?.arrayValue ?? []).compactMap(rule)
            let verb = suggestion["behavior"]?.stringValue == "deny" ? "Always Deny" : "Always Allow"
            return rules.isEmpty ? verb + scope : "\(verb) \(rules.joined(separator: ", "))" + scope
        case "addDirectories":
            let names = (suggestion["directories"]?.arrayValue ?? []).compactMap(\.stringValue)
                .map { ($0 as NSString).lastPathComponent }
            return "Allow Access to \(names.isEmpty ? "Directories" : names.joined(separator: ", "))" + scope
        case let type:
            return "Allow and Apply \(type ?? "Update")" + scope
        }
    }

    /// `Bash(git push:*)` or the bare tool name.
    private static func rule(_ rule: JSONValue) -> String? {
        guard let tool = rule["toolName"]?.stringValue else { return nil }
        guard let content = rule["ruleContent"]?.stringValue, !content.isEmpty else { return tool }
        return "\(tool)(\(content))"
    }

    private static func scope(_ destination: String) -> String? {
        switch destination {
        case "session": " for This Session"
        case "localSettings", "projectSettings": " in This Project"
        case "userSettings": " Everywhere"
        default: nil
        }
    }
}
