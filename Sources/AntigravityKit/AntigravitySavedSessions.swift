import AgentKit
import Foundation

/// `SavedSessionSource` over the conversation databases in the Gemini home. Only the size is read; messages and
/// context come from the sessions Flock runs.
package struct AntigravitySavedSessions: SavedSessionSource {
    private let home: URL

    package init(home: URL = GeminiHome.defaultURL) { self.home = home }

    package func read(_ ids: Set<String>) -> [String: Result<SavedSession, any Error>] {
        Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, Result {
                let file = home.appending(path: "antigravity-cli/conversations/\(id).db")
                guard UUID(uuidString: id) != nil, FileManager.default.fileExists(atPath: file.path) else { throw SavedSessionError.missing }
                let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
                return SavedSession(bytes: size?.int64Value ?? 0)
            })
        })
    }

    package func lastExchange(_ id: String) throws -> SavedExchange? { nil }
}
