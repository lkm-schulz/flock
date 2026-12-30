import Foundation

/// Configuration directory of Codex.
public enum CodexHome {
    /// `$CODEX_HOME`, else `~/.codex`.
    public static var defaultURL: URL {
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty { return URL(filePath: home) }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
    }
}
