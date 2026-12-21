import AgentKit
import Foundation
import HookBridgeKit

/// Why approvals of Antigravity CLI reach the terminal instead of HerdrView, from the logs the bridge scripts write.
///
/// Contract:
/// - `problem(bridge:release:)` returns `"Approvals go to the terminal: <reason>"` for the first that applies: an I/O
///   failure of the bridge; a failed statusline capture (`logs/statusline.log`, which `herdr-view-statusline.sh` keeps
///   exactly while capturing fails); the last line of `logs/hook.log` while its level is `failure`
///   (`herdr-view-agy-hook.py`); `release`, a release answer the app could not write. Nil when none applies.
/// - Reads the logs on every call and never throws: an unreadable log counts as no failure.
struct ApprovalHealth: Sendable {
    static let prefix = "Approvals go to the terminal: "

    /// The bridge directory (`<app bridge>/antigravity`).
    let directory: URL

    func problem(bridge: BridgeError?, release: String?) -> String? {
        let reason: String? = if case let .io(path, reason)? = bridge {
            "HerdrView cannot use \(path): \(reason)"
        } else {
            captureFailure().map { "the statusline capture fails (\($0)), so the hook cannot read the mode" }
                ?? hookFailure() ?? release
        }
        return reason.map { Self.prefix + $0 }
    }

    /// The last line `herdr-view-statusline.sh` logged, without its time.
    func captureFailure() -> String? {
        lastLine(of: "statusline.log").map { line in
            line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? line
        }
    }

    /// Reason of the last `herdr-view-agy-hook.py` log line while its level is `failure`.
    func hookFailure() -> String? {
        guard let parts = lastLine(of: "hook.log")?.split(separator: " ", maxSplits: 2), parts.count == 3,
              parts[1] == "failure" else { return nil }
        return String(parts[2])
    }

    private func lastLine(of name: String) -> String? {
        let data = (try? ConfigFile.contents(of: directory.appending(path: "logs/\(name)"))) ?? nil
        return data.flatMap { String(decoding: $0, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) }
    }
}
