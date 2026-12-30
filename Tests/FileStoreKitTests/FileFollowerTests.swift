import FileStoreKit
import Foundation
import Testing

struct FileFollowerTests {
    @Test func followerHoldsBackPartialLine() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "follower-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("a\nb".utf8).write(to: url)
        var follower = FileFollower()
        #expect(try follower.newLines(url) == [Data("a".utf8)])
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("c\n".utf8))
        try handle.close()
        #expect(try follower.newLines(url) == [Data("bc".utf8)])
    }

    @Test func followerRestartsAfterTruncation() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "follower-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("first line\nsecond line\n".utf8).write(to: url)
        var follower = FileFollower()
        #expect(try follower.newLines(url)?.count == 2)
        try Data("new\n".utf8).write(to: url)
        #expect(try follower.newLines(url) == [Data("new".utf8)])
    }

    @Test func followerNamesCauseOfUnreadableFile() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "follower-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        var follower = FileFollower()
        #expect(try follower.newLines(url) == nil)
        try Data("x\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        #expect {
            try follower.newLines(url)
        } throws: { error in
            guard case let .io(path, reason) = error as? FileFollowerError else { return false }
            return path == url.path && reason == "Permission denied"
        }
    }
}
