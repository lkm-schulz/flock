import FileStoreKit
import Foundation

/// Failure of a status line layout operation.
public enum StatuslineError: Error, Sendable, Hashable, LocalizedError {
    case io(path: String, reason: String)
    /// The layout file exists but cannot be read or decoded; `backupPath` keeps a copy before the next save.
    case unreadable(path: String, reason: String, backupPath: String)
    /// A ccstatusline settings file cannot be imported.
    case invalidImport(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .io(path, reason): "Cannot access \(path): \(reason)"
        case let .unreadable(path, reason, backupPath):
            "Cannot read the statusline layout at \(path): \(reason). The statusline keeps its previous layout; saving one moves the file to \(backupPath)."
        case let .invalidImport(path, reason): "Cannot import \(path): \(reason)"
        }
    }
}

/// Layout in effect plus the problem with the stored layout, if any.
public struct StatuslineState: Sendable, Hashable {
    /// Layout to show: the stored one, or while `error` is set the last one read (`StatuslineLayout.default` before any).
    public var layout: StatuslineLayout
    public var error: StatuslineError?

    public init(layout: StatuslineLayout, error: StatuslineError? = nil) {
        self.layout = layout
        self.error = error
    }
}

/// Persisted status line layout.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `states()` returns a new stream per call. The first element is the current state: the stored layout, or
///   `StatuslineLayout.default` when none is stored. Later elements follow `save` calls and external edits; consecutive
///   elements differ. A stored layout that cannot be read keeps the last layout the stream yielded and sets `error`
///   (`StatuslineError.unreadable`); it is never replaced without a backup. Never fails; runs until cancelled.
/// - `save` persists the layout and returns after every live stream received it. An unreadable stored file moves to
///   its backup path first. Throws `StatuslineError.io`.
public protocol StatuslineStore: Sendable {
    func states() -> AsyncStream<StatuslineState>
    func save(_ layout: StatuslineLayout) async throws
}

/// `StatuslineStore` over a JSON file (default `~/Library/Application Support/HerdrView/statusline.json`), on
/// `JSONFileStore`.
public final class FileStatuslineStore: StatuslineStore {
    public var url: URL { file.url }
    private let file: JSONFileStore<StatuslineLayout>

    public init(
        url: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/HerdrView/statusline.json"),
        pollInterval: Duration = .seconds(5)
    ) {
        file = JSONFileStore(url: url, defaultValue: .default, pollInterval: pollInterval)
    }

    public func states() -> AsyncStream<StatuslineState> {
        file.states { StatuslineState(layout: $0.value, error: $0.error.map(StatuslineError.init)) }
    }

    public func save(_ layout: StatuslineLayout) async throws {
        do {
            try await file.save(layout)
        } catch {
            throw StatuslineError(error)
        }
    }
}

extension StatuslineError {
    init(_ error: FileStoreError) {
        switch error {
        case let .io(path, reason): self = .io(path: path, reason: reason)
        case let .unreadable(path, reason, backupPath): self = .unreadable(path: path, reason: reason, backupPath: backupPath)
        }
    }
}
