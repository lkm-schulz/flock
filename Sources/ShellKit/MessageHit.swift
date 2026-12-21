import Foundation

package struct MessageHit: Sendable, Hashable, Codable {
    package let sessionID: String
    package let workspaceID: String
    package let title: String
    package let workspace: String
    package let provider: String
    package let archived: Bool
    package let itemID: String
    package let date: Date?
    package let excerpt: String
    package let needle: String
    package let count: Int

    package init(sessionID: String, workspaceID: String, title: String, workspace: String,
                 provider: String, archived: Bool, itemID: String, date: Date?,
                 excerpt: String, needle: String, count: Int) {
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.title = title
        self.workspace = workspace
        self.provider = provider
        self.archived = archived
        self.itemID = itemID
        self.date = date
        self.excerpt = excerpt
        self.needle = needle
        self.count = count
    }
}
