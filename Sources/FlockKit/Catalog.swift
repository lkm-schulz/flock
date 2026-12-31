import AgentKit
import Foundation
import HerdrKit
import ShellKit
import Synchronization

public enum FlockPaths {
    package static var attachments: URL { directory.appending(path: "Attachments", directoryHint: .isDirectory) }

    public static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["FLOCK_STATE_DIR"], !path.isEmpty {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return URL.applicationSupportDirectory.appending(path: FlockInstallation.current.stateFolder)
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
        public internal(set) var directory: String?
        var additionalDirectories: [String]?
        var pendingWorktree: Bool?
        package var agentRole: String?
        package var missingFolder: String?
        public let provider: String?
        public var sessionID: String?
        public let terminalID: String
        public var status: String
        package var pendingClaudeTrust: ClaudeFolder?
        public var manuallyUnread: Bool?
        /// Unique hc name reserved before launch so a service restart cannot open a second writer.
        package var handoffTerminalID: String?
        public var terminalEnvironment: [String: String]?
        public var archived: Bool?
        public var hasSent: Bool?
        var pendingFork: ForkSettings?
        /// Items of idle compactions: boundaries carry a mark, traces of a cancelled compaction are hidden.
        var idleCompactionIDs: Set<String>?
        var settingChanges: [SettingChange]?
        enum Turn: String, Codable, Sendable {
            case running
            /// The background service stopped during the turn. Kept until the user continues or dismisses the turn.
            case interrupted
        }
        // Separate from `status`, which a reconnect or an agent that exits before the service overwrites.
        var turn: Turn? {
            didSet { if turn == nil { turnActivity = nil } }
        }
        /// Latest known use of the prompt cache in `turn`, and never later than the stop of the background service. Lags
        /// behind while the turn runs (`SessionEngine.turnActivityLag`). Nil while unknown, for example in older catalogs.
        var turnActivity: Date?
        /// Set only in the catalog sent to the app.
        package struct Pause: Codable, Sendable, Equatable {
            /// Last known use of the prompt cache; nil when unknown.
            package let idleSince: Date?
            /// End of the prompt cache, an estimate; nil until the Mac wakes. In the past when `idleSince` is unknown.
            package let cachedUntil: Date?
            /// Why the session couldn't be stopped.
            package let problem: String?
            /// The agent continued before it could be stopped.
            package let isRunning: Bool

            package init(idleSince: Date?, cachedUntil: Date?, problem: String? = nil, isRunning: Bool = false) {
                (self.idleSince, self.cachedUntil, self.problem, self.isRunning) = (idleSince, cachedUntil, problem, isRunning)
            }
        }
        /// System sleep paused the session, and the user hasn't decided or the decision failed.
        package var pause: Pause?
        public var notes: String?
        enum NameSource: String, Codable, Sendable { case local, renamed }
        var nameSource: NameSource?
        var generatedTitle: String?
        var canRefreshTitle: Bool { nameSource == nil && generatedTitle == name }
        var needsTitle: Bool {
            guard nameSource == nil, archived != true, let provider = provider.flatMap(Provider.init) else { return false }
            // Older versions assigned numbered names before the first prompt.
            return name == provider.name || name.wholeMatch(of: /Session [0-9]+/) != nil
        }
        /// `LoadedSettings` the session was loaded with; nil when unknown.
        package var loadedSettings: [String: String]?
        package var startedAt: Date?
        package var modelName: String?
        public var archivedAt: Date?
        /// IDs are filenames, never arbitrary paths. Older catalogs and chats without managed images omit both fields.
        package var attachmentIDs: Set<String>?
        package var attachmentActivity: Date?

        package var protectsAttachments: Bool {
            attachmentActivity == nil || isWorking || turn != nil || handoffTerminalID != nil || pause != nil
        }

        mutating func recordAttachments(_ files: [URL]) {
            for file in files where file.isFileURL {
                let url = file.standardizedFileURL.resolvingSymlinksInPath()
                guard url.pathExtension == "png", UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                      url.deletingLastPathComponent().path == FlockPaths.attachments.standardizedFileURL.resolvingSymlinksInPath().path
                else { continue }
                if attachmentIDs == nil { attachmentIDs = [] }
                attachmentIDs?.insert(url.lastPathComponent)
            }
            if attachmentIDs != nil { attachmentActivity = Date() }
        }

        public var native: Bool { id.hasPrefix("Flock/") }

        /// A turn or the start of the agent is under way.
        package var isWorking: Bool { ["working", "blocked", "connecting"].contains(status) }

        package var agentStatus: AgentStatus {
            AgentStatus(rawValue: status) ?? .unknown
        }

        /// `shell` also while the agent runs in its CLI, whose state Flock doesn't know.
        package var activity: PaneActivity {
            if let pause, !pause.isRunning { return .paused }
            return provider == nil || handoffTerminalID != nil ? .shell : PaneActivity(status: agentStatus)
        }

        func includesClaudeFolder(_ folder: ClaudeFolder) -> Bool {
            guard let directory else { return false }
            return ([directory] + (additionalDirectories ?? [])).contains { (try? ClaudeFolder($0)) == folder }
        }

        package var canHandoff: Bool {
            native && archived != true && handoffTerminalID == nil && pendingFork == nil
                && ["idle", "done"].contains(status) && cliResume != nil
        }

        var cliResume: CLIResume? {
            guard hasSent != false, let provider = provider.flatMap(Provider.init), provider != .terminal,
                  let id = sessionID, !id.isEmpty, !id.hasPrefix("-"), !id.utf8.contains(0),
                  let directory, directory.hasPrefix("/"), !directory.utf8.contains(0) else { return nil }
            return CLIResume(provider: provider, directory: directory, sessionID: id,
                             additionalDirectories: additionalDirectories ?? [], agentRole: agentRole)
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
            let role = agentRole.map { " --agent \(quoted($0))" } ?? ""
            let flags = (additionalDirectories ?? []).map { " --add-dir \(quoted($0))" }.joined()
            return "cd \(quoted(directory)) && \(command) \(quoted(sessionID))\(role)\(flags)"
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
    /// Runtime observations only. Resume still starts from the catalog launch directory.
    package var sessionFolders: [String: String]?
    package var handoffWarnings: [String: String]?
    /// Status without the idle compaction that runs, by session ID. Alerts follow this status.
    package var restingStatuses: [String: String]?
    /// How long the Mac slept, once the user has to choose which paused sessions continue.
    package var sleptBeforeDecision: TimeInterval?
    public init() {}

    /// Sessions that wait for the choice of the user, in sidebar order.
    package var pausedSessions: [(workspace: Workspace, session: Session)] {
        guard sleptBeforeDecision != nil else { return [] }
        return openWorkspaces.flatMap { workspace in
            workspace.openSessions.filter { $0.pause != nil }.map { (workspace: workspace, session: $0) }
        }
    }

    package var archivedSessions: [(workspace: Workspace, session: Session)] {
        workspaces.filter(\.native).flatMap { workspace in
            workspace.sessions.filter { $0.native && $0.archived == true }.map { (workspace, $0) }
        }.sorted { ($0.1.archivedAt ?? .distantPast) > ($1.1.archivedAt ?? .distantPast) }
    }

    /// Sessions whose turn a stop of the background service cut off, in sidebar order.
    /// Empty until every such session has reconnected or failed to, so the list is complete when first shown.
    /// A session whose agent kept working is left out.
    package var interruptedSessions: [(workspace: Workspace, session: Session)] {
        let interrupted = openWorkspaces.flatMap { workspace in
            workspace.openSessions.filter { $0.turn == .interrupted }.map { (workspace: workspace, session: $0) }
        }
        guard !interrupted.contains(where: { $0.session.status == "connecting" }) else { return [] }
        return interrupted.filter { ["idle", "done"].contains($0.session.status) }
    }

    /// Sessions of `interruptedSessions`, and also the ones that reconnect or failed to.
    var undecidedTurns: [Session] { openWorkspaces.flatMap(\.openSessions).filter { $0.turn == .interrupted } }

    mutating func markInterruptedTurns() -> Bool {
        var changed = false
        for workspace in workspaces.indices {
            for index in workspaces[workspace].sessions.indices where workspaces[workspace].sessions[index].turn == .running {
                workspaces[workspace].sessions[index].turn = .interrupted
                changed = true
            }
        }
        return changed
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
        var exitCode: Int?
        var reason: String?

        enum CodingKeys: String, CodingKey {
            case address, name, cwd, state, reason
            case exitCode = "exit_code"
        }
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

    static func list(in endpoints: [String: String], includingFinished: Bool) throws -> CoreTerminals {
        let data = try run(includingFinished ? ["ls", "--all", "--json"] : ["ls", "--json"], endpoints: endpoints)
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func removeFinished(_ address: String, in endpoints: [String: String]) throws {
        _ = try run(["rm", "--json", address], endpoints: endpoints)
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

    static func startCLI(_ resume: CLIResume, name: String) throws {
        let executable = try AgentCLI.executable(resume.provider)
        _ = try run(["run", "--bg", "--no-parent", "--name", name, "--cwd", resume.directory,
                     "--json", "--"] + resume.program(executable: executable, environment: ProcessInfo.processInfo.environment))
    }

    private static func run(_ arguments: [String], endpoints: [String: String]? = nil) throws -> Data {
        let binary = try runtimeExecutable("hc")
        let command = Process()
        command.executableURL = URL(filePath: "/usr/bin/timeout")
        command.arguments = ["5", binary] + arguments
        if let endpoints {
            var environment = ProcessInfo.processInfo.environment
            for key in Catalog.Session.endpointKeys { environment[key] = endpoints[key] }
            command.environment = environment
        }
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
