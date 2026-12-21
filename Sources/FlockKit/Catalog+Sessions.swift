import Darwin
import Foundation

extension Catalog {
    public func session(_ id: String) -> Session? {
        workspaces.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    package func workspaceIndex(for directory: String) throws -> Int? {
        var target = stat()
        guard directory.hasPrefix("/"), stat(directory, &target) == 0, target.st_mode & S_IFMT == S_IFDIR else {
            throw RuntimeError("Directory not found: \(directory)")
        }
        // Follow symlinks and respect the case sensitivity of the volume.
        var closed: Int?
        for (index, workspace) in workspaces.enumerated() where workspace.native {
            var candidate = stat()
            guard let path = workspace.directory, stat(path, &candidate) == 0,
                  candidate.st_dev == target.st_dev, candidate.st_ino == target.st_ino else { continue }
            if workspace.closed != true { return index }
            if closed == nil { closed = index }
        }
        return closed
    }

    mutating func update(_ id: String, _ change: (inout Session) -> Void) throws {
        for index in workspaces.indices where workspaces[index].native {
            if let position = workspaces[index].sessions.firstIndex(where: { $0.id == id }) {
                change(&workspaces[index].sessions[position])
                return
            }
        }
        throw RuntimeError("Session not found")
    }

    mutating func refreshTerminalStatuses(live: Set<String>) -> Bool {
        var changed = false
        for workspace in workspaces.indices where workspaces[workspace].native {
            for index in workspaces[workspace].sessions.indices {
                let session = workspaces[workspace].sessions[index]
                guard session.provider == nil else { continue }
                let status = live.contains(session.terminalID) ? "live" : "disconnected"
                if session.status != status {
                    workspaces[workspace].sessions[index].status = status
                    changed = true
                }
            }
        }
        return changed
    }
}
