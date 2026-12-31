import AgentKit
import Foundation
import SwiftUI

struct WorkspaceDiffSheet: View {
    let directory: String
    @Environment(\.dismiss) private var dismiss
    @State private var result: Result<String, Error>?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Workspace Changes").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            switch result {
            case .none: InlineProgress("Loading changes…")
            case .failure(let error):
                ContentUnavailableView("Couldn't load changes", systemImage: "exclamationmark.triangle",
                                       description: Text(error.localizedDescription))
            case .success(let text) where text.isEmpty:
                ContentUnavailableView("No changes", systemImage: "checkmark.circle")
            case .success(let text):
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        let lines = WorkspaceDiff.lines(text)
                        ForEach(Array(stride(from: 0, to: lines.count, by: DiffView.maximumLines)), id: \.self) { start in
                            DiffView(lines: Array(lines[start...].prefix(DiffView.maximumLines)))
                        }
                    }
                }
            }
        }
        .padding()
        .presentationSizing(.page)
        .task(id: directory) {
            result = await Task.detached { Result { try WorkspaceDiff.read(in: directory) } }.value
        }
    }
}

enum WorkspaceDiff {
    static func lines(_ text: String) -> [DiffLine] {
        text.split(separator: "\n").map { line in
            switch line.first {
            case "+" where !line.hasPrefix("+++ "): DiffLine(kind: .inserted, text: String(line.dropFirst()))
            case "-" where !line.hasPrefix("--- "): DiffLine(kind: .deleted, text: String(line.dropFirst()))
            default: DiffLine(kind: .context, text: String(line))
            }
        }
    }

    static func read(in directory: String) throws -> String {
        // Bound the preview even when a generated file contributes an enormous single line.
        let limit = 1024 * 1024
        func git(_ arguments: [String], allowingFailure: Bool = false) throws -> String {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/git")
            process.arguments = ["-C", directory, "--no-optional-locks"] + arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let reader = output.fileHandleForReading
            var data = Data()
            while data.count <= limit, let chunk = try reader.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
                data.append(chunk)
            }
            try reader.close()
            process.waitUntilExit()
            let text = String(decoding: data.prefix(limit), as: UTF8.self)
            if data.count > limit { return text + "\nPreview truncated at 1 MB\n" }
            guard process.terminationStatus == 0 else {
                if allowingFailure { return "" }
                throw AgentError.rejected(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return text
        }
        let flags = ["diff", "--no-ext-diff", "--no-textconv", "--no-color"]
        let head = try git(["rev-parse", "--verify", "--quiet", "HEAD"], allowingFailure: true)
        let changes = try git(flags + (head.isEmpty ? ["--cached"] : ["HEAD"]) + ["--"])
        let unstaged = head.isEmpty ? try git(flags + ["--"]) : ""
        let other = try git(["ls-files", "--others", "--exclude-standard", "--full-name", ":/"])
        return changes + unstaged + (other.isEmpty ? "" : "Untracked files\n" + other)
    }
}
