import Foundation

/// Configuration directory of the Gemini tools, which holds the files of Antigravity CLI.
public enum GeminiHome {
    /// `$HERDR_VIEW_GEMINI_HOME`, else `~/.gemini`.
    public static var defaultURL: URL {
        if let home = ProcessInfo.processInfo.environment["HERDR_VIEW_GEMINI_HOME"], !home.isEmpty {
            return URL(filePath: home)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".gemini")
    }
}
