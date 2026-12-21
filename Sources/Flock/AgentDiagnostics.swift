import AgentKit
import FlockKit
import SwiftUI

struct AgentDiagnostics: View {
    let provider: Provider
    let writable: Bool
    let status: SessionStatus?
    @State private var setup: IntegrationSetup?
    @State private var version: String?
    @State private var identity: String?
    @State private var result: String?
    @State private var refreshing = true
    @State private var revision = 0
    @State private var signOut = false
    @State private var recovery: IntegrationSetup.Action?

    private var home: String { URL.homeDirectory.path }

    var body: some View {
        Section("Account") {
            if let identity { Text(identity).textSelection(.enabled) }
            if let plan = status?.planType { LabeledContent("Session plan", value: plan) }
            if let status {
                ForEach(status.rateLimits.indices, id: \.self) { index in
                    let limit = status.rateLimits[index]
                    if let used = limit.usage.usedPercentage {
                        LabeledContent(limit.windowMinutes.map { "\($0) min used" } ?? "Usage",
                                       value: (used / 100).formatted(.percent.precision(.fractionLength(0))))
                    }
                }
            }
            HStack {
                if provider == .antigravity {
                    Button("Show usage") { launch(["usage"]) }
                }
                if writable {
                    Button("Sign in…") {
                        switch provider {
                        case .claude: launch(["auth", "login"])
                        case .codex: launch(["login"])
                        case .antigravity: launch(["acp", "--login"])
                        case .terminal: break
                        }
                    }
                    if provider != .antigravity { Button("Sign out…") { signOut = true } }
                }
            }
        }
        .confirmationDialog("Sign out of \(provider.name) for all workspaces?", isPresented: $signOut) {
            Button("Sign out", role: .destructive) { launch(provider == .claude ? ["auth", "logout"] : ["logout"]) }
        }
        Section("Diagnostics") {
            if let setup {
                ForEach(setup.components) { component in
                    switch component.state {
                    case .installed(let path): LabeledContent(component.title, value: path).textSelection(.enabled)
                    case .missing: Text("Executable not found").foregroundStyle(.orange)
                    case .broken(_, let reason): Text(reason).foregroundStyle(.orange)
                    }
                }
                if let version { LabeledContent("Version", value: version) }
                if let problem = setup.problem { Text(problem).foregroundStyle(.orange) }
                if let notice = setup.notice { Text(notice) }
                if writable {
                    ForEach(setup.actions) { action in Button(action.title) { recovery = action } }
                }
            }
            if let result { Text(result).textSelection(.enabled) }
            HStack {
                Button("Refresh") { revision += 1 }.disabled(refreshing)
                if refreshing { ProgressView().controlSize(.small) }
            }
        }
        .confirmationDialog("Interrupt running sessions?", isPresented: Binding(
            get: { recovery != nil }, set: { if !$0 { recovery = nil } }
        ), presenting: recovery) { action in
            Button(action.title, role: .destructive) {
                Task {
                    do { result = try await action.perform() }
                    catch { result = error.localizedDescription }
                    revision += 1
                }
            }
        }
        .task(id: revision) {
            refreshing = true
            defer { refreshing = false }
            setup = await FlockIntegration(provider: provider).setup()
            do {
                let data = try await AgentCLI.run(provider, ["--version"], directory: home)
                version = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init)
                if provider == .claude || provider == .codex { identity = try await AgentCLI.identity(provider) }
            } catch { identity = "Couldn't verify account: \(error.localizedDescription)" }
        }
    }

    private func launch(_ arguments: [String]) {
        do {
            try AgentTerminal.open(provider, arguments, directory: home)
            result = "Refresh after the command finishes."
        } catch { result = error.localizedDescription }
    }
}
