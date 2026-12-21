import Foundation
import HerdrKit

/// Thread ids HerdrView reported to Herdr per pane, kept in a JSON file.
///
/// Herdr keeps only reports with source `herdr:codex`, the source Codex uses itself, so a report cannot be told apart
/// by its source; the log tells the resolver which Herdr sessions came from HerdrView, also after a restart.
///
/// Contract:
/// - `load` returns the stored reports; an absent file gives none. Throws when the file exists but cannot be read.
/// - `save` replaces the file atomically, creating its directory. A log without `url` stores nothing.
struct CodexReportLog: Sendable {
    let url: URL?

    func load() throws -> [PaneID: String] {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let stored = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        return Dictionary(uniqueKeysWithValues: stored.map { (PaneID(rawValue: $0.key), $0.value) })
    }

    func save(_ reports: [PaneID: String]) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Dictionary(uniqueKeysWithValues: reports.map { ($0.key.rawValue, $0.value) })).write(to: url, options: .atomic)
    }
}
