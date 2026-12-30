import Darwin
import Foundation

/// A path alone would also trust the next checkout installed in place of a deleted folder.
public struct ClaudeFolder: Codable, Hashable, Sendable {
    package let path: String
    private let device: dev_t
    private let inode: ino_t

    init(_ directory: String) throws {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0) else {
            throw RuntimeError("Invalid directory: \(directory)")
        }
        guard let resolved = realpath(directory, nil) else {
            throw RuntimeError("\(directory): \(String(cString: strerror(errno)))")
        }
        defer { free(resolved) }
        var info = stat()
        guard let path = String(validatingCString: resolved) else { throw RuntimeError("Invalid path: \(directory)") }
        guard lstat(resolved, &info) == 0 else { throw RuntimeError("\(path): \(String(cString: strerror(errno)))") }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw RuntimeError("\(path): Not a directory") }
        self.path = path
        device = info.st_dev
        inode = info.st_ino
    }
}

/// Only the session engine writes consent. A missing file revokes all grants, including on restore.
struct ClaudeTrust: Sendable {
    struct Required: LocalizedError {
        let folder: ClaudeFolder
        var errorDescription: String? { "Trust the folder to start Claude Code. Reload an open session to review the folder." }
    }

    let url: URL

    static var current: Self { Self(url: FlockPaths.directory.appending(path: "claude-trust.json")) }

    private func folders() throws -> Set<ClaudeFolder> {
        do { return try JSONDecoder().decode(Set<ClaudeFolder>.self, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        catch { throw RuntimeError("Couldn't read Claude Code folder permissions: \(error.localizedDescription)") }
    }

    func contains(_ folder: ClaudeFolder) throws -> Bool { try folders().contains(folder) }

    func grant(_ folder: ClaudeFolder) throws {
        var grants = try folders()
        grants = grants.filter { $0.path != folder.path }
        grants.insert(folder)
        try JSONEncoder().encode(grants).write(to: url, options: .atomic)
    }
}
