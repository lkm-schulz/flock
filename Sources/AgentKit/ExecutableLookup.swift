import Foundation

/// Finds an agent CLI the way a login shell would, for the Integrations settings. The app starts without the login
/// shell `PATH`, so the usual install locations of Homebrew, `~/.local/bin` and mise shims are searched too.
public enum ExecutableLookup {
    /// Path of the first executable `name` in `PATH`, then the usual install locations; nil when none exists.
    public static func find(_ name: String) -> String? {
        directories.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    package static var directories: [String] {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.local/share/mise/shims"]
    }
}
