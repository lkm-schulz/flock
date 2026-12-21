import FileStoreKit
import Foundation

package struct FlockShortcutFile: Codable, Hashable, Sendable {
    package typealias Bindings = [String: [String]]
    package var window: Bindings = [:]
    package var bindings: Bindings = [:]
    package var agents: [String: Bindings] = [:]

    package init() {}

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        window = try container.decodeIfPresent(Bindings.self, forKey: .window) ?? [:]
        bindings = try container.decodeIfPresent(Bindings.self, forKey: .bindings) ?? [:]
        agents = try container.decodeIfPresent([String: Bindings].self, forKey: .agents) ?? [:]
    }

    private static let scrolling: Bindings = [
        ChatKeyAction.lineDown.rawValue: ["ctrl+j"],
        ChatKeyAction.lineUp.rawValue: ["ctrl+k"],
        ChatKeyAction.halfPageDown.rawValue: ["ctrl+shift+j"],
        ChatKeyAction.halfPageUp.rawValue: ["ctrl+shift+k"],
    ]

    package var chat: ChatKeymap {
        ChatKeymap(file: ChatKeymapFile(bindings: Self.scrolling.merging(bindings) { _, edited in edited }))
    }

    package mutating func setAgent(_ kind: String, action: String, keys: [String]?) {
        agents[kind, default: [:]][action] = keys
        if agents[kind]?.isEmpty == true { agents[kind] = nil }
    }
}

package struct FlockShortcutStore: Sendable {
    private let file: JSONFileStore<FlockShortcutFile>
    package var url: URL { file.url }

    package init(directory: URL) {
        file = JSONFileStore(url: directory.appending(path: "shortcuts.json"), defaultValue: FlockShortcutFile())
    }

    package func prepare() throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: url.path) else { return }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let previous = url.deletingLastPathComponent().appending(path: "chat-keys.json")
        // Copy the contents once, including any bindings the current build doesn't recognize.
        let data: Data
        if files.fileExists(atPath: previous.path) {
            data = try Data(contentsOf: previous)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            data = try encoder.encode(FlockShortcutFile())
        }
        try data.write(to: url, options: .withoutOverwriting)
    }

    package func states() -> AsyncStream<(file: FlockShortcutFile, error: String?)> {
        file.states { ($0.value, $0.error.map(Self.message)) }
    }

    package func update(_ change: @Sendable (inout FlockShortcutFile) -> Void) async throws {
        do {
            try await file.update { stored in
                var result = stored ?? FlockShortcutFile()
                change(&result)
                return result
            }
        } catch {
            throw KeymapError.io(path: url.path, reason: Self.message(error))
        }
    }

    private static func message(_ error: FileStoreError) -> String {
        switch error {
        case let .io(path, reason): "Couldn’t access \(path): \(reason)"
        case let .unreadable(path, reason, _): "Couldn’t read \(path): \(reason)"
        }
    }
}
