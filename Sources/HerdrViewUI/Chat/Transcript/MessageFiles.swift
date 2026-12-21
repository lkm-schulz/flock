import Foundation
import SwiftUI

/// Opens the whole text of a message outside the chat; set by `ChatView`, which shows a failure in its error strip.
/// Nil hides the Open in Text Editor hover button and turns the More Lines buttons into plain labels.
struct OpenMessageAction {
    let open: @MainActor (_ text: String, _ name: String, _ fileExtension: String) -> Void

    /// Opens `text` as `<name> <time>.<fileExtension>`.
    @MainActor func callAsFunction(_ text: String, name: String, fileExtension: String) { open(text, name, fileExtension) }
}

extension EnvironmentValues {
    @Entry var openMessage: OpenMessageAction?
}

/// Read-only files of message text, opened in the default text editor for its search and everything else an editor
/// offers on text too long to read in the chat.
///
/// Contract:
/// - `write(_:name:fileExtension:in:now:)` writes `text` to `<directory>/<UUID>/<name> <time>.<fileExtension>` without
///   write permission, so editors show it locked; each call gets its own folder, so files opened in the same second
///   stay apart. Folders older than `retention` are removed first.
/// - `open(_:name:fileExtension:)` writes to `<temporary directory>/HerdrView Messages` and opens the file in the
///   default text editor (also a `.md` file, which would otherwise open in a Markdown viewer).
/// - Errors: the file could not be written, or no default text editor exists (`ExternalEditor`).
@MainActor
enum MessageFiles {
    /// Age after which a written file is removed; long enough for an editor window left open over a working day.
    static let retention: TimeInterval = 24 * 60 * 60

    static func open(_ text: String, name: String, fileExtension: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "HerdrView Messages")
        let file = try write(text, name: name, fileExtension: fileExtension, in: directory, now: Date())
        try await ExternalEditor.openInDefaultTextEditor(file)
    }

    static func write(_ text: String, name: String, fileExtension: String, in directory: URL, now: Date) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        for folder in (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? now
            if now.timeIntervalSince(created) > retention { try? manager.removeItem(at: folder) }
        }
        let folder = directory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        // Colons and slashes of a localized time are path separators in Finder or on disk.
        let time = now.formatted(date: .numeric, time: .standard)
            .replacingOccurrences(of: ":", with: ".").replacingOccurrences(of: "/", with: "-")
        let file = folder.appending(path: "\(name) \(time).\(fileExtension)")
        try Data(text.utf8).write(to: file)
        try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        return file
    }
}
