import AppKit
import FlockKit
import Foundation
import Security
import Synchronization

@MainActor
enum ServiceUpgrade {
    private struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    private struct Pending: Codable {
        let id: UUID
        let installation: String
        let previous: String
        let target: String

        // A sibling keeps the backup on the same volume for RENAME_SWAP.
        func directory(for app: URL) -> URL {
            app.deletingLastPathComponent().appending(path: ".flock-recovery-\(id.uuidString)")
        }
    }

    private static let app = Bundle.main.bundleURL
    private static let marker = FlockPaths.directory.appending(path: "service-upgrade.json")
    private static let files = FileManager.default

    private static func build(at bundle: URL) throws -> String {
        let data = try Data(contentsOf: bundle.appending(path: "Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard plist?["CFBundleIdentifier"] as? String == "dev.flock.Flock",
              let build = plist?["FlockBackendBuild"] as? String, build.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw Failure(reason: "Flock couldn’t verify the background service build in \(bundle.path).")
        }
        return build
    }

    private static func verifyCopy(_ backup: URL, expected: String) throws {
        let attributes = try files.attributesOfItem(atPath: backup.deletingLastPathComponent().path)
        var code: SecStaticCode?
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? UInt32 == geteuid(),
              attributes[.posixPermissions] as? Int == 0o700,
              try backup.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try build(at: backup) == expected,
              SecStaticCodeCreateWithPath(backup as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckNestedCode), nil) == errSecSuccess else {
            throw Failure(reason: "Flock couldn’t verify the recovery copy at \(backup.path).")
        }
    }

    static func prepare(targetBuild: String) throws {
        let started = ContinuousClock.now
        let previous = try build(at: app)
        guard targetBuild.wholeMatch(of: /[0-9a-f]{64}/) != nil, previous != targetBuild,
              !files.fileExists(atPath: marker.path) else {
            throw Failure(reason: "Flock couldn’t start the service update. Reopen Flock and check for updates again.")
        }
        let pending = Pending(id: UUID(), installation: app.path, previous: previous, target: targetBuild)
        let directory = pending.directory(for: app)
        let backup = directory.appending(path: "Flock.app")
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try files.copyItem(at: app, to: backup)
            try verifyCopy(backup, expected: previous)
            try files.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard started.duration(to: .now) < .seconds(60) else {
                throw Failure(reason: "The recovery copy took too long. Try installing the update again.")
            }
            let temporary = marker.deletingLastPathComponent().appending(path: pending.id.uuidString)
            try JSONEncoder().encode(pending).write(to: temporary, options: .atomic)
            defer { try? files.removeItem(at: temporary) }
            guard renamex_np(temporary.path, marker.path, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure(reason: "Flock couldn’t record the pending update: \(String(cString: strerror(errno)))")
            }
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
        do {
            try BackgroundService.disable()
        } catch {
            try abort()
            throw error
        }
    }

    static func abort() throws {
        try recoverIfNeeded()
    }

    static func recoverIfNeeded() throws {
        guard Bundle.main.bundleIdentifier == "dev.flock.Flock",
              ProcessInfo.processInfo.environment["FLOCK_SERVICE"] == nil,
              ProcessInfo.processInfo.environment["FLOCK_STATE_DIR"] == nil,
              files.fileExists(atPath: marker.path) else { return }
        let pending = try JSONDecoder().decode(Pending.self, from: Data(contentsOf: marker))
        guard pending.installation == app.path else {
            throw Failure(reason: "Finish the pending update by opening Flock at \(pending.installation).")
        }
        let build = try build(at: app)
        let directory = pending.directory(for: app)
        let backup = directory.appending(path: "Flock.app")
        guard build == pending.target || build == pending.previous else {
            throw Failure(reason: "Flock found an unexpected service build. The backup is at \(backup.path).")
        }
        do {
            try BackgroundService.enable()
            try checkService(expected: build)
        } catch {
            guard build == pending.target else { throw error }
            try verifyCopy(backup, expected: pending.previous)
            do { try BackgroundService.disable() }
            catch BackgroundService.Failure.approval {
                // macOS never launched the new service.
            }
            guard renamex_np(app.path, backup.path, UInt32(RENAME_SWAP)) == 0 else {
                throw Failure(reason: "Flock couldn’t restore \(backup.path): \(String(cString: strerror(errno)))")
            }
            let launch = Process()
            launch.executableURL = URL(filePath: "/usr/bin/open")
            launch.arguments = ["-n", app.path]
            try launch.run()
            throw Failure(reason: "Flock restored the previous version because the new service failed to start. \(error.localizedDescription)")
        }
        try files.removeItem(at: marker)
        try? files.removeItem(at: directory)
    }

    // Startup must finish recovery before any window or session client can submit work.
    private static func checkService(expected: String) throws {
        let signal = DispatchSemaphore(value: 0)
        let result = Mutex<Result<String, Error>?>(nil)
        let probe = Task.detached {
            defer { signal.signal() }
            do {
                let build = try await FlockClient().updateStatus().build
                result.withLock { $0 = .success(build) }
            } catch {
                result.withLock { $0 = .failure(error) }
            }
        }
        guard signal.wait(timeout: .now() + 20) == .success else {
            probe.cancel()
            throw Failure(reason: "The Flock background service didn’t respond within 20 seconds.")
        }
        guard try result.withLock({ try $0?.get() }) == expected else {
            throw Failure(reason: "The running Flock background service belongs to a different build.")
        }
    }
}
