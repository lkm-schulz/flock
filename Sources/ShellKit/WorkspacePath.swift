import Foundation

package struct WorkspacePath {
    package let directory: String
    package let hint: String

    package var compactHints: [String] {
        var hints = [hint]
        var parts = hint.split(separator: "/", omittingEmptySubsequences: false)
        for index in parts.indices.dropLast() {
            let part = parts[index]
            guard part != ".." else { continue }
            let initial = part.prefix(part.hasPrefix(".") ? 2 : 1)
            guard initial != part else { continue }
            parts[index] = initial
            hints.append(parts.joined(separator: "/"))
        }
        return hints
    }

    package init?(directory: String?) {
        guard let directory, !directory.isEmpty else { return nil }
        self.directory = directory
        hint = (directory as NSString).abbreviatingWithTildeInPath
    }
}
