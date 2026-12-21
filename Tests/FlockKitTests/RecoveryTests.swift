import FlockKit
import Foundation
import Testing

struct RecoveryTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var url: URL { directory.appending(path: "state.json") }
    private var previous: URL { directory.appending(path: "state.previous.json") }
    private var file: RecoveryFile<[String]> { RecoveryFile(url: url) }

    @Test func retainsPreviousDistinctSnapshot() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try file.load() == nil)
        try file.save(["/work/one"])
        let first = try Data(contentsOf: url)
        #expect(String(decoding: first, as: UTF8.self).contains("/work/one"))
        try file.save(["two"])
        try file.save(["two"])
        #expect(try file.load() == ["two"])
        #expect(try Data(contentsOf: previous) == first)
    }

    @Test(arguments: [true, false])
    func recoversDamagedOrMissingPrimary(missing: Bool) throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try file.save(["one"])
        try file.save(["two"])
        if missing {
            try FileManager.default.removeItem(at: url)
        } else {
            try Data("{".utf8).write(to: url)
        }
        #expect(try file.load() == ["one"])
        try file.save(["three"])
        #expect(try file.load() == ["three"])
        #expect(try RecoveryFile<[String]>(url: previous).load() == ["one"])
    }

    @Test func upgradedSnapshotRejectsWritesFromPreviousReader() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try file.save(["draft"])
        let upgraded = RecoveryFile<[String]>(url: url, version: 2)
        #expect(try upgraded.load() == ["draft"])
        try upgraded.save(["edited draft"])
        #expect(throws: (any Error).self) { try file.save(["older edit"]) }
        #expect(try upgraded.load() == ["edited draft"])
    }

    @Test func refusesFutureVersionEvenWithValidBackup() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try file.save(["old"])
        try file.save(["current"])
        let future = Data(#"{"version":2,"renamed":true}"#.utf8)
        try future.write(to: url)
        #expect(throws: (any Error).self) { try file.load() }
        #expect(throws: (any Error).self) { try file.save(["replacement"]) }
        #expect(try Data(contentsOf: url) == future)
    }

    @Test func preservesUnrecoverableFile() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try file.save(["one"])
        let truncated = Data("{".utf8)
        try truncated.write(to: url)
        #expect(throws: DecodingError.self) { try file.load() }
        #expect(throws: DecodingError.self) { try file.save(["replacement"]) }
        #expect(try Data(contentsOf: url) == truncated)
    }
}
