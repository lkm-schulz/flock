import AgentKit
import FlockKit
import HerdrViewUI
import SwiftUI

struct AgentDiagnostics: View {
    let provider: Provider
    let writable: Bool
    /// Status of the chat the settings were opened from.
    let status: SessionStatus?
    @Binding var revision: Int
    @State private var setup: IntegrationSetup?
    @State private var version: AgentVersion?
    @State private var result: String?
    @State private var recovery: IntegrationSetup.Action?

    var body: some View {
        Form { sections }
            .formStyle(.grouped)
            .task(id: revision) {
                async let setup = FlockIntegration(provider: provider).setup()
                async let version = AgentVersion.load(provider)
                self.setup = await setup
                self.version = await version
            }
    }

    @ViewBuilder private var sections: some View {
        AccountSection(agent: provider.kind, plan: status?.planType, limits: limits, writable: writable) {
            if provider == .antigravity { Button("Show Usage") { showUsage() } }
        }
        Section("Command Line") {
            if let version = version?.number { LabeledContent("Version", value: version).textSelection(.enabled) }
            if let problem = version?.problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
            if let setup {
                ForEach(setup.components) { component in
                    switch component.state {
                    case .installed(let path): LabeledContent("Location", value: path).textSelection(.enabled)
                    case .missing: LabeledContent("Location") { Text("Not found").foregroundStyle(.orange) }
                    case .broken(_, let reason): Text(reason).foregroundStyle(.orange)
                    }
                }
                if let problem = setup.problem { Text(problem).foregroundStyle(.orange) }
                if let notice = setup.notice { Text(notice).foregroundStyle(.secondary) }
                if writable {
                    ForEach(setup.actions) { action in Button("\(action.title)…") { recovery = action } }
                }
                if let result { Text(result).foregroundStyle(.secondary).textSelection(.enabled) }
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
    }

    private var limits: [(title: String, used: String)] {
        (status?.rateLimits ?? []).compactMap { limit in
            guard let used = limit.usage.usedPercentage else { return nil }
            let window = limit.windowMinutes.map {
                Duration.seconds($0 * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide)) + " limit"
            }
            return (window ?? "Usage", (used / 100).formatted(.percent.precision(.fractionLength(0))) + " used")
        }
    }

    private func showUsage() {
        do { try AgentTerminal.open(provider, ["usage"], directory: URL.homeDirectory.path) }
        catch { result = error.localizedDescription }
    }
}
