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
        #expect(build.scheme == scheme)
        let url = try #require(URL(string: "\(scheme)://settings?tab=integrations"))
        #expect(try AppURL(url, flock: true, installation: build) == .settings(.integrations))
        let other = FlockInstallation(id: id == nil ? "main" : nil)
        #expect(throws: AppURLError.self) { try AppURL(url, flock: true, installation: other) }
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
