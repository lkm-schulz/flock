import Foundation
@testable import HerdrViewUI
import Testing

@MainActor
struct MessageFilesTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "MessageFilesTests-\(UUID().uuidString)")

    @Test func writesTextReadOnlyUnderNameAndExtension() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try MessageFiles.write("whole text", name: "Message from You", fileExtension: "txt", in: directory, now: Date())
        #expect(try String(contentsOf: file, encoding: .utf8) == "whole text")
        #expect(file.lastPathComponent.hasPrefix("Message from You "))
        #expect(file.pathExtension == "txt")
        #expect(!file.lastPathComponent.contains(":") && !file.lastPathComponent.dropLast(4).contains("/"))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o444)
    }

    @Test func writesInTheSameSecondStayApart() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let first = try MessageFiles.write("first", name: "Message from Claude", fileExtension: "md", in: directory, now: now)
        let second = try MessageFiles.write("second", name: "Message from Claude", fileExtension: "md", in: directory, now: now)
        #expect(first != second)
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        #expect(try String(contentsOf: second, encoding: .utf8) == "second")
    }

    @Test func removesFilesOlderThanTheRetention() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try MessageFiles.write("old", name: "Message from You", fileExtension: "txt", in: directory, now: Date())
        let later = Date().addingTimeInterval(MessageFiles.retention + 60)
        let fresh = try MessageFiles.write("fresh", name: "Message from You", fileExtension: "txt", in: directory, now: later)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }
}
