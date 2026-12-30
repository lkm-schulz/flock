@testable import FileStoreKit
import Foundation
import Testing

@Suite struct SQLiteConnectionTests {
    /// Writes a WAL database with one row to `folder`, without the files of a running writer in `leaving`.
    private func database(in folder: URL, leaving suffixes: [String]) throws -> URL {
        let manager = FileManager.default
        let source = folder.appending(path: "source"), copy = folder.appending(path: "copy #1?")
        for directory in [source, copy] { try manager.createDirectory(at: directory, withIntermediateDirectories: true) }
        let live = try SQLiteConnection(source.appending(path: "a.sqlite"), subject: "Test")
        try live.run("PRAGMA journal_mode=WAL")
        try live.run("CREATE TABLE t(x TEXT)")
        try live.run("INSERT INTO t VALUES('row')")
        if !suffixes.contains("-wal") { try live.run("PRAGMA wal_checkpoint(TRUNCATE)") }
        for suffix in [""] + suffixes {
            try manager.copyItem(at: source.appending(path: "a.sqlite" + suffix), to: copy.appending(path: "a.sqlite" + suffix))
        }
        return copy.appending(path: "a.sqlite")
    }

    @Test(arguments: [([], true), (["-wal", "-shm"], true), (["-wal"], false)] as [([String], Bool)])
    func readsForeignDatabaseWithoutCreatingFiles(suffixes: [String], isReadable: Bool) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try database(in: folder, leaving: suffixes)
        var rows = [String]()
        // A log without its index can hold newer rows, so the database file alone must not be read.
        if isReadable {
            try SQLiteConnection.reading(file, subject: "Test").run("SELECT x FROM t") { rows.append(SQLiteConnection.text($0, 0)!); return true }
            #expect(rows == ["row"])
        } else {
            #expect(throws: SQLiteError.self) { try SQLiteConnection.reading(file, subject: "Test") }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(Set(names) == Set(([""] + suffixes).map { "a.sqlite" + $0 }))
    }
}
