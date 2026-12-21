import Foundation
import Testing
@testable import FlockKit

struct CommandInstallationTests {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let files = FileManager.default

    private func fixture() throws -> CommandInstallation {
        let command = CommandInstallation(home: root, bundle: root.appending(path: "App Folder/Flock.app"),
                                          directories: [root.path])
        try files.createDirectory(at: command.launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: command.launcher.path, withDestinationPath: "/bin/sh")
        return command
    }

    @Test func installAndRemoveOnlyLink() throws {
        defer { try? files.removeItem(at: root) }
        let command = try fixture()
        #expect(command.status() == .available)
        try command.install()
        #expect(command.status() == .installed)
        #expect(files.isExecutableFile(atPath: command.link.path))
        try command.uninstall()
        #expect(command.status() == .available)
        #expect(files.isExecutableFile(atPath: command.launcher.path))
    }

    @Test func refusesExistingCommandElsewhere() throws {
        defer { try? files.removeItem(at: root) }
        let command = try fixture()
        let other = root.appending(path: "flock")
        try files.createSymbolicLink(atPath: other.path, withDestinationPath: "/bin/sh")
        #expect(command.status() == .conflict(other.path))
        #expect(throws: Error.self) { try command.install() }
        #expect(!files.fileExists(atPath: command.link.path))
    }

    @Test func preservesForeignFilesAndBrokenLinks() throws {
        defer { try? files.removeItem(at: root) }
        let command = try fixture()
        try command.install()
        try files.removeItem(at: command.link)
        try Data("other".utf8).write(to: command.link)
        #expect(throws: Error.self) { try command.uninstall() }
        #expect(throws: Error.self) { try command.install() }
        #expect(try String(contentsOf: command.link, encoding: .utf8) == "other")
        try files.removeItem(at: command.link)
        try files.createSymbolicLink(atPath: command.link.path, withDestinationPath: "missing")
        #expect(command.status() == .conflict(command.link.path))
        #expect(throws: Error.self) { try command.uninstall() }
        #expect(try files.destinationOfSymbolicLink(atPath: command.link.path) == "missing")
    }
}
