import FileStoreKit
import Foundation
import Synchronization

/// `KeymapSource` over `~/.config/herdr/config.toml`, merged over `Keymap.herdrDefaults`.
///
/// A missing config file yields the defaults. The file and its directory are watched with `FileWatcher`, so in-place
/// writes, atomic-replace saves, deletion and later creation of the file all produce a new element. A config that does
/// not parse keeps the last keymap that did (per stream), with an `.error` issue.
public struct FileKeymapSource: KeymapSource {
    public let configURL: URL
    /// Version of the installed Herdr; when it differs from `Keymap.defaultsHerdrVersion`, every element carries the
    /// `Keymap.defaultsWarning(installedHerdrVersion:)` warning. Nil skips the check.
    public let installedHerdrVersion: String?

    public init(
        configURL: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/herdr/config.toml"),
        installedHerdrVersion: String? = nil
    ) {
        self.configURL = configURL
        self.installedHerdrVersion = installedHerdrVersion
    }

    public func keymaps() -> AsyncThrowingStream<Keymap, Error> {
        let url = configURL
        let staleDefaults = installedHerdrVersion.flatMap(Keymap.defaultsWarning(installedHerdrVersion:))
        return watchedFileStream(url: url, initial: Keymap.herdrDefaults) { lastValid in
            let keymap = try Self.load(url, keepingOnSyntaxError: lastValid)
            var shown = keymap
            if let staleDefaults { shown.issues.append(staleDefaults) }
            return (shown, valid: keymap.error == nil ? keymap : nil)
        }
    }

    /// The keymap for the file at `url`; defaults when the file does not exist, `fallback` with an error when it does
    /// not parse. Throws `KeymapError.io`.
    static func load(_ url: URL, keepingOnSyntaxError fallback: Keymap) throws -> Keymap {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .herdrDefaults
        } catch {
            throw KeymapError.io(path: url.path, reason: error.localizedDescription)
        }
        return Keymap(configTOML: String(decoding: data, as: UTF8.self), keepingOnSyntaxError: fallback)
    }
}

/// A stream of values loaded from the file at `url`: one now, then one per change of the file, each only when it
/// differs from the last one yielded.
///
/// `load` receives the last valid value (`initial` before any) and returns the value to yield plus, when the file
/// parsed, the new last valid value. An error thrown by `load` finishes the stream.
func watchedFileStream<Value: Sendable & Equatable>(
    url: URL, initial: Value, load: @escaping @Sendable (Value) throws -> (shown: Value, valid: Value?)
) -> AsyncThrowingStream<Value, Error> {
    AsyncThrowingStream { continuation in
        let state = StreamState(lastValid: initial)
        // Read, compare and yield under one lock, so the initial read and a watcher callback cannot reorder.
        let emit: @Sendable () -> Void = {
            state.value.withLock { state in
                do {
                    let (shown, valid) = try load(state.lastValid)
                    if let valid { state.lastValid = valid }
                    guard shown != state.last else { return }
                    state.last = shown
                    continuation.yield(shown)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        // Arm before the first read, so no change between read and watch is lost.
        let watcher = FileWatcher(url: url, onChange: emit)
        watcher.start()
        continuation.onTermination = { _ in watcher.cancel() }
        emit()
    }
}

/// Per-stream state; a class, so escaping closures can share the `Mutex`.
private final class StreamState<Value: Sendable>: Sendable {
    struct Contents {
        /// Last value the stream yielded.
        var last: Value?
        /// Last value loaded from a file that parsed.
        var lastValid: Value
    }

    let value: Mutex<Contents>

    init(lastValid: Value) {
        value = Mutex(Contents(lastValid: lastValid))
    }
}
