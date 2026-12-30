import Foundation

/// Both signed bundles carry the same installation ID. Published builds omit it.
package struct FlockInstallation: Sendable {
    package static let current = FlockInstallation(id: Bundle.main.object(forInfoDictionaryKey: "FlockInstallID") as? String)

    private let id: String?

    package init(id: String?) { self.id = id }

    private var suffix: String { id.map { "." + $0 } ?? "" }
    package var appID: String { "dev.flock.Flock" + suffix }
    private static let servicePrefix = "dev.flock.flockd"
    package var service: String { Self.servicePrefix + suffix }
    package var scheme: String { "flock" + suffix.replacingOccurrences(of: ".", with: "-") }
    package var isDeveloperBuild: Bool { id != nil && id != "main" }

    // A terminal exports its service for commands in that terminal. A command from another
    // installation must send requests to the service paired with the app it will open.
    package func serviceName(in environment: [String: String]) -> String {
        guard let override = environment["FLOCK_SERVICE"] else { return service }
        if environment["FLOCK_SESSION_ID"] != nil, environment["FLOCK_STATE_DIR"] == nil,
           override == Self.servicePrefix || override.hasPrefix(Self.servicePrefix + ".") {
            return service
        }
        return override
    }

    package func peerFolder(serviceName: String) -> String? {
        guard serviceName != service else { return nil }
        if serviceName == Self.servicePrefix { return FlockInstallation(id: nil).stateFolder }
        let prefix = Self.servicePrefix + "."
        guard serviceName.hasPrefix(prefix) else { return nil }
        let id = String(serviceName.dropFirst(prefix.count))
        guard id.wholeMatch(of: /main|dev(\.[a-z0-9-]{1,48})?/) != nil else { return nil }
        return FlockInstallation(id: id).stateFolder
    }

    package var stateFolder: String {
        switch id {
        case nil: "Flock"
        case "main": "Flock Main"
        case "dev": "Flock Dev"
        case let name?: "Flock Dev (\(name.dropFirst("dev.".count)))"
        }
    }
}
