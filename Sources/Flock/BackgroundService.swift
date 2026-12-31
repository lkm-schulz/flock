import FlockKit
import Foundation
import ServiceManagement

enum BackgroundService {
    private static var agent: SMAppService {
        SMAppService.agent(plistName: FlockIPC.service + ".plist")
    }

    enum Failure: LocalizedError {
        case approval, missing, unavailable, registration(String)

        var errorDescription: String? {
            switch self {
            case .approval: "Allow Flock to run in the background in System Settings."
            case .missing: "Reinstall Flock to restore the missing background service."
            case .unavailable: "Flock couldn’t start the background service. Try refreshing."
            case let .registration(reason): "Couldn’t register the Flock background service: \(reason)"
            }
        }
    }

    static func enable() throws {
        let service = agent
        // Before first registration macOS can report notFound even with the plist in the bundle.
        let status = service.status
        if status == .notRegistered || status == .notFound {
            do {
                try service.register()
            } catch {
                if service.status == .requiresApproval { throw Failure.approval }
                if service.status != .enabled { throw Failure.registration(error.localizedDescription) }
            }
        }
        switch service.status {
        case .enabled: return
        case .requiresApproval: throw Failure.approval
        case .notFound: throw Failure.missing
        default: throw Failure.unavailable
        }
    }

    static func disable() throws {
        let service = agent
        if service.status == .requiresApproval { throw Failure.approval }
        if service.status == .enabled { try service.unregister() }
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // Run registration in the installed app so Service Management can identify the owning bundle.
    static func handleInstallerCommand() {
        let args = CommandLine.arguments.dropFirst()
        do {
            if args.elementsEqual(["--protocol-version"]) {
                print(FlockIPC.version)
            } else if args.elementsEqual(["--agent-status"]) {
                switch agent.status {
                case .enabled: print("enabled")
                case .notRegistered: print("unregistered")
                case .requiresApproval: throw Failure.approval
                default: throw Failure.unavailable
                }
            } else if args.elementsEqual(["--register-agent"]) {
                try enable()
            } else if args.elementsEqual(["--unregister-agent"]) {
                try disable()
            } else {
                return
            }
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("Flock: \(error.localizedDescription)\n".utf8))
            if case Failure.approval = error { exit(77) }
            exit(EXIT_FAILURE)
        }
    }
}
