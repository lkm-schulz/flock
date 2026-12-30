import AppKit
import Foundation
import ShellKit

/// Edits a prompt draft in an external editor (`chat:externalEditor`).
///
/// Contract:
/// - `edits(of:)` writes the draft to a temporary file, opens the editor per `ExternalEditorPlan` and yields the file
///   text after each change. A waiting editor command (`code --wait`) yields once when it exits, then finishes; the
///   default text editor has no exit to wait for, so the stream follows saves until the consumer cancels it.
/// - Errors: the editor could not start, or the command exited with a nonzero status (message names the status and
///   the last line of standard error).
@MainActor
enum ExternalEditor {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func edits(of draft: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    let file = FileManager.default.temporaryDirectory
                        .appending(path: "claude-prompt-\(UUID().uuidString).md")
                    try Data(draft.utf8).write(to: file)
                    defer { try? FileManager.default.removeItem(at: file) }
                    switch ExternalEditorPlan(environment: ProcessInfo.processInfo.environment) {
                    case let .command(executable, arguments):
                        try await run(executable, arguments + [file.path])
                        continuation.yield(try String(contentsOf: file, encoding: .utf8))
                    case .defaultTextEditor:
                        do {
                            try await openInDefaultTextEditor(file)
                        } catch let failure as Failure {
                            // Only this path reads VISUAL and EDITOR, so only its message suggests them.
                            throw Failure(message: failure.message + " Set VISUAL or EDITOR to a GUI editor such as code.")
                        }
                        try await followSaves(of: file) { continuation.yield($0) }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func run(_ executable: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        let errors = Pipe()
        process.standardError = errors
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            process.terminate()
        }
        guard status == 0 else {
            let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let last = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            throw Failure(message: "\(executable) exited with status \(status). \(last)")
        }
    }

    static func openInDefaultTextEditor(_ file: URL) async throws {
        guard let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) else {
            throw Failure(message: "No default text editor found. Choose one in Finder: Get Info on a text file, Open With, Change All.")
        }
        _ = try await NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: .init())
    }

    /// Polls the modification date; editors that save atomically replace the file, which also changes the date.
    private static func followSaves(of file: URL, yield: (String) -> Void) async throws {
        var last = try modificationDate(of: file)
        while true {
            try await Task.sleep(for: .milliseconds(500))
            guard let date = try? modificationDate(of: file), date != last else { continue }
            last = date
            yield(try String(contentsOf: file, encoding: .utf8))
        }
    }

    private static func modificationDate(of file: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    }
}
