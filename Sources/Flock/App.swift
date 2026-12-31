import AgentKit
import ClaudeKit
import FlockKit
import HerdrKit
import HerdrViewUI
import KeymapKit
import ShellKit
import StatuslineKit
import SwiftUI
import TerminalKit
import ThemeKit

@main
struct FlockApp: App {
    private let sessionStore: SessionCatalogStore
    private let canManageIntegrations: Bool
    @State private var services: AppServices
    @AppStorage(LocalGeneration.Key.cleanup, store: LocalGeneration.preferences) private var cleanup = LocalGeneration.automatic
    @AppStorage(LocalGeneration.Key.tools, store: LocalGeneration.preferences) private var tools = LocalGeneration.automatic
    @NSApplicationDelegateAdaptor(FlockDelegate.self) private var delegate

    init() {
        BackgroundService.handleInstallerCommand()
        PerformanceRecording.start(directory: FlockPaths.directory)
        do { try ServiceUpgrade.recoverIfNeeded() }
        catch {
            NSAlert(error: error).runModal()
            exit(EXIT_FAILURE)
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        let sessionStore = SessionCatalogStore()
        self.sessionStore = sessionStore
        let windows = WindowStore { sessionStore.actionError = $0 }
        let directory = FlockPaths.directory
        let isolated = ProcessInfo.processInfo.environment["FLOCK_STATE_DIR"] != nil
            || ProcessInfo.processInfo.environment["FLOCK_SERVICE"] != nil
        let installation = FlockInstallation.current
        canManageIntegrations = !isolated && Bundle.main.bundleIdentifier == installation.appID && !installation.isDeveloperBuild
        if !isolated {
            IdleCompaction.initializeDuration(in: IdleCompaction.preferences)
            do {
                try PreferenceMigration.importHerdrView(
                    into: directory, from: URL.applicationSupportDirectory.appending(path: "HerdrView")
                )
            } catch {
                sessionStore.actionError = "Couldn't import HerdrView settings: \(error.localizedDescription)"
            }
        }
        // Register after migration so a saved preference still takes precedence in the shared shell.
        UserDefaults.standard.register(defaults: [
            PreferenceKey.herdrPrefixEnabled: false,
            PreferenceKey.expandRunningTurn: true,
            PreferenceKey.compactTerminalRows: true,
            PreferenceKey.alertSoundName: "Pearl",
        ])
        let alerts = isolated ? nil : AgentAlertCenter(
            notifier: SystemAgentNotifier(), claims: nil,
            replyPreview: { pane in
                try? await FlockClient().perform(.replyPreview(pane.rawValue)).replyPreview
            }
        )
        let providers = Provider.agents.map { FlockIntegration(provider: $0) }
        let services = AppServices(
            session: sessionStore, commands: FlockCommands(sessionStore: sessionStore), agents: AgentRegistry(providers),
            terminals: NativeTerminals(), themes: FileThemeStore(url: directory.appending(path: "theme.json"), defaultTheme: .flock),
            statuslines: FileStatuslineStore(url: directory.appending(path: "statusline.json")),
            markdown: TextKitMarkdownRenderer(), channel: .dev, alerts: alerts,
            installedBuilds: isolated || Bundle.main.bundleIdentifier == nil ? nil : BundleBuildSource(bundle: Bundle.main.bundleURL),
            runningBuild: Bundle.main.infoDictionary.flatMap(BuildVersion.init(info:)),
            drafts: FlockDrafts()
        )
        if !isolated || ProcessInfo.processInfo.environment["FLOCK_STATE_DIR"]?.isEmpty == false {
            services.configureAttachmentStorage(directory: FlockPaths.attachments, includeEarlier: !isolated) {
                let catalog = try await FlockClient().snapshot()
                return catalog.workspaces.flatMap(\.sessions).compactMap { session in
                    guard let images = session.attachmentIDs else { return nil }
                    return AttachmentStorage.Chat(
                        images: images, lastActivity: session.protectsAttachments ? nil : session.attachmentActivity
                    )
                }
            }
        }
        let signIn = SignInCenter.flock()
        services.signIn = signIn
        services.agentSettings = AgentSettingsPage.all(sessionStore: sessionStore, signIn: signIn, writable: canManageIntegrations)
        // Archiving removes a pane from the sidebar, but the draft belongs to its resumable session.
        services.draftPanes = {
            Dictionary(sessionStore.catalog.workspaces.filter(\.native).flatMap(\.sessions).map {
                (PaneID(rawValue: $0.id), TerminalID(rawValue: $0.id))
            }, uniquingKeysWith: { first, _ in first })
        }
        services.forkSession = { pane, target in
            guard let selected = try await sessionStore.execute(.fork(session: pane.rawValue, beforePrompt: target)) else {
                throw AgentError.unavailable("Missing forked session")
            }
            return PaneID(rawValue: selected)
        }
        services.startFreshSession = { pane in
            guard let selected = try await sessionStore.execute(.fresh(pane.rawValue)) else {
                throw AgentError.unavailable("Missing replacement session")
            }
            return PaneID(rawValue: selected)
        }
        let shortcuts = FlockShortcutStore(directory: directory)
        do {
            try shortcuts.prepare()
        } catch {
            sessionStore.actionError = "Couldn’t prepare shortcuts.json: \(error.localizedDescription)"
        }
        services.flockShortcuts = FlockShortcuts(
            store: shortcuts, agent: { FlockAgentShortcuts(kind: $0, overrides: $1, configPath: shortcuts.url.path) },
            importClaude: { try FlockAgentShortcuts.importClaude() }
        )
        services.selectAgentSettings = { [weak sessionStore] pane, command, status in
            guard let sessionStore, let session = sessionStore.catalog.session(pane.rawValue),
                  let provider = session.provider.flatMap(Provider.init), provider != .terminal,
                  let directory = session.directory,
                  sessionStore.agentSettings.select(provider, directory: directory, session: session.id,
                                                    status: status, command: command) else { return nil }
            return provider.settingsTab
        }
        services.makeSessionWindow = { FlockScene(sessionStore: sessionStore, signIn: signIn, windows: windows) }
        _services = State(initialValue: services)
        delegate.windows = windows
        if !isolated {
            NotificationCenter.default.addObserver(
                forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
            ) { _ in MainActor.assumeIsolated { AppRelaunch.finishRelaunch(services: services) } }
        }
    }

    var body: some Scene {
        WindowGroup(id: "main", for: UUID.self) { $token in
            RootView(token: token).environment(services)
                .onAppear { PerformanceRecording.firstWindowAppeared() }
                .onChange(of: cleanup, initial: true) {
                    services.cleanPrompt = cleanup == .off ? nil : ChatGeneration.clean
                }
                .onChange(of: tools, initial: true) {
                    services.summarizeNotes = tools == .off ? nil : ChatGeneration.summarize(notes:)
                }
        }
        .defaultSize(width: 1100, height: 800)
        .commands {
            ShellCommands(services: services)
            CommandGroup(after: .appInfo) {
                if Updates.available {
                    Button("Check for Updates…") { Updates.shared.check() }
                }
            }
        }
        Window("Settings", id: SettingsView.windowID) {
            SettingsView(
                sessionSettings: AnyView(SessionPreferences()),
                integrationSettings: AnyView(CommandPreferences(writable: canManageIntegrations))
            )
            .environment(services)
            // Without a toolbar item, hiding the sidebar toggle also shrinks the title bar.
            .toolbar { ToolbarSpacer(.flexible, placement: .primaryAction) }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 680, height: 560)
        MessageWindow(services: services)
    }
}

private struct SessionPreferences: View {
    @AppStorage(MenuActivity.visibilityKey, store: MenuActivity.preferences) private var showInMenuBar = true
    @AppStorage(MenuActivity.displayKey, store: MenuActivity.preferences) private var sessionDisplay: MenuActivity.Display = .activityOnly

