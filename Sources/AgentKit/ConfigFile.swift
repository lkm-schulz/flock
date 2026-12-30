import Foundation

/// Edits a config file that belongs to the user and that its agent may write at the same time.
///
/// Contract:
/// - Works on the target of a symlinked path; the link stays.
/// - Keeps the file mode, and keeps one backup (content and mode) at `<target>.flock.bak`, made before the first
///   change only and never overwritten. An existing `<target>.herdr-view.bak` remains the first backup.
/// - Replaces the file atomically, and redoes the edit when the file changed while the edit ran; gives up after
///   `attempts` tries.
/// - Errors are `AgentError.rejected` with the path and reason: "Cannot read <path>: …", "Cannot write <path>: …", or
///   "Cannot edit <path>: the file kept changing while Flock edited it. Try again.".
public enum ConfigFile {
    public static let backupSuffix = ".flock.bak"

    /// The bytes of the target of `url`; nil when the file does not exist.
    public static func contents(of url: URL) throws -> Data? {
        let url = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw AgentError.rejected("Cannot read \(url.path): \(error.localizedDescription)")
        }
    }

    /// Runs `edit` on the current bytes of the target of `url` (nil: no file) and writes its result; `edit` returns nil
    /// to leave the file as it is and throws to refuse. Returns whether the file changed. `beforeReplace` runs between
    /// writing the edit and replacing the file.
    @discardableResult
    public static func update(
        _ url: URL, attempts: Int = 3, beforeReplace: () -> Void = {}, edit: (Data?) throws -> Data?
    ) throws -> Bool {
        let url = url.resolvingSymlinksInPath()
        for _ in 0..<attempts {
            let original = try contents(of: url)
            guard let updated = try edit(original) else { return false }
            if updated == original { return false }
            if try replace(url, original: original, with: updated, beforeReplace: beforeReplace) { return true }
        }
        throw AgentError.rejected("Cannot edit \(url.path): the file kept changing while Flock edited it. Try again.")
    }

    /// Replaces `url` with `data` when it still holds `original`; false when it changed meanwhile.
    private static func replace(_ url: URL, original: Data?, with data: Data, beforeReplace: () -> Void) throws -> Bool {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appending(path: ".\(url.lastPathComponent).flock-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: temporary) }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            var attributes: [FileAttributeKey: Any] = [:]
            if original != nil, let mode = try manager.attributesOfItem(atPath: url.path)[.posixPermissions] {
                attributes[.posixPermissions] = mode
            }
            let backup = URL(filePath: url.path + backupSuffix)
            if let original, !manager.fileExists(atPath: backup.path),
               !manager.fileExists(atPath: url.path + ".herdr-view.bak") {
                guard manager.createFile(atPath: backup.path, contents: original, attributes: attributes) else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: backup.path])
                }
            }
            guard manager.createFile(atPath: temporary.path, contents: data, attributes: attributes) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
            }
        } catch {
            throw AgentError.rejected("Cannot write \(url.path): \(error.localizedDescription)")
        }
        beforeReplace()
        // Agents do not lock their config; comparing right before the atomic rename narrows a concurrent write to a
        // window of microseconds instead of the whole edit.
        guard try contents(of: url) == original else { return false }
        guard rename(temporary.path, url.path) == 0 else {
            throw AgentError.rejected("Cannot write \(url.path): \(String(cString: strerror(errno)))")
        }
        return true
    }
}
