import Foundation
@testable import HerdrViewUI
import Testing

struct WorkspaceDiffTests {
    @Test func readsStagedUnstagedAndUntrackedChangesWithoutACommit() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/git")
            process.arguments = ["-C", directory.path] + arguments
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        #expect(throws: (any Error).self) { try WorkspaceDiff.read(in: directory.path) }
        try git("init", "--quiet")
        #expect(try WorkspaceDiff.read(in: directory.path).isEmpty)
        let file = directory.appending(path: "example.txt")
        try "first\n".write(to: file, atomically: true, encoding: .utf8)
        try git("add", "example.txt")
        try "second\n".write(to: file, atomically: true, encoding: .utf8)
        try "private\n".write(to: directory.appending(path: "untracked.txt"), atomically: true, encoding: .utf8)
        let changes = try WorkspaceDiff.read(in: directory.path)
        #expect(changes.contains("+first"))
        #expect(changes.contains("+second"))
        #expect(changes.contains("untracked.txt"))
        #expect(!changes.contains("private"))
    }
}