    var body: some View {
        Section("Menu Bar") {
            Toggle("Show Flock in the menu bar", isOn: $showInMenuBar)
            Picker("Session display", selection: $sessionDisplay) {
                Text("Activity only").tag(MenuActivity.Display.activityOnly)
                Text("By workspace").tag(MenuActivity.Display.byWorkspace)
            }
            .disabled(!showInMenuBar)
        }
        .settingsGroup(.menuBar)
        GenerationSettings().settingsGroup(.generation)
        CompactionSettings().defaultAppStorage(IdleCompaction.preferences).settingsGroup(.compaction)
    }
}

private final class FlockDelegate: NSObject, NSApplicationDelegate {
    weak var windows: WindowStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if FlockInstallation.current.isDeveloperBuild {
            NSApp.dockTile.badgeLabel = "Dev"
        } else if Updates.available, Bundle.main.bundleURL.lastPathComponent == "Flock (Release).app" {
            NSApp.dockTile.badgeLabel = "Release"
        }
        Updates.shared.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Updates.shared.mayQuit() else { return .terminateCancel }
        windows?.prepareToQuit()
        return .terminateNow
    }

    func application(_ app: NSApplication, didDecodeRestorableState coder: NSCoder) {
        AppRelaunch.noteRestoredState()
    }
}

private struct NativeTerminals: TerminalFeedFactory {
    func open(pane: PaneID, control: Bool, size: TerminalSize?, allowsUnrestorableResize: Bool) async throws -> any TerminalFeed {
        throw TerminalError.unsupported("Flock terminals use herdr-core")
    }
}

private struct FlockDrafts: DraftStore {
    let url = FlockPaths.directory.appending(path: "drafts.json")

    private struct Payload: Codable, Sendable {
        var records: [DraftRecord]
        init(_ records: [DraftRecord]) { self.records = records }
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let legacy = try? value.decode([String: String].self) {
                records = legacy.map { DraftRecord(pane: PaneID(rawValue: $0.key), text: $0.value) }
            } else { records = try value.decode([DraftRecord].self) }
        }
        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            try value.encode(records)
        }
    }

    func load() throws(DraftStoreError) -> [DraftRecord] {
        do { return try RecoveryFile<Payload>(url: url, version: 2).load()?.records ?? [] }
        catch { throw .unreadable(path: url.path, reason: error.localizedDescription) }
    }

    func save(_ records: [DraftRecord]) throws(DraftStoreError) {
        do { try RecoveryFile<Payload>(url: url, version: 2).save(Payload(records)) }
        catch { throw .io(path: url.path, reason: error.localizedDescription) }
    }
}
