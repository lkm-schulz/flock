import FlockKit
import HerdrViewUI
import SwiftUI

/// Skills, hooks, and agent definitions found on disk.
struct ExtensionSettings: View {
    let provider: Provider
    let directory: String
    let revision: Int
    /// The chat the settings were opened from.
    let session: Catalog.Session?
    @State private var sources: [ExtensionSource]?

    var body: some View {
        Form {
            if let sources {
                ForEach(ExtensionSource.Kind.allCases, id: \.self) { kind in
                    let found = sources.filter { $0.kind == kind }
                    Section(kind.rawValue) {
                        if found.isEmpty { Text("None").foregroundStyle(.secondary) }
                        ForEach(found, id: \.url) { row($0) }
                    }
                }
            }
            if provider == .codex, let session {
                SessionCommands(session: session, commands: ["/skills", "/hooks"])
            }
        }
        .formStyle(.grouped)
        .task(id: revision) {
            let result = await ExtensionSource.load(provider: provider, directory: directory)
            if !Task.isCancelled { sources = result }
        }
    }

    private func row(_ source: ExtensionSource) -> some View {
        DisclosureGroup {
            ForEach(source.names, id: \.self) { Text($0).textSelection(.enabled) }
        } label: {
            LabeledContent {
                Text(source.names.count, format: .number)
                FileMenu(url: source.url, editable: false)
            } label: {
                Text(source.scope == "User" ? "All projects" : source.scope == "Local" ? "This project, only for you" : "This project")
                if let error = source.error {
                    Text("Couldn’t read: \(error)").foregroundStyle(.orange)
                } else {
                    Text(abbreviated(source.url))
                }
            }
        }
    }
}

private struct SessionCommands: View {
    let session: Catalog.Session
    let commands: [String]
    @State private var result: String?
    @State private var busy = false
    @Environment(AppServices.self) private var services

    var body: some View {
        Section {
            ForEach(commands, id: \.self) { command in
                LabeledContent(command) {
                    Button("Run") {
                        Task {
                            result = nil
                            await services.signIn?.attempt {
                                busy = true
                                defer { busy = false }
                                _ = try await FlockClient().perform(.submit(session: session.id, prompt: .init(text: command)))
                                result = "Results are in \(session.name)."
                            } failed: { result = "Couldn’t run \(command): \($0.localizedDescription)" }
                        }
                    }.disabled(busy || session.archived == true || session.status == "disconnected")
                }
            }
        } header: {
            Text("Run in \(session.name)")
        } footer: {
            if let result { Text(result) }
        }
    }
}
