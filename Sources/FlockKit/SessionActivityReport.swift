import Foundation

package struct SessionActivityReport: Codable, Sendable {
    package let session: String
    package let turns: Int
    package let unseen: Int
    package let hasReadBoundary: Bool
    package let readIssue: String?
    package let covered: Int
    package let page: Int
    package let earlier: Bool
    package struct Exchange: Codable, Sendable {
        package let request: String?
        package let update: String?
    }
    package let exchanges: [Exchange]
    package let activity: String?
    package let summary: String?
    package let preview: SessionPreview
}

public enum ActivityScope: String, Codable, Sendable {
    case preview, digest, catchUp
}
