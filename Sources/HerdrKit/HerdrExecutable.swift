import Foundation

/// Location of the `herdr` executable, for features that run the CLI (terminal streaming, starting a client).
public enum HerdrExecutable {
    /// Path of the first executable among `$HERDR_BIN`, `~/.local/bin/herdr`, `/opt/homebrew/bin/herdr`,
    /// `/usr/local/bin/herdr`; throws `HerdrError.unavailable` when none exists.
    public static func locate() throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            ProcessInfo.processInfo.environment["HERDR_BIN"],
            "\(home)/.local/bin/herdr", "/opt/homebrew/bin/herdr", "/usr/local/bin/herdr",
        ].compactMap { $0 }
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw HerdrError.unavailable(
                "herdr binary not found (looked in $HERDR_BIN, ~/.local/bin, /opt/homebrew/bin, /usr/local/bin)"
            )
        }
        return path
    }
}
