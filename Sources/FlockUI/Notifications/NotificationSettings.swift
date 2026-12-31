import AppKit
import NotifyKit
import SwiftUI

/// Settings › Notifications: system notifications and the sound for agent alerts.
struct NotificationSettings: View {
    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.alertNotifications) private var notifications = true
    @AppStorage(PreferenceKey.alertSound) private var sound = true
    @AppStorage(PreferenceKey.alertSoundName) private var soundName = ""
    @AppStorage(PreferenceKey.alertFinished) private var finished = true
    @AppStorage(PreferenceKey.alertNeedsAttention) private var needsAttention = true
    @AppStorage(PreferenceKey.alertOnlyWhenHidden) private var onlyWhenHidden = true

    private var nativeSessions: Bool { services.makeSessionWindow != nil }

    var body: some View {
        if let alerts = services.alerts {
            form(alerts)
        } else {
            ContentUnavailableView("Notifications Unavailable", systemImage: "bell.slash")
        }
    }

    private func form(_ alerts: AgentAlertCenter) -> some View {
        Form {
            Section {
                Toggle("Show notifications", isOn: $notifications)
                permissionRow(alerts.permission)
                Toggle("Play sound", isOn: $sound).disabled(!notifications)
                LabeledContent("Sound") {
                    HStack {
                        Picker("Sound", selection: $soundName) {
                            if nativeSessions {
                                Text("System").tag("")
                            } else {
                                Text("Herdr Sound (\(name(of: alerts.herdrSound(for: .finished))))").tag("")
                            }
                            Divider()
                            ForEach(alerts.sounds, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        Button("Play", systemImage: "play.fill") { alerts.previewSound() }.labelStyle(.iconOnly)
                    }
                }
                .disabled(!notifications || !sound)
                if !nativeSessions, soundName.isEmpty, let file = alerts.unbundledHerdrSound(for: .finished) {
                    Label("\(file) from config.toml isn’t one of the bundled sounds, so the system alert plays.", systemImage: "speaker.slash")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Alerts")
            } footer: {
                Text("Focus and notification settings for Flock control when sounds play.\(nativeSessions ? "" : " " + ownershipNote(alerts.ownership))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Agent finished", isOn: $finished)
                Toggle("Agent needs input", isOn: $needsAttention)
                Toggle("Only when the pane isn’t visible", isOn: $onlyWhenHidden)
            } header: {
                Text("Events")
            } footer: {
                Text("A pane counts as visible while a split of the frontmost Flock window shows it.\(nativeSessions ? "" : " Set the alert delay with delay_seconds in config.toml.")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: notifications) { alerts.settingsChanged() }
        .onChange(of: sound) { alerts.settingsChanged() }
        .task { await alerts.refreshPermission() }
    }

    @ViewBuilder
    private func permissionRow(_ permission: NotificationPermission) -> some View {
        switch permission {
        case .allowed, .notDetermined:
            EmptyView()
        case .denied:
            LabeledContent {
                Button("Open System Settings…") {
                    let id = Bundle.main.bundleIdentifier ?? ""
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } label: {
                Label("Notifications are turned off for Flock in System Settings.", systemImage: "bell.slash")
                    .foregroundStyle(.orange)
            }
        case let .unavailable(reason):
            Label(reason, systemImage: "bell.slash").foregroundStyle(.secondary)
        }
    }

    private func name(of sound: AlertSound) -> String {
        switch sound {
        case let .bundled(name): name
        case .system: "System Alert"
        }
    }

    private func ownershipNote(_ ownership: NotificationOwnership) -> String {
        switch ownership {
        case .claimed: "Terminal Herdr stays quiet while Flock runs."
        case .unsupported: "This Herdr version can’t hand its notifications to Flock, so terminal Herdr notifies too."
        case .idle, .unavailable: "While Flock presents alerts, terminal Herdr stays quiet; it notifies again when Flock quits."
        }
    }
}
