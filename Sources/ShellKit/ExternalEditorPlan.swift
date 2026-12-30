import Foundation

/// How the app opens the prompt draft in an external editor (`chat:externalEditor`). Pure.
///
/// Claude Code runs `$VISUAL` or `$EDITOR` in its terminal. The app has no terminal for the draft, so only editors
/// with a window qualify: a known GUI editor command from the environment runs with its wait flag, and the draft is
/// read back when the command exits. Anything else (unset, a terminal editor such as `vim`, an unknown command) opens
/// the file in the default text editor of macOS, and the draft follows each save.
/// The command string is split at whitespace; quoting is not supported.
public enum ExternalEditorPlan: Sendable, Hashable {
    /// Runs `executable` with `arguments` followed by the file path; the process exit ends editing.
    case command(executable: String, arguments: [String])
    /// Opens the file in the default text editor; editing ends when the user sends or edits the draft in the app.
    case defaultTextEditor

    /// Editor executables with a window, and the flag that makes each block until the file is closed.
    static let waitFlags: [String: String] = [
        "code": "--wait", "code-insiders": "--wait", "cursor": "--wait", "windsurf": "--wait", "zed": "--wait",
        "subl": "--wait", "mate": "--wait", "bbedit": "--wait", "xed": "--wait",
    ]

    public init(environment: [String: String]) {
        let command = [environment["VISUAL"], environment["EDITOR"]].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let words = command?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
        guard let executable = words.first,
              let flag = Self.waitFlags[URL(fileURLWithPath: executable).lastPathComponent]
        else {
            self = .defaultTextEditor
            return
        }
        var arguments = Array(words.dropFirst())
        if !arguments.contains(flag), !(flag == "--wait" && arguments.contains("-w")) { arguments.append(flag) }
        self = .command(executable: executable, arguments: arguments)
    }
}
