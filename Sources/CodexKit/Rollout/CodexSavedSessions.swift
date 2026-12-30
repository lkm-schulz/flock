import AgentKit
import FileStoreKit
import Foundation

/// `SavedSessionSource` over the thread database and the rollouts in the Codex home.
package struct CodexSavedSessions: SavedSessionSource {
    private let home: URL

    package init(home: URL = CodexHome.defaultURL) { self.home = home }

    package func read(_ ids: Set<String>) -> [String: Result<SavedSession, any Error>] {
        let threads = Result { try self.threads(ids) }
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, threads.flatMap { threads in
                Result {
                    let (thread, file) = try Self.open(threads[id])
                    let latest = RolloutTail.latestContext(in: file.tail, model: thread.model)
                    return SavedSession(
                        started: thread.started, updated: thread.updated, bytes: file.size, model: thread.model.map(SettingsMapper.modelLabel(id:)),
                        context: .init(tokens: latest.flatMap { $0.tokens > 0 ? $0.tokens : nil }, window: latest?.window)
                    )
                }
            })
        })
    }

    package func lastExchange(_ id: String) throws -> SavedExchange? {
        let (_, file) = try Self.open(threads([id])[id])
        let exchange = RolloutTail.lastExchange(in: file.tail)
        if exchange.request != nil || exchange.reply != nil { return SavedExchange(request: exchange.request, reply: exchange.reply) }
        guard file.isWhole else { throw SavedSessionError.messageNotFound }
        return nil
    }

    private struct Thread {
        let rollout: URL
        let started: Date?
        let updated: Date?
        let model: String?
    }

    private static func open(_ thread: Thread?) throws -> (Thread, FileEnds) {
        guard let thread, FileManager.default.fileExists(atPath: thread.rollout.path) else { throw SavedSessionError.missing }
        return (thread, try FileEnds(thread.rollout, head: 0, tail: SavedSessionLimits.tail))
    }

    /// Codex numbers the database by schema version (`state_5.sqlite`) and leaves older ones behind.
    private func threads(_ ids: Set<String>) throws -> [String: Thread] {
        guard !ids.isEmpty, FileManager.default.fileExists(atPath: home.path) else { return [:] }
        let version = { (name: String) in name.wholeMatch(of: /state_([0-9]+)\.sqlite/).flatMap { Int($0.1) } }
        guard let name = try FileManager.default.contentsOfDirectory(atPath: home.path)
            .filter({ version($0) != nil }).max(by: { version($0)! < version($1)! }) else { return [:] }
        let database = try SQLiteConnection.reading(home.appending(path: name), subject: "Codex sessions")
        var threads = [String: Thread]()
        try database.run("""
            SELECT id, rollout_path, created_at, updated_at, model FROM threads
            WHERE id IN (SELECT value FROM json_each(?))
            """, [String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)]) { row in
            guard let id = SQLiteConnection.text(row, 0), let path = SQLiteConnection.text(row, 1) else { return true }
            threads[id] = Thread(rollout: URL(filePath: path), started: SQLiteConnection.date(row, 2),
                                 updated: SQLiteConnection.date(row, 3), model: SQLiteConnection.text(row, 4))
            return true
        }
        return threads
    }
}
