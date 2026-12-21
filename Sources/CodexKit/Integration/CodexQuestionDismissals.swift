import Foundation

/// Async question ids dismissed in HerdrView per thread, kept in a JSON file (`[{"thread", "questions"}]`, the thread
/// dismissed last at the end).
///
/// Codex has nothing to decline an async question with, so a dismissal exists in the app only; the file keeps it after
/// the core of the thread goes away and across restarts.
///
/// Contract:
/// - `load` returns the stored dismissals; an absent file gives none. Throws when the file exists but cannot be read.
/// - `save` replaces the file atomically, creating its directory. A store without `url` stores nothing.
/// - `adding(_:of:to:)` moves the thread to the end and keeps the newest `threadLimit` threads and `questionLimit`
///   questions per thread.
struct CodexQuestionDismissals: Sendable {
    struct Entry: Codable, Sendable, Hashable {
        var thread: String
        var questions: [String]
    }

    let url: URL?
    static let threadLimit = 200
    static let questionLimit = 100

    func load() throws -> [Entry] {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
    }

    func save(_ entries: [Entry]) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }

    static func adding(_ questions: Set<String>, of thread: String, to entries: [Entry]) -> [Entry] {
        var entries = entries
        var entry = entries.first { $0.thread == thread } ?? Entry(thread: thread, questions: [])
        entries.removeAll { $0.thread == thread }
        entry.questions = Array((entry.questions.filter { !questions.contains($0) } + questions.sorted()).suffix(questionLimit))
        entries.append(entry)
        return Array(entries.suffix(threadLimit))
    }
}
