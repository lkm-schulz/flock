import Foundation
import HerdrKit
import Synchronization

public enum FlockPaths {
    public static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["FLOCK_STATE_DIR"], !path.isEmpty {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return URL.applicationSupportDirectory.appending(path: "Flock")
    }
}

public struct Catalog: Codable, Sendable {
    public struct Workspace: Codable, Sendable, Identifiable {
        public let id: String
        public var name: String
        public var sessions: [Session]
        public var directory: String?
        public var closed: Bool?
        public var native: Bool { id.hasPrefix("Flock/") }
        package var openSessions: [Session] { sessions.filter { $0.native && $0.archived != true } }
    }

    public struct Session: Codable, Sendable, Identifiable {
        public let id: String
        public var name: String
        public let directory: String?
        public let provider: String?
        public var sessionID: String?
        public let terminalID: String
        public var status: String
        public var manuallyUnread: Bool?
        public var terminalEnvironment: [String: String]?
        public var archived: Bool?
        public var hasSent: Bool?
        var pendingFork: ForkSettings?
        var idleCompactionIDs: Set<String>?
        public var notes: String?
        enum NameSource: String, Codable, Sendable { case local, renamed }
        var nameSource: NameSource?
        var needsTitle: Bool {
            guard nameSource == nil, archived != true, let provider = provider.flatMap(Provider.init) else { return false }
            // Older versions assigned numbered names before the first prompt.
            return name == provider.name || name.wholeMatch(of: /Session [0-9]+/) != nil
        }
        public var archivedAt: Date?
        public var native: Bool { id.hasPrefix("Flock/") }

        package var agentStatus: AgentStatus {
            AgentStatus(rawValue: status) ?? (status == "connecting" ? .working : .unknown)
        }

        package var resumeCommand: String? {
            guard hasSent != false, let sessionID, !sessionID.isEmpty,
                  let directory, directory.hasPrefix("/") else { return nil }
            let command: String
            switch provider.flatMap(Provider.init) {
            case .claude:
                guard pendingFork == nil else { return nil }
                command = "claude --resume"
            case .codex: command = "codex resume"
            default: return nil
            }
            func quoted(_ value: String) -> String {
                "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }
            return "cd \(quoted(directory)) && \(command) \(quoted(sessionID))"
        }

        package static let endpointKeys: Set<String> = [
            "HOME", "HERDR_SOCKET_PATH", "HC_SESSION", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"
        ]
        static var endpoints: [String: String] {
            ProcessInfo.processInfo.environment.filter { endpointKeys.contains($0.key) }
        }
        package func currentDirectory() throws -> String {
            try currentDirectory(foreground: CoreTerminals.foregroundDirectory)
        }

        func currentDirectory(foreground: (String) throws -> String) throws -> String {
            if !legacy, provider == nil, status != "disconnected" {
                return try foreground(terminalID)
            }
            guard let directory else { throw RuntimeError("Session directory unavailable") }
            return directory
        }

        public var legacy: Bool { id.hasPrefix("Herdr/") }
    }

    public var workspaces: [Workspace] = []
    public var unavailable: [String] = []
    public init() {}

    package var archivedSessions: [(workspace: Workspace, session: Session)] {
        workspaces.filter(\.native).flatMap { workspace in
            workspace.sessions.filter { $0.native && $0.archived == true }.map { (workspace, $0) }
        }.sorted { ($0.1.archivedAt ?? .distantPast) > ($1.1.archivedAt ?? .distantPast) }
    }

    public var openWorkspaces: [Workspace] {
        workspaces.filter { $0.native && $0.closed != true }
    }


    mutating func refresh(_ backend: String, with live: [Workspace]?) {
        let prefix = backend + "/"
        unavailable.removeAll { $0 == backend }
        guard let live else {
            unavailable.append(backend)
            return
        }
        workspaces.removeAll { $0.id.hasPrefix(prefix) }
        workspaces.append(contentsOf: live)
    }

