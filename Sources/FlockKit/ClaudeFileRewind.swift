import AgentKit
import Darwin
import Foundation
import HerdrKit

/// Claude accepts a prompt ID, never a list of approved files. Bind the preview to the
/// prompt and file versions and compare another dry run immediately before restoring.
struct ClaudeFileRewind {
    let prompt: String
    let lastSeen: String
    let preview: FileRewindPreview
    private let versions: [Version?]

    init(prompt: String, lastSeen: String, reply: JSONValue) throws {
        try Self.validate(reply)
        guard let paths = reply["filesChanged"]?.arrayValue else {
            throw RuntimeError("Claude Code did not list the files to restore.")
        }
        let files = try paths.map { value in
            guard let path = value.stringValue, path.hasPrefix("/"), !path.utf8.contains(0) else {
                throw RuntimeError("Claude Code returned an invalid checkpoint path.")
            }
            return path
        }.sorted()
        self.prompt = prompt
        self.lastSeen = lastSeen
        preview = FileRewindPreview(files: files, insertions: reply["insertions"]?.intValue,
                                    deletions: reply["deletions"]?.intValue)
        versions = try files.map(Version.init)
    }

    static func validate(_ reply: JSONValue) throws {
        guard reply["canRewind"]?.boolValue == true else {
            throw RuntimeError(reply["error"]?.stringValue ?? "Claude Code could not restore this checkpoint.")
        }
        if let skipped = reply["skippedLinks"], skipped.intValue != 0 {
            throw RuntimeError("Claude Code skipped linked files.")
        }
    }

    func matches(_ other: Self) -> Bool {
        prompt == other.prompt && lastSeen == other.lastSeen && !preview.files.isEmpty
            && preview.files == other.preview.files && preview.insertions == other.preview.insertions
            && preview.deletions == other.preview.deletions && versions == other.versions
    }

    private struct Version: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: time_t
        let nanoseconds: Int

        init?(_ path: String) throws {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw RuntimeError("\(path): \(String(cString: strerror(errno)))")
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw RuntimeError("\(path): Cannot restore linked or nonregular files.")
            }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }
}
