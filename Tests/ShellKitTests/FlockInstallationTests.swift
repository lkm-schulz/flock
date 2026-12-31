import Foundation
import ShellKit
import Testing

@Suite struct FlockInstallationTests {
    @Test(arguments: [
        (nil, "Flock", "flock", ""),
        ("main", "Flock Main", "flock-main", ".main"),
        ("dev", "Flock Dev", "flock-dev", ".dev"),
        ("dev.my-feature", "Flock Dev (my-feature)", "flock-dev-my-feature", ".dev.my-feature"),
    ] as [(String?, String, String, String)])
    func independentInstallations(id: String?, folder: String, scheme: String, suffix: String) throws {
        let build = FlockInstallation(id: id)
        #expect(build.appID == "dev.flock.Flock" + suffix)
        #expect(build.service == "dev.flock.flockd" + suffix)
        #expect(build.stateFolder == folder)
        #expect(build.peerFolder(serviceName: build.service) == nil)
        #expect(build.peerFolder(serviceName: "dev.flock.flockd.dev../tmp") == nil)
        #expect(build.scheme == scheme)
        let url = try #require(URL(string: "\(scheme)://settings?tab=integrations"))
        #expect(try AppURL(url, flock: true, installation: build) == .settings(.integrations))
        let other = FlockInstallation(id: id == nil ? "main" : nil)
        #expect(other.peerFolder(serviceName: build.service) == folder)
        #expect(throws: AppURLError.self) { try AppURL(url, flock: true, installation: other) }
    }

    @Test func installerRefusesToOverwriteAnotherBuild() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        let scripts = home.appending(path: "scripts")
        try files.createDirectory(at: scripts, withIntermediateDirectories: true)
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for script in ["install-flock.sh", "flock-installation.sh"] {
            try files.copyItem(at: root.appending(path: "scripts/" + script), to: scripts.appending(path: script))
        }
        for app in ["Flock Dev", "Flock Dev (Preview)"] {
            let contents = home.appending(path: "Applications/\(app).app/Contents")
            try files.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(["CFBundleIdentifier": "dev.flock.Flock"])
                .write(to: contents.appending(path: "Info.plist"))
        }
        func rejection(_ args: [String], mode: String? = nil) throws -> String {
            let process = Process()
            process.executableURL = scripts.appending(path: "install-flock.sh")
            process.arguments = args
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            process.environment?["FLOCK_INSTALL_MODE"] = mode
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            let error = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus != 0)
            return String(decoding: error, as: UTF8.self)
        }
        #expect(try rejection([]).contains("Flock Dev.app: move the existing"))
        #expect(try rejection(["--manager", "--name", "preview"], mode: "main").contains("Flock Dev (Preview).app: move the existing"))
        #expect(try rejection(["--name", "../preview"]).contains("invalid build name"))
        #expect(try rejection([], mode: "release").contains("expected main or dev"))
    }

    @Test func terminalCannotRedirectAnotherBuildsLauncher() {
        let build = FlockInstallation(id: "dev.preview")
        let environment = ["FLOCK_SESSION_ID": "Flock/one", "FLOCK_SERVICE": "dev.flock.flockd"]
        #expect(build.serviceName(in: environment) == "dev.flock.flockd.dev.preview")
        #expect(build.serviceName(in: ["FLOCK_SERVICE": "test.flockd"]) == "test.flockd")
        #expect(build.serviceName(in: ["FLOCK_SERVICE": "test.flockd", "FLOCK_SESSION_ID": "Flock/one"]) == "test.flockd")
        #expect(build.serviceName(in: ["FLOCK_STATE_DIR": "/tmp/test", "FLOCK_SERVICE": "test.flockd",
                                        "FLOCK_SESSION_ID": "Flock/one"]) == "test.flockd")
    }
}
