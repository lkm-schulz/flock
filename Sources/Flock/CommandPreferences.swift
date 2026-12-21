import FlockKit
import SwiftUI

struct CommandPreferences: View {
    let writable: Bool

    @Environment(\.scenePhase) private var phase
    @State private var status: CommandInstallation.Status?
    @State private var running = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section("Command Line") {
                LabeledContent("~/.local/bin/flock") {
                    switch status {
                    case .installed:
                        Label("Installed", systemImage: "checkmark.circle").foregroundStyle(.green)
                    case .available:
                        Text("Not installed").foregroundStyle(.secondary)
                    case .conflict:
                        Label("Name in use", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    case .unavailable:
                        Text("Unavailable").foregroundStyle(.secondary)
                    case nil:
                        ProgressView().controlSize(.small)
                    }
                }
                switch status {
                case .available, .installed:
                    let installed = status == .installed
                    Button(installed ? "Uninstall flock command" : "Install flock command") {
                        update(install: !installed)
                    }
                    .disabled(running)
                    Text("Run “flock .” in a terminal to open New Session in the current directory. Add ~/.local/bin to your shell’s PATH if needed.")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                case let .conflict(path):
                    Text("Another command or file already uses this name at \(path).").textSelection(.enabled)
                    Button("Check Again") { update() }.disabled(running)
                case .unavailable:
                    Text("Open the installed Flock app to manage the command.").foregroundStyle(.secondary)
                case nil:
                    EmptyView()
                }
                if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .onAppear { update() }
        .onChange(of: phase) { _, value in if value == .active { update() } }
    }

    private func update(install: Bool? = nil) {
        guard !running else { return }
        guard writable else {
            status = .unavailable
            return
        }
        running = true
        problem = nil
        Task {
            let command = CommandInstallation()
            do {
                if let install {
                    try await Task.detached {
                        if install { try command.install() } else { try command.uninstall() }
                    }.value
                }
            } catch {
                let action = install == true ? "install" : "uninstall"
                problem = "Couldn't \(action) flock: \(error.localizedDescription)"
            }
            status = await Task.detached { command.status() }.value
            running = false
        }
    }
}
