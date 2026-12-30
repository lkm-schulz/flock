import Foundation

/// A single preview of an agent checkpoint. Only the issuing session can validate the ID.
public struct FileRewindPreview: Codable, Equatable, Sendable {
    public let id: UUID
    public let files: [String]
    public let insertions: Int?
    public let deletions: Int?

    public init(files: [String], insertions: Int?, deletions: Int?, id: UUID = UUID()) {
        self.id = id
        self.files = files
        self.insertions = insertions
        self.deletions = deletions
    }
}
