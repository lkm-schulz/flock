import FlockKit
import SwiftUI

struct SessionMCPSettings: View {
    let session: Catalog.Session
    @State private var servers: [SessionMCPServer] = []
    @State private var query = ""
    @State private var error: String?
    @State private var loading = true
    @State private var refresh = UUID()

    var body: some View {
        Section {
            if session.archived == true || session.status == "disconnected" {
                Text("Reconnect to check session tools.").foregroundStyle(.secondary)
            } else {
                HStack {
                    TextField("Search servers, tools, and parameters", text: $query)
                    if loading { ProgressView().controlSize(.small) }
                    Button("Refresh session") { refresh = UUID() }.disabled(loading)
                }
                .task(id: refresh) { await reload() }
                if let error {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                } else if !loading {
                    inventory
                }
            }
        } header: {
            Text("Session · \(session.name)")
        } footer: {
            Text("The provider may report cached tools for disconnected servers.")
        }
        .id([session.id, session.sessionID ?? ""])
    }

    private func reload() async {
        loading = true
        error = nil
        servers = []
        do {
            let result = try await FlockClient().perform(.action(session: session.id, action: .mcpStatus))
            guard !Task.isCancelled else { return }
            if let inventory = result.sessionMCP {
                servers = inventory
            } else {
                error = "Couldn't load session tools: missing server inventory"
            }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "Couldn't load session tools: \(error.localizedDescription)"
        }
        loading = false
    }

    @ViewBuilder
    private var inventory: some View {
        let matches = servers.compactMap { $0.filtered(by: query) }
        if matches.isEmpty {
            Text(servers.isEmpty ? "No servers reported" : "No matching tools").foregroundStyle(.secondary)
        }
        ForEach(Array(matches.enumerated()), id: \.offset) { _, server in
            DisclosureGroup {
                if server.tools.isEmpty { Text("No tools reported").foregroundStyle(.secondary) }
                ForEach(Array(server.tools.enumerated()), id: \.offset) { _, tool in
                    VStack(alignment: .leading) {
                        Text(tool.name).font(.body.monospaced())
                        if let description = tool.description { Text(description).foregroundStyle(.secondary) }
                        if !tool.parameters.isEmpty {
                            Text(tool.parameters.joined(separator: ", ")).font(.caption)
                        }
                    }.textSelection(.enabled)
                }
            } label: {
                LabeledContent(server.name, value: "\(server.status) · \(server.tools.count) tools")
            }
        }
    }
}
