import Foundation
import SQLite3

package struct SQLiteError: LocalizedError {
    package let errorDescription: String?
}

/// One SQLite connection. Every failure throws `SQLiteError` with the reason of SQLite.
package final class SQLiteConnection {
    package let handle: OpaquePointer
    /// Prefix of every error message.
    private let subject: String

    private init(_ name: String, flags: Int32, subject: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(name, &db, flags, nil) == SQLITE_OK, let db else {
            defer { sqlite3_close(db) }
            throw SQLiteError(errorDescription: "\(subject): " + String(cString: sqlite3_errmsg(db)))
        }
        handle = db
        self.subject = subject
    }

    /// Opens or creates the database at `url`; nil opens an empty in-memory database.
    package convenience init(_ url: URL?, subject: String) throws {
        try self.init(url?.path ?? ":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, subject: subject)
    }

    /// Opens a database of another program. Never writes to the database or its folder, and creates no file.
    package static func reading(_ url: URL, subject: String) throws -> SQLiteConnection {
        func open(_ parameters: String) throws -> SQLiteConnection {
            let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["?", "#"])) ?? url.path
            let database = try SQLiteConnection("file:\(path)?mode=ro&\(parameters)", flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, subject: subject)
            // SQLite reads the file with the first statement.
            try database.run("SELECT 1 FROM sqlite_master LIMIT 1")
            return database
        }
        do {
            // Without `readonly_shm`, SQLite creates a missing `-shm` file even for a read-only connection.
            return try open("readonly_shm=1")
        } catch {
            // The last program that closes a WAL database removes `-wal` and `-shm`, and SQLite can't open the rest
            // read-only. Without a log the database file is complete; `immutable` reads that file alone.
            let log = try? FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.size] as? NSNumber
            guard (log?.intValue ?? 0) == 0 else { throw error }
            return try open("immutable=1")
        }
    }

    deinit { sqlite3_close(handle) }

    package var error: SQLiteError { SQLiteError(errorDescription: "\(subject): " + String(cString: sqlite3_errmsg(handle))) }

    /// Runs one statement. `row` returns false to stop.
    package func run(_ sql: String, _ values: [String?] = [], row: (OpaquePointer) -> Bool = { _ in true }) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            let result = sqlite3_bind_text(stmt, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard result == SQLITE_OK else { throw error }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return
            case SQLITE_ROW: if !row(stmt) { return }
            default: throw error
            }
        }
    }

    package static func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    package static func integer(_ statement: OpaquePointer, _ index: Int32) -> Int? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, index))
    }

    package static func date(_ statement: OpaquePointer, _ index: Int32) -> Date? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
    }
}