    static func legacy(_ snapshot: SessionSnapshot) -> [Workspace] {
        snapshot.workspaces.sorted { $0.number < $1.number }.map { workspace in
            let sessions = snapshot.tabs(in: workspace.id).flatMap { tab in
                snapshot.panes(in: tab.id).map { pane in
                    Session(
                        id: "Herdr/\(pane.id)", name: pane.label ?? tab.label,
                        directory: pane.foregroundCWD ?? pane.cwd, provider: pane.agent == "agy" ? "antigravity" : pane.agent,
                        sessionID: pane.agentSession?.sessionID, terminalID: pane.terminalID.rawValue,
                        status: pane.agentStatus.rawValue, terminalEnvironment: Session.endpoints
                    )
                }
            }
            return Workspace(id: "Herdr/\(workspace.id)", name: workspace.label, sessions: sessions)
        }
    }
}

struct CoreTerminals: Decodable {
    struct Terminal: Decodable {
        let address: String
        let name: String?
        let cwd: String?
        let state: String
    }

    let terminals: [Terminal]

    var workspaces: [Catalog.Workspace] {
        guard !terminals.isEmpty else { return [] }
        let sessions = terminals.map { terminal in
            Catalog.Session(
                id: "Core/\(terminal.address)", name: terminal.name ?? terminal.address,
                directory: terminal.cwd, provider: nil, sessionID: nil,
                terminalID: terminal.address, status: terminal.state, terminalEnvironment: Catalog.Session.endpoints
            )
        }
        return [.init(id: "Core/local", name: "Terminals", sessions: sessions)]
    }

    static func live() throws -> [Catalog.Workspace] {
        let data = try run(["ls", "--json"])
        return try JSONDecoder().decode(Self.self, from: data).workspaces
    }

    static func foregroundDirectory(_ address: String) throws -> String {
        struct Details: Decodable {
            struct Foreground: Decodable { let cwd: String? }
            let foreground: Foreground?
        }
        let data = try run(["get", "--json", address])
        guard let cwd = try JSONDecoder().decode(Details.self, from: data).foreground?.cwd else {
            throw RuntimeError("hc: current terminal directory unavailable")
        }
        return cwd
    }

    static func start(directory: String, sessionID: String) throws -> String {
        let executable = Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]).standardizedFileURL
        let contents = FlockIPC.containingApp?.appending(path: "Contents")
            ?? executable.deletingLastPathComponent().deletingLastPathComponent()
        let bin = contents.appending(path: "Resources/bin")
        var arguments = ["run", "--bg", "--keep", "--no-parent", "--cwd", directory, "--json"]
        if FileManager.default.isExecutableFile(atPath: bin.appending(path: "flock").path) {
            let startup = bin.deletingLastPathComponent().appending(path: "FlockShell/start.sh")
            arguments += [
                "/usr/bin/env", "FLOCK_SESSION_ID=\(sessionID)", "FLOCK_SERVICE=\(FlockIPC.service)",
                "/bin/sh", startup.path, bin.path,
            ] + Provider.agents.map { $0.kind.rawValue }
        }
        let data = try run(arguments)
        return try JSONDecoder().decode(Terminal.self, from: data).address
    }

    private static func run(_ arguments: [String]) throws -> Data {
        let binary = try runtimeExecutable("hc")
        let command = Process()
        command.executableURL = URL(filePath: "/usr/bin/timeout")
        command.arguments = ["5", binary] + arguments
        let output = Pipe(), errors = Pipe()
        command.standardOutput = output
        command.standardError = errors
        try command.run()
        // Drain both pipes concurrently so a full stderr pipe cannot block stdout.
        let diagnostics = DispatchGroup()
        let tail = Mutex(Data())
        diagnostics.enter()
        DispatchQueue.global().async {
            defer { diagnostics.leave() }
            tail.withLock { $0 = errors.fileHandleForReading.readDataToEndOfFile().suffix(2048) }
        }
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        command.waitUntilExit()
        diagnostics.wait()
        guard command.terminationStatus == 0 else {
            let detail = tail.withLock { String(decoding: $0, as: UTF8.self) }.trimmingCharacters(in: .whitespacesAndNewlines)
            throw RuntimeError("hc exited with \(command.terminationStatus)" + (detail.isEmpty ? "" : ": " + detail))
        }
        return data
    }
}
