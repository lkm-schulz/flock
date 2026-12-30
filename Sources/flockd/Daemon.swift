import AppKit
import FlockKit
import Foundation

@main
enum FlockDaemon {
    private static func launch(_ args: ArraySlice<String>) async throws {
        let cwd = FileManager.default.currentDirectoryPath
        guard let request = FlockLaunch(args, cwd: cwd) else {
            let agents = Provider.agents.map { "flock " + $0.kind.rawValue }.joined(separator: " | ")
            throw LaunchError("usage: flock <path> | flock (ws|workspace) open <path> | " + agents)
        }
        let environment = ProcessInfo.processInfo.environment
        let terminal = environment["FLOCK_SESSION_ID"]
        guard terminal == nil || environment["FLOCK_SERVICE"] == FlockIPC.service else {
            throw LaunchError("flock: terminal belongs to another installation. Open a new terminal in Flock.")
        }
        let source = terminal.flatMap(flockID)
        let command: FlockCommand
        let action: String
        switch request {
        case let .agent(provider):
            guard let terminal, source != nil else {
                throw LaunchError("flock: run inside a Flock terminal")
            }
            command = .launch(terminal: terminal, provider: provider, directory: cwd)
            action = "session"
        case let .workspace(directory):
            command = .openWorkspace(directory: directory)
            action = "workspace"
        }
        let update = try await FlockClient().perform(command)
        guard let id = update.selected.flatMap(flockID) else {
            throw LaunchError("flock: missing \(action) ID")
        }
        let from = source.map { "?from=" + $0.uuidString } ?? ""
        let open = Process()
        open.executableURL = URL(filePath: "/usr/bin/open")
        let installation = FlockIPC.installation
        open.arguments = ["-b", installation.appID, "\(installation.scheme)://\(action)/\(id.uuidString)\(from)"]
        try open.run()
        open.waitUntilExit()
        guard open.terminationStatus == 0 else {
            throw LaunchError("flock: \(action) \(id): couldn't open Flock (exit \(open.terminationStatus))")
        }
    }

    private static func flockID(_ value: String) -> UUID? {
        guard value.hasPrefix("Flock/") else { return nil }
        return UUID(uuidString: String(value.dropFirst("Flock/".count)))
    }

    private struct LaunchError: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    private static func startMaintenance(_ engine: SessionEngine, power: any SystemPower) {
        engine.follow(power)
        Task {
            do { try await engine.restore() }
            catch { FileHandle.standardError.write(Data("flockd: \(error.localizedDescription)\n".utf8)) }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) }
                catch { return }
                await engine.compactIdleSessions(using: .current(), lifetime: .current(), power: power)
            }
        }
    }

    /// Agent processes outlive the service unless the service stops them.
    @MainActor private static func stopAgentsOnTermination(_ engine: SessionEngine) -> any DispatchSourceSignal {
        // Child processes inherit an ignored signal but not a handler, and must still react to SIGTERM.
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            Task {
                await engine.stopAgents()
                // launchd restarts the service only after an unsuccessful exit.
                exit(128 + SIGTERM)
            }
        }
        source.resume()
        return source
    }

    @MainActor static func main() {
        let args = CommandLine.arguments.dropFirst()
        let ping = args.elementsEqual(["--ping"])
        let reserveUpdate = args.elementsEqual(["--reserve-update"])
        let cancelUpdate = args.elementsEqual(["--cancel-update"])
        if ping || reserveUpdate || cancelUpdate || args.elementsEqual(["--check"]) || args.first == "--launch" {
            Task {
                do {
                    if args.first == "--launch" {
                        try await launch(args.dropFirst())
                        exit(EXIT_SUCCESS)
                    }
                    if ping {
                        try await FlockClient().ping()
                        exit(EXIT_SUCCESS)
                    }
                    if reserveUpdate {
                        let status = try await FlockClient().reserveUpdate(force: false)
                        guard let reservation = status.reservation else {
                            throw LaunchError("flockd: background service busy: " + status.blockers.joined(separator: ", "))
                        }
                        print(reservation.uuidString)
                        exit(EXIT_SUCCESS)
                    }
                    if cancelUpdate {
                        guard let line = readLine(), let token = UUID(uuidString: line) else {
                            throw LaunchError("flockd: invalid update reservation")
                        }
                        try await FlockClient().cancelUpdate(token)
                        exit(EXIT_SUCCESS)
                    }
                    let catalog = try await FlockClient().snapshot()
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    print(String(decoding: try encoder.encode(catalog), as: UTF8.self))
                    exit(EXIT_SUCCESS)
                } catch {
                    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                    exit(EXIT_FAILURE)
                }
            }
            dispatchMain()
        }
        // A LaunchAgent inherits a minimal PATH. Agent tools need the same local installations as the CLI.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        setenv("PATH", "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(path)", 1)
        let environment = ProcessInfo.processInfo.environment
        let installed = environment["FLOCK_SERVICE"] == nil && environment["FLOCK_STATE_DIR"] == nil && FlockIPC.containingApp != nil
        let engine = SessionEngine(peerDirectories: {
            guard installed else { return [] }
            return NSWorkspace.shared.runningApplications.compactMap { app in
                guard let id = app.bundleIdentifier, let folder = FlockIPC.installation.peerFolder(serviceName: id) else { return nil }
                return URL.applicationSupportDirectory.appending(path: folder)
            }
        })
        let delegate = FlockService(engine: engine)
        let termination = stopAgentsOnTermination(engine)
        startMaintenance(engine, power: RootDomainPower())
        let listener = NSXPCListener(machServiceName: FlockIPC.service)
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime((delegate, listener, termination)) {
            guard installed, let app = FlockIPC.containingApp else { dispatchMain() }
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            let menu = ServiceMenu(engine: engine, app: app)
            withExtendedLifetime(menu) { application.run() }
        }
    }
}
