import Foundation

/// Distribution channel of a build. The composition root picks the channel; Settings show it.
public enum AppChannel: String, Sendable, Hashable {
    case release
    case dev
}

/// Identity of a bundled build: `CFBundleVersion` (commit count of the built HEAD, written by
/// `scripts/install-flock.sh`) and the optional `HerdrViewCommit` (short SHA).
public struct BuildVersion: Sendable, Hashable, CustomStringConvertible {
    public let number: Int
    public let commit: String?

    public init(number: Int, commit: String?) {
        self.number = number
        self.commit = commit
    }

    /// Nil when `CFBundleVersion` is missing or not an integer.
    public init?(info: [String: Any]) {
        guard let text = info["CFBundleVersion"] as? String, let number = Int(text) else { return nil }
        self.init(number: number, commit: info["HerdrViewCommit"] as? String)
    }

    /// Reads `Contents/Info.plist` of the bundle at `bundle` from disk, not from the `Bundle` cache, so a bundle
    /// replaced after launch reports the new build. Nil when the file is missing or unreadable.
    public init?(bundleAt bundle: URL) {
        guard let data = try? Data(contentsOf: bundle.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        self.init(info: info)
    }

    public var description: String {
        commit.map { "\(number) (\($0))" } ?? "\(number)"
    }

    /// True when relaunching would run `installed` instead of `running` and `installed` is not older: a higher build
    /// number, or the same number from another commit (rebuilt after an amend or rebase). Nil on either side is false.
    public static func isUpdate(installed: BuildVersion?, running: BuildVersion?) -> Bool {
        guard let installed, let running else { return false }
        if installed.number != running.number { return installed.number > running.number }
        return installed.commit != running.commit
    }
}

/// Build installed at the path the app was launched from.
public protocol InstalledBuildSource: Sendable {
    /// First element = build on disk now, then each change; nil while the bundle is missing or unreadable (mid-replace).
    /// Never fails.
    func builds() -> AsyncStream<BuildVersion?>
}

/// `InstalledBuildSource` polling `Contents/Info.plist` of `bundle`. Polling, not a vnode watch: an install swaps the
/// whole bundle directory, which leaves a watch on the old `Contents` directory or file pointing at the replaced copy.
public struct BundleBuildSource: InstalledBuildSource {
    public let bundle: URL
    public let interval: Duration

    public init(bundle: URL, interval: Duration = .seconds(5)) {
        self.bundle = bundle
        self.interval = interval
    }

    public func builds() -> AsyncStream<BuildVersion?> {
        let bundle = bundle, interval = interval
        return AsyncStream { continuation in
            let task = Task {
                var last: BuildVersion??
                while !Task.isCancelled {
                    let current = BuildVersion(bundleAt: bundle)
                    if last != .some(current) {
                        continuation.yield(current)
                        last = current
                    }
                    try? await Task.sleep(for: interval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
