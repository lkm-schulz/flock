import Foundation

/// A single writer owns each URL. A missing or corrupt snapshot can fall back to the previous
/// snapshot, but an older reader must never roll back a newer schema.
public struct RecoveryFile<Value: Codable & Sendable>: Sendable {
    private let url: URL
    private let previous: URL

    private let version: Int

    public init(url: URL, version: Int = 1) {
        self.version = version
        self.url = url
        previous = url.deletingPathExtension().appendingPathExtension("previous").appendingPathExtension(url.pathExtension)
    }

    public func load() throws -> Value? {
        try snapshot()?.value
    }

    public func save(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Envelope(version: version, value: value))
        let current = try snapshot()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if let current, current.source == url {
            guard data != current.data else { return }
            try current.data.write(to: previous, options: .atomic)
        }
        try data.write(to: url, options: .atomic)
    }

    private typealias Snapshot = (source: URL, data: Data, value: Value)

    private func snapshot() throws -> Snapshot? {
        do {
            if let current = try read(url) { return current }
        } catch let error as DecodingError {
            guard let backup = try read(previous) else { throw error }
            return backup
        }
        return try read(previous)
    }

    private func read(_ source: URL) throws -> Snapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: source)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        // Check the version before decoding the payload, which could otherwise trigger backup recovery.
        let decoder = JSONDecoder()
        let found = try decoder.decode(Header.self, from: data).version
        guard found >= 1, found <= version else { throw UnsupportedVersion(number: found) }
        let envelope = try decoder.decode(Envelope.self, from: data)
        return (source, data, envelope.value)
    }

    private struct Header: Decodable {
        let version: Int
    }

    private struct Envelope: Codable {
        let version: Int
        let value: Value
    }

    private struct UnsupportedVersion: LocalizedError {
        let number: Int
        var errorDescription: String? { "Recovery file: unsupported version \(number)" }
    }
}
