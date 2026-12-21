import AgentKit
import Foundation

extension SlashCommand {
    /// Claude Code answers the command with a TUI dialog or panel the chat cannot show, so the chat shows the terminal
    /// while it is open. Observed with Claude Code 2.1.327 (docs/research/claude-code.md, TUI Dialogs).
    /// Only commands without arguments: `/resume <name>` resumes without a dialog; other commands with arguments were
    /// not probed.
    public var opensTUIDialog: Bool { arguments.isEmpty && (Self.dialogCommands.contains(name) || opensDiffPanel) }

    /// `/diff` opens a side panel next to a usable prompt input instead of a dialog replacing the input, so the panel
    /// close shows in `DiffPanel.shows(screen:)`, not in the prompt input.
    public var opensDiffPanel: Bool { arguments.isEmpty && name == "diff" }

    /// Built-ins that open a dialog replacing the prompt input when sent without arguments. Left out: `/rename` (names
    /// the session itself), `/agents` (removed), `/output-style`, `/context` (print to the transcript), `/doctor` (a
    /// prompt to the model in 2.1.327).
    static let dialogCommands: Set<String> = [
        "add-dir", "config", "effort", "export", "help", "hooks", "mcp", "memory", "model", "permissions", "plugin", "resume",
        "rewind", "skills", "status", "tasks", "theme", "usage",
    ]
}

/// The `/diff` side panel of Claude Code 2.1.327 in a plain pane screen read: a column right of the transcript with a
/// header row ending in `/diff to close`; the header stays on the top screen rows while the transcript scrolls.
/// Sending `/diff` again or clicking the close button of the panel hides the panel; Esc does not. Pure.
public enum DiffPanel {
    public static func shows(screen: String) -> Bool {
        screen.split(whereSeparator: \.isNewline).contains { line in
            line.trimmingCharacters(in: .whitespaces).hasSuffix("/diff to close")
        }
    }
}
