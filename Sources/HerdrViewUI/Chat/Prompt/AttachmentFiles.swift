import Darwin
import Foundation

/// Only Flock-created images are eligible for removal. A copied, replaced, or linked file is not owned.
struct AttachmentFiles: Sendable {
    let directory: URL
    private let attribute = "dev.flock.attachment"

    struct Marker: Codable, Hashable, Sendable {
        let name: String
        let inode: UInt64
        var abandonedAt: Date?
        var submitted = false
        var inDraft = false
    }

    struct Image: Hashable, Sendable {
        let marker: Marker
        let bytes: Int64
        let modified: Date
        var name: String { marker.name }
    }

    func ensureDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func save(_ data: Data) throws -> URL {
        let url = try ensureDirectory().appending(component: UUID().uuidString + ".png")
        try data.write(to: url, options: .withoutOverwriting)
        do {
            guard let info = try inspect(url) else { throw CocoaError(.fileWriteUnknown) }
            try write(Marker(name: url.lastPathComponent, inode: info.st_ino, abandonedAt: Date()), to: url)
        } catch {
            unlink(url.path)
            throw error
        }
        return url
    }

    private func write(_ marker: Marker, to url: URL) throws {
        let data = try JSONEncoder().encode(marker)
        try data.withUnsafeBytes { bytes in
            guard setxattr(url.path, attribute, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private func inspect(_ url: URL) throws -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        return info
    }

    private func owned(_ url: URL) throws -> Image? {
        guard url.pathExtension == "png", UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
              let info = try inspect(url) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = getxattr(url.path, attribute, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        if count < 0 {
            if errno == ENOATTR || errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let marker = try JSONDecoder().decode(Marker.self, from: Data(bytes.prefix(count)))
        guard marker.name == url.lastPathComponent, marker.inode == info.st_ino else { return nil }
        return Image(marker: marker, bytes: info.st_size,
                     modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))
    }

    @concurrent func earlierBytes(in folder: URL?) async throws -> Int64 {
        guard let folder else { return 0 }
        let urls: [URL]
        do { urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return 0 }
        var bytes: Int64 = 0
        for url in urls where url.pathExtension == "png" && url.lastPathComponent.hasPrefix("pasted-") {
            bytes += try inspect(url)?.st_size ?? 0
        }
        return bytes
    }

    @concurrent func images() async throws -> [Image] {
        let urls: [URL]
        do { urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        return try urls.compactMap { try owned($0) }
    }

    private struct ChangedFile: LocalizedError {
        var errorDescription: String? { "An attachment changed during cleanup. Refresh and try again." }
    }

    func remove(_ image: Image) throws {
        let url = directory.appending(component: image.name)
        guard try owned(url) == image else { throw ChangedFile() }
        // Never recursively remove a directory if another process replaces the file.
        if unlink(url.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    enum Usage { case draft, discarded, submitted }

    /// A recovered catalog can predate a send. Never infer abandonment from a missing chat reference.
    func mark(_ urls: Set<URL>, as usage: Usage, now: Date = Date()) throws {
        for file in urls where file.isFileURL {
            let url = file.resolvingSymlinksInPath()
            guard url.deletingLastPathComponent().path == directory.resolvingSymlinksInPath().path,
                  var marker = try owned(url)?.marker else { continue }
            marker.inDraft = usage == .draft
            marker.submitted = marker.submitted || usage == .submitted
            marker.abandonedAt = usage == .discarded && !marker.submitted ? now : nil
            try write(marker, to: url)
        }
    }
}
