import Foundation

/// Failure of `FileFollower.newLines(_:)`: the file exists but cannot be read.
public enum FileFollowerError: Error, Sendable, Hashable {
    case io(path: String, reason: String)
}

/// Reads complete lines appended to a file since the previous call.
/// Not thread-safe; owned by one reader task.
public struct FileFollower: Sendable {
    private var offset: UInt64 = 0
    private var partial = Data()

    public init() {}

    /// Returns nil when the file does not exist; throws `FileFollowerError.io` with the cause when it exists and cannot be
    /// read. A trailing line without newline is held back until completed.
    /// A file shorter than the bytes already read was truncated or replaced: reading restarts at its first byte, so
    /// lines may repeat.
    public mutating func newLines(_ path: URL) throws(FileFollowerError) -> [Data]? {
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: path)
            defer { try? handle.close() }
            if try handle.seekToEnd() < offset {
                offset = 0
                partial = Data()
            }
            try handle.seek(toOffset: offset)
            data = try handle.readToEnd() ?? Data()
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            throw .io(path: path.path, reason: Self.cause(error))
        }
        guard !data.isEmpty else { return [] }
        offset += UInt64(data.count)
        partial.append(data)
        guard let lastNewline = partial.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let complete = partial[partial.startIndex..<lastNewline]
        partial = Data(partial[partial.index(after: lastNewline)...])
        return complete.split(separator: UInt8(ascii: "\n")).map { Data($0) }
    }

    /// The POSIX reason when Foundation wraps one ("Permission denied"), else the error description.
    private static func cause(_ error: any Error) -> String {
        if let posix = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(posix.code)))
        }
        return error.localizedDescription
    }
}
