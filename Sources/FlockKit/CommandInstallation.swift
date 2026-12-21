import AgentKit
import Foundation

package struct CommandInstallation: Sendable {
    package enum Status: Equatable {
        case available
        case installed
        case conflict(String)
        case unavailable
    }

    let launcher: URL
    let link: URL
    let directories: [String]

    package init(home: URL = .homeDirectory, bundle: URL = Bundle.main.bundleURL,
                 directories: [String] = ExecutableLookup.directories) {
        launcher = bundle.appending(path: "Contents/Resources/bin/flock")
        link = home.appending(path: ".local/bin/flock")
        self.directories = directories
    }

    package func status() -> Status {
        let files = FileManager.default
        if let target = try? files.destinationOfSymbolicLink(atPath: link.path) {
            return target == launcher.path ? .installed : .conflict(link.path)
        }
        if files.fileExists(atPath: link.path) { return .conflict(link.path) }
        guard files.isExecutableFile(atPath: launcher.path) else { return .unavailable }
        for directory in directories where directory.hasPrefix("/") {
            let path = URL(filePath: directory).appending(path: "flock")
            if path != launcher, files.isExecutableFile(atPath: path.path) { return .conflict(path.path) }
        }
        return .available
    }

    package func install() throws {
        guard status() == .available else { throw RuntimeError("Command unavailable or already installed") }
        let files = FileManager.default
        try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: launcher.path)
    }

    package func uninstall() throws {
        guard status() == .installed else { throw RuntimeError("The link no longer points to Flock") }
        guard unlink(link.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
