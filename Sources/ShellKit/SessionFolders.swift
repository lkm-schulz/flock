import Foundation

package enum SessionFolders {
    package struct Checkout: Equatable, Sendable {
        package let path: String
        package let branch: String?
    }

    package static func displayPath(_ path: String, relativeTo project: String) -> String {
        if path == project { return (path as NSString).lastPathComponent }
        let prefix = project.hasSuffix("/") ? project : project + "/"
        if !project.isEmpty, path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    /// Ask Git once when details open. A reported tool path can be outside the session repository.
    package static func recent(directories: [String], excluding session: String) async throws -> [Checkout] {
        guard session.hasPrefix("/"), directories.contains(where: { $0 != session }) else { return [] }
        return try await Task.detached(priority: .utility) {
            let git = Process()
            git.executableURL = URL(filePath: "/usr/bin/git")
            git.arguments = ["-C", session, "worktree", "list", "--porcelain", "-z"]
            let output = Pipe()
            git.standardOutput = output
            git.standardError = FileHandle.nullDevice
            try git.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            git.waitUntilExit()
            guard git.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
            guard let sessionPath = canonical(session) else { throw CocoaError(.fileNoSuchFile) }
            return matching(
                porcelain: String(decoding: data, as: UTF8.self),
                directories: directories.compactMap(canonical), excluding: sessionPath
            )
        }.value
    }

    // Git keeps /private/tmp while Foundation shortens the same directory to /tmp.
    static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    static func matching(porcelain: String, directories: [String], excluding session: String) -> [Checkout] {
        let branchPrefix = "branch refs/heads/"
        var unavailable: Set<String> = []
        let roots = porcelain.components(separatedBy: "\0\0").compactMap { record -> Checkout? in
            let fields = record.split(separator: "\0")
            guard let first = fields.first, first.hasPrefix("worktree /"),
                  !fields.contains("bare") else { return nil }
            let path = String(first.dropFirst("worktree ".count))
            if fields.contains(where: { $0.hasPrefix("prunable") }) { unavailable.insert(path) }
            let branch = fields.first { $0.hasPrefix(branchPrefix) }.map { String($0.dropFirst(branchPrefix.count)) }
            return Checkout(path: path, branch: branch)
        }.sorted { $0.path.count > $1.path.count }
        // A linked worktree often sits inside the main checkout.
        func checkout(_ path: String) -> Checkout? {
            roots.first { path == $0.path || path.hasPrefix($0.path + "/") }
        }
        guard let current = checkout(session) else { return [] }
        var seen = unavailable.union([current.path])
        return directories.compactMap { path in
            guard let root = checkout(path), seen.insert(root.path).inserted else { return nil }
            return root
        }
    }
}
