import AgentKit
import Foundation
import ShellKit
import SwiftUI

/// One section per registered integration: the components it needs installed (`IntegrationSetup`), the changes the app
/// makes itself, and its install script with a dry run first.
struct IntegrationsSettings: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        Form {
            ForEach(services.agents.kinds, id: \.self) { kind in
                if let integration = services.agents.integration(for: kind) {
                    IntegrationSection(integration: integration, channel: services.channel)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct IntegrationSection: View {
    let integration: any AgentIntegration
    let channel: AppChannel
    @State private var setup: IntegrationSetup?
    @State private var running = false
    @State private var dryRun: ProcessOutput?
    @State private var result: String?

    var body: some View {
        Section {
            ForEach(setup?.components ?? []) { component in
                LabeledContent(component.title) {
                    switch component.state {
                    case .installed:
                        Label("Installed", systemImage: "checkmark.circle").foregroundStyle(.green)
                    case .missing:
                        Label("Not Installed", systemImage: "circle.dashed").foregroundStyle(.secondary)
                    case let .broken(path, reason):
                        Label("Broken", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help(path.map { "\($0): \(reason)" } ?? reason)
                    }
                }
                if case let .broken(_, reason) = component.state {
                    Text(reason).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            if let problem = setup?.problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }
            if let notice = setup?.notice {
                Label(notice, systemImage: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
            }
            if let actions = setup?.actions, !actions.isEmpty {
                HStack {
                    ForEach(actions) { action in
                        Button(action.title) { Task { await perform(action) } }.disabled(running || channel == .dev)
                    }
                    if running, setup?.installer == nil { ProgressView().controlSize(.small) }
                }
                if channel == .dev {
                    Text("Development builds don’t change \(integration.displayName) config; every \(integration.displayName) session reads it. Make the change from the release build.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if setup?.installer == nil, let result {
                Text(result).font(.callout).textSelection(.enabled)
            }
        } header: {
            Text(integration.displayName)
        } footer: {
            if let summary = setup?.summary {
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { await refresh() }
        if let installer = setup?.installer {
            Section {
                HStack {
                    Button(installer.title) { Task { await preview(installer) } }
                        .disabled(running || channel == .dev)
                    Button("Refresh Status") { Task { await refresh() } }
                    if running { ProgressView().controlSize(.small) }
                }
                if let result {
                    Text(result).font(.callout).textSelection(.enabled)
                }
            } footer: {
                Group {
                    if channel == .dev {
                        Text("Development builds don’t run installers. The installed files would point at this build, and every \(integration.displayName) session uses them; install from the release build.")
                    } else {
                        Text("Shows what the install script changes before it changes anything.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .sheet(item: $dryRun) { output in
                DryRunSheet(title: installer.confirmation, output: output) {
                    dryRun = nil
                    Task { await install(installer) }
                } cancel: {
                    dryRun = nil
                }
            }
        }
    }

    private func refresh() async {
        setup = await integration.setup()
    }

    private func perform(_ action: IntegrationSetup.Action) async {
        running = true
        defer { running = false }
        do {
            result = try await action.perform()
        } catch {
            result = "\(action.title) failed: \(error.localizedDescription)"
        }
        await refresh()
    }

    private func preview(_ installer: IntegrationSetup.Installer) async {
        result = nil
        guard let script = installer.script else {
            result = "Install script not found. Looked in:\n" + installer.candidates.map(\.path).joined(separator: "\n")
            return
        }
        running = true
        defer { running = false }
        do {
            let output = try await ProcessRunner.run("/bin/bash", [script.path, "--dry-run"])
            if output.status == 0 {
                dryRun = output
            } else {
                result = "Dry run failed (exit \(output.status)):\n\(output.output)"
            }
        } catch {
            result = "Cannot run \(script.path): \(error.localizedDescription)"
        }
    }

    private func install(_ installer: IntegrationSetup.Installer) async {
        guard let script = installer.script else { return }
        running = true
        defer { running = false }
        do {
            let output = try await ProcessRunner.run("/bin/bash", [script.path])
            result = output.status == 0
                ? installer.completion
                : "Install failed (exit \(output.status)):\n\(output.output)"
        } catch {
            result = "Cannot run \(script.path): \(error.localizedDescription)"
        }
        await refresh()
    }
}

private struct DryRunSheet: View {
    let title: String
    let output: ProcessOutput
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text("The install script reports these changes:").foregroundStyle(.secondary)
            ScrollView {
                Text(output.output.isEmpty ? "(no output)" : output.output)
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(.background.secondary, in: .rect(cornerRadius: 8))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Install", action: confirm).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 400)
    }
}

extension ProcessOutput: Identifiable {
    var id: String { "\(status)\(output)" }
}
