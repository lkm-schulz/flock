import CoreGraphics
import Foundation
import ShellKit
import Testing

struct AppChannelTests {
    @Test(arguments: [("release" as String?, AppChannel.release), ("dev", .dev), ("Release", .dev), (nil, .dev)])
    func onlyExactReleaseValueSelectsRelease(value: String?, expected: AppChannel) {
        #expect(AppChannel(infoValue: value) == expected)
    }

    @Test func nonStringValueSelectsDev() {
        #expect(AppChannel(infoValue: 1) == .dev)
    }

    @Test func releaseUsesHookDefaultDirectory() {
        #expect(AppChannel.release.supportDirectoryName == "HerdrView")
        #expect(AppChannel.dev.supportDirectoryName != AppChannel.release.supportDirectoryName)
    }
}

struct BuildVersionTests {
    @Test func parsesInfo() {
        #expect(BuildVersion(info: ["CFBundleVersion": "42", "HerdrViewCommit": "abc1234"])
            == BuildVersion(number: 42, commit: "abc1234"))
        #expect(BuildVersion(info: ["CFBundleVersion": "42"]) == BuildVersion(number: 42, commit: nil))
        #expect(BuildVersion(info: ["CFBundleVersion": "0.1"]) == nil)
        #expect(BuildVersion(info: [:]) == nil)
    }

    @Test(arguments: [
        (BuildVersion(number: 43, commit: "b"), BuildVersion(number: 42, commit: "a"), true),
        (BuildVersion(number: 42, commit: "b"), BuildVersion(number: 42, commit: "a"), true),
        (BuildVersion(number: 42, commit: "a"), BuildVersion(number: 42, commit: "a"), false),
        (BuildVersion(number: 41, commit: "b"), BuildVersion(number: 42, commit: "a"), false),
    ])
    func update(installed: BuildVersion, running: BuildVersion, expected: Bool) {
        #expect(BuildVersion.isUpdate(installed: installed, running: running) == expected)
    }

    @Test func unknownSideIsNoUpdate() {
        let build = BuildVersion(number: 1, commit: "a")
        #expect(!BuildVersion.isUpdate(installed: nil, running: build))
        #expect(!BuildVersion.isUpdate(installed: build, running: nil))
    }
}

struct BundleBuildSourceTests {
    private func writeBundle(_ bundle: URL, version: String, commit: String) throws {
        let contents = bundle.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleVersion": version, "HerdrViewCommit": commit], format: .xml, options: 0
        )
        try data.write(to: contents.appending(path: "Info.plist"))
    }

    @Test func yieldsCurrentBuildThenEachChange() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "BundleBuildSourceTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appending(path: "HerdrView.app")
        try writeBundle(bundle, version: "1", commit: "a")

        var builds = BundleBuildSource(bundle: bundle, interval: .milliseconds(10)).builds().makeAsyncIterator()
        #expect(await builds.next() == .some(BuildVersion(number: 1, commit: "a")))

        // Replaced the way scripts/install.sh does it: a whole new bundle directory at the same path.
        let staged = root.appending(path: "staged.app")
        try writeBundle(staged, version: "2", commit: "b")
        try FileManager.default.removeItem(at: bundle)
        #expect(await builds.next() == .some(nil))
        try FileManager.default.moveItem(at: staged, to: bundle)
        #expect(await builds.next() == .some(BuildVersion(number: 2, commit: "b")))
    }
}

struct OffscreenPlacementTests {
    @Test(arguments: [
        (AppChannel.dev, ["HERDR_VIEW_OFFSCREEN": "1"], true),
        (.release, ["HERDR_VIEW_OFFSCREEN": "1"], false),
        (.dev, ["HERDR_VIEW_OFFSCREEN": "0"], false),
        (.dev, [:], true),
        (.release, [:], false),
    ])
    func devBuildsHideWindowsUnlessFlagIsZero(channel: AppChannel, environment: [String: String], expected: Bool) {
        #expect(OffscreenPlacement.isRequested(channel: channel, environment: environment) == expected)
    }

    @Test func parksBelowEveryScreen() {
        let screens = [CGRect(x: 0, y: 0, width: 2560, height: 1440), CGRect(x: -1920, y: -300, width: 1920, height: 1080)]
        let size = CGSize(width: 1100, height: 800)
        let origin = OffscreenPlacement.parkingOrigin(for: size, screens: screens, margin: 50)
        #expect(origin == CGPoint(x: -1920, y: -1150))
    }

    @Test func parksBelowOriginWithoutScreens() {
        #expect(OffscreenPlacement.parkingOrigin(for: CGSize(width: 10, height: 20), screens: [], margin: 5)
            == CGPoint(x: 0, y: -25))
    }
}
