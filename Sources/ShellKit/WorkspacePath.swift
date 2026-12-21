import Foundation

package struct WorkspacePath {
    package let directory: String
    package let hint: String

    package init?(directory: String?) {
        guard let directory, !directory.isEmpty else { return nil }
        self.directory = directory
        hint = (directory as NSString).abbreviatingWithTildeInPath
    }
}
