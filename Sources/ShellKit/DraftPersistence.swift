import Foundation
import HerdrKit

/// Unsent prompt of one pane as stored across app launches.
/// `terminal` is the terminal of the pane when the draft was stored; nil when the app had no session state yet.
public struct DraftRecord: Codable, Sendable, Hashable {
    public var pane: PaneID
    public var terminal: TerminalID?
    public var text: String
    public var attachments: [URL]

    public init(pane: PaneID, terminal: TerminalID? = nil, text: String, attachments: [URL] = []) {
        self.pane = pane
        self.terminal = terminal
        self.text = text
        self.attachments = attachments
    }

    /// True without text and without attachments; such a draft is never stored.
    public var isEmpty: Bool { text.isEmpty && attachments.isEmpty }
}

/// Failure of a `DraftStore` operation; the message names the file and the cause.
public enum DraftStoreError: Error, Sendable, Hashable, LocalizedError {
    case io(path: String, reason: String)
    case unreadable(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .io(path, reason): "Cannot save prompt drafts to \(path): \(reason)"
        case let .unreadable(path, reason): "Cannot read prompt drafts from \(path): \(reason)"
        }
    }
}

/// Persistent storage of prompt drafts.
///
/// Contract:
/// - `load()` returns the records of the last `save`, in the saved order; an empty array when nothing was saved.
///   Throws `DraftStoreError.unreadable` when stored data exists but cannot be read or decoded.
/// - `save(_:)` replaces every stored record with `records` before returning, so a call during app termination
///   completes. Empty records are not stored. Throws `DraftStoreError.io`.
/// - Both calls are synchronous and cheap (a few kilobytes); callers may call them on the main actor.
public protocol DraftStore: Sendable {
    func load() throws(DraftStoreError) -> [DraftRecord]
    func save(_ records: [DraftRecord]) throws(DraftStoreError)
}

/// `DraftStore` as one JSON file (an array of records), written atomically.
public struct FileDraftStore: DraftStore {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() throws(DraftStoreError) -> [DraftRecord] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        } catch {
            throw .unreadable(path: url.path, reason: error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode([DraftRecord].self, from: data)
        } catch {
            throw .unreadable(path: url.path, reason: String(describing: error))
        }
    }

    public func save(_ records: [DraftRecord]) throws(DraftStoreError) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(records.filter { !$0.isEmpty }).write(to: url, options: .atomic)
        } catch {
            throw .io(path: url.path, reason: error.localizedDescription)
        }
    }
}

/// Assignment of stored drafts to the panes of a session. Pure.
///
/// Herdr issues a new pane ID when a pane moves to another workspace and keeps the terminal ID; a server restart
/// restores pane IDs and issues new terminal IDs (docs/decisions.md). So a record goes to the pane that runs its
/// terminal; failing that, to the pane with its pane ID; failing both, the record is dropped.
/// A terminal match wins over a pane ID match for the same pane. Attachments whose file is gone are dropped, and so
/// is a record left empty.
public enum DraftRestore {
    /// `panes` maps every pane of the session to its terminal.
    public static func assign(
        _ records: [DraftRecord], to panes: [PaneID: TerminalID], fileExists: (URL) -> Bool
    ) -> [PaneID: DraftRecord] {
        let paneOfTerminal = Dictionary(panes.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        var assigned: [PaneID: DraftRecord] = [:]
        var unmatched: [DraftRecord] = []
        for record in records {
            if let terminal = record.terminal, let pane = paneOfTerminal[terminal], assigned[pane] == nil {
                assigned[pane] = record
            } else {
                unmatched.append(record)
            }
        }
        for record in unmatched where panes[record.pane] != nil && assigned[record.pane] == nil {
            assigned[record.pane] = record
        }
        var result: [PaneID: DraftRecord] = [:]
        for (pane, record) in assigned {
            var kept = record
            kept.pane = pane
            kept.terminal = panes[pane]
            kept.attachments = record.attachments.filter(fileExists)
            if !kept.isEmpty { result[pane] = kept }
        }
        return result
    }
}
