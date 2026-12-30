import Foundation

/// Terminal the "Open in Terminal" action uses.
public enum TerminalChoice: String, Sendable, Hashable, Codable, CaseIterable {
    /// Ghostty when installed, else Terminal.
    case automatic
    case ghostty
    case terminal
    /// `TerminalLaunchSettings.customCommand`, run by `/bin/sh -c`.
    case custom
}

public struct TerminalLaunchSettings: Sendable, Hashable, Codable {
    public var terminal: TerminalChoice
    /// Shell command for `.custom`; `{command}` is replaced by the shell-quoted Herdr command line.
    public var customCommand: String
    /// Bring the terminal of a running Herdr client to the front instead of starting a new client.
    public var reuseClient: Bool

    public init(terminal: TerminalChoice = .automatic, customCommand: String = "", reuseClient: Bool = true) {
        self.terminal = terminal
        self.customCommand = customCommand
        self.reuseClient = reuseClient
    }
}

/// How to show Herdr in a terminal, after the pane or tab was focused in Herdr.
public enum TerminalLaunchPlan: Sendable, Hashable {
    /// Activate the app hosting a running Herdr client.
    case activate(processID: Int32)
    /// Run a process; Herdr starts as a new client attached to the session.
    case run(executable: String, arguments: [String])

    package static func directory(_ path: String, app: String, ghostty: String?, command: String = "") -> Self {
        if !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Keep the directory out of the shell source even when the template quotes the argument.
            return .run(executable: "/bin/sh", arguments: ["-c", command, "flock", path])
        }
        let name = app.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = name.isEmpty ? (ghostty ?? "Terminal") : name
        return .run(executable: "/usr/bin/open", arguments: ["-a", target, path])
    }

    /// - Parameters:
    ///   - herdr: path of the `herdr` executable.
    ///   - ghostty: path of `Ghostty.app` when installed.
    ///   - clientHost: process ID of the app hosting a running Herdr client, if any.
    public static func make(
        settings: TerminalLaunchSettings, herdr: String, ghostty: String?, clientHost: Int32?
    ) -> TerminalLaunchPlan {
        if settings.reuseClient, let clientHost { return .activate(processID: clientHost) }
        let terminal: TerminalChoice = switch settings.terminal {
        case .automatic: ghostty == nil ? .terminal : .ghostty
        case .ghostty where ghostty == nil: .terminal
        default: settings.terminal
        }
        switch terminal {
        case .ghostty:
            // `-e` makes Ghostty start a fresh instance that runs the command and quits with it.
            return .run(executable: "/usr/bin/open", arguments: ["-na", ghostty ?? "Ghostty", "--args", "-e", herdr])
        case .custom where !settings.customCommand.isEmpty:
            let command = settings.customCommand.replacingOccurrences(of: "{command}", with: shellQuoted(herdr))
            return .run(executable: "/bin/sh", arguments: ["-c", command])
        default:
            // Terminal runs an executable file passed to it in a new window.
            return .run(executable: "/usr/bin/open", arguments: ["-a", "Terminal", herdr])
        }
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Finds the app hosting a running Herdr client from a process listing.
public enum HerdrClientLocator {
    /// - Parameters:
    ///   - processList: output of `ps -axo pid=,ppid=,tty=,comm=`.
    ///   - appProcessIDs: process IDs of regular apps (candidates for activation).
    /// - Returns: the app process that is the nearest ancestor of a Herdr client. A client is a `herdr` process with
    ///   a controlling terminal; the server has none.
    public static func clientHost(processList: String, appProcessIDs: Set<Int32>) -> Int32? {
        var parent: [Int32: Int32] = [:]
        var clients: [Int32] = []
        for line in processList.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4, let pid = Int32(fields[0]), let ppid = Int32(fields[1]) else { continue }
            parent[pid] = ppid
            let name = fields[3].split(separator: "/").last.map(String.init) ?? ""
            if name == "herdr", fields[2] != "??" { clients.append(pid) }
        }
        for client in clients {
            var current = parent[client]
            var hops = 0
            while let pid = current, pid > 1, hops < 64 {
                if appProcessIDs.contains(pid) { return pid }
                current = parent[pid]
                hops += 1
            }
        }
        return nil
    }
}
