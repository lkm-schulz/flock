import Foundation

package struct ShellPrompt: Identifiable {
    package let id = UUID()
    package let command: String
    package let directory: String

    package static func matches(_ text: String) -> Bool {
        let start = text.drop(while: { $0.isWhitespace })
        guard start.hasPrefix("!"), !start.hasPrefix("!=") else { return false }
        // Keep inline Markdown images as prompts, but review shell tests such as ![ -f file ].
        if start.hasPrefix("!["), let close = start.firstIndex(of: "]") {
            let suffix = start[close...]
            if suffix.hasPrefix("]("), suffix.contains(")") { return false }
        }
        return true
    }

    package init(draft: String, directory: String) throws {
        guard Self.matches(draft) else { throw Problem.missingCommand }
        let source = String(draft.drop(while: { $0.isWhitespace }).dropFirst())
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem.missingCommand }
        guard !source.utf8.contains(0) else { throw Problem.invalidCommand }
        guard directory.hasPrefix("/") else { throw Problem.missingDirectory }
        self.command = source
        self.directory = directory
    }

    private enum Problem: LocalizedError {
        case missingCommand, invalidCommand, missingDirectory

        var errorDescription: String? {
            switch self {
            case .missingCommand: "Enter a command after !"
            case .invalidCommand: "Shell command contains a null character"
            case .missingDirectory: "Session folder unavailable"
            }
        }
    }
}
