import AgentKit
import AntigravityKit
import AppKit
import ClaudeKit
import CodexKit
import HerdrKit
import HerdrViewUI
import KeymapKit
import NotifyKit
import os
import PerfKit
import ShellKit
import StatuslineKit
import SwiftUI
import TerminalKit
import ThemeKit

/// Composition root: the only place that picks concrete implementations.
@main
struct HerdrViewApp: App {
    @State private var services: AppServices
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Agent live checks keep dev-build windows out of sight with `HERDR_VIEW_OFFSCREEN=1`; nil otherwise.
    private let offscreen: OffscreenWindows? = OffscreenPlacement.isRequested(
        channel: Self.channel, environment: ProcessInfo.processInfo.environment
    ) ? OffscreenWindows() : nil

    init() {
        let services = Self.makeServices()
        _services = State(initialValue: services)
        // Started as a bare SwiftPM executable (no bundle), the process would otherwise get no Dock icon or key windows.
        NSApplication.shared.setActivationPolicy(.regular)
        AppIconController.applyStored()
        // Splits replace window tabs; the system tab menu items would only duplicate them.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Posted after window restoration, so a relaunch knows whether macOS restored its windows.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { AppRelaunch.finishRelaunch(services: services) } }
    }

    var body: some Scene {
        // The value is the token a link opens a window with; see `WindowDirectory`.
        WindowGroup(id: "main", for: UUID.self) { $token in
            RootView(token: token)
                .environment(services)
                .offscreenWindow(offscreen)
                .onAppear {
                    Self.firstWindowAppeared()
                    // A bare SwiftPM executable starts behind the terminal; a bundled app activates as launched, so
                    // `open -g` keeps it in the background.
                    if Bundle.main.bundleIdentifier == nil, offscreen == nil { NSApplication.shared.activate() }
                }
        }
        .defaultSize(width: 1100, height: 800)
        .commands {
            SidebarCommands()
            ShellCommands(services: services)
        }
        // Not a `Settings` scene: that one ignores `windowResizability` and stays fixed-size (the window lacks the
        // resizable style mask). ShellMenus supplies the Settings item and ⌘,.
        Window("Settings", id: SettingsView.windowID) {
            SettingsView()
                .environment(services)
                .offscreenWindow(offscreen)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 680, height: 560)
    }

    private static let channel = AppChannel(infoValue: Bundle.main.object(forInfoDictionaryKey: "HerdrViewChannel"))

    /// From the composition root to the first committed frame of the first window; nil once measured.
    @MainActor private static var launch: PerfInterval?
    @MainActor private static var perfReports: Task<Void, Never>?

    /// Installs the performance recorder: signposts and logs always, report files under `<bridge>/perf` only with
    /// `HERDR_VIEW_PERF=1` (see docs/architecture.md, Performance Recording).
    @MainActor
    private static func startPerformanceRecording(bridge: URL) {
        let enabled = ProcessInfo.processInfo.environment["HERDR_VIEW_PERF"] == "1"
        let aggregator = enabled ? PerfAggregator(directory: bridge.appending(path: "perf", directoryHint: .isDirectory)) : nil
        let recorder = SignpostPerfRecorder(
            subsystem: Bundle.main.bundleIdentifier ?? "dev.herdrview.HerdrView.dev", aggregator: aggregator
        )
        Perf.install(recorder)
        launch = Perf.begin("launch", .launch)
        MainRunLoop.startHangDetection()
        guard let aggregator else { return }
        perfReports = aggregator.startWriting(every: .seconds(2)) { error in
            recorder.logger(.launch).error("Performance report not written: \(error.localizedDescription, privacy: .public)")
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            Perf.recorder.flush()
        }
    }

    @MainActor
    private static func firstWindowAppeared() {
        guard let interval = launch else { return }
        launch = nil
        MainRunLoop.afterCommit { Perf.end(interval) }
    }

    @MainActor
    private static func makeServices() -> AppServices {
        // Separate bundle identifiers already keep defaults and window state apart; the support directory keeps the
        // theme and hook bridge apart, so a dev build never answers hook requests meant for the release build.
        let channel = Self.channel
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/\(channel.supportDirectoryName)", directoryHint: .isDirectory)
        let bridge = BridgeDirectory.url(fallback: support)
        ExceptionCapture.install(
            file: bridge.appending(path: "exceptions.log"), subsystem: Bundle.main.bundleIdentifier ?? "dev.herdrview.HerdrView.dev"
        )
        startPerformanceRecording(bridge: bridge)
        // Only an installed release build is replaced in place; dev builds are rebuilt and relaunched by agents.
        let installedBuilds: (any InstalledBuildSource)? = channel == .release
            ? BundleBuildSource(bundle: Bundle.main.bundleURL) : nil
        // Without a running Herdr server the app still starts; the session store shows why it has no data.
        let transport = HerdrSocketTransport()
        let client = HerdrClient(transport: transport)
        let transcripts = FileTranscriptSource()
        let session = LiveHerdrSessionStore(client: client)
        let claude = ClaudeIntegration(
            sources: ClaudeSessionSources(
                transcripts: transcripts,
                liveStreams: FileLiveStreamSource(directory: bridge.appending(path: "stream")),
                compactions: FileCompactionSource(directory: bridge.appending(path: "events")),
                status: FileStatusSource(directory: bridge.appending(path: "status")),
                agentWorking: { id in
                    await MainActor.run { session.snapshot.agents.first { $0.claudeSession == id }?.status == .working }
                }
            ),
            hooks: FileHookBridge(directory: bridge),
            controller: PaneAgentController(
                input: client, modeProbe: PaneFooterModeProbe(transport: transport),
                inputReader: PanePromptInputReader(transport: transport), screens: client
            ),
            input: client,
            screens: client,
            slashCommands: FileSlashCommandCatalog(),
            subagents: FileSubagentActivitySource(transcripts: transcripts),
            sessionStarts: FilePaneSessionSource(directory: bridge.appending(path: "panes"), socket: transport.socketPath),
            keymaps: FileClaudeKeymapSource(),
            chatKeySettings: ClaudeChatKeySettings(),
            // AttachedBackgroundSession (removable heuristic): drop the argument to turn the heuristic off.
            attachedBackgroundSessions: AttachedBackgroundSessionFollower(screens: client, herdr: transport),
            agentStatus: { pane in await MainActor.run { session.snapshot.agent(in: pane)?.status ?? .unknown } }
        )
        // One app-server connection for every Codex pane; `CODEX_HOME` from the environment, else `~/.codex`. Reported
        // threads live beside the drafts, which also key by pane id; dismissed questions beside them, so a test session
        // with its own `$HERDR_VIEW_DIR` keeps its own.
        let codex = CodexIntegration(
            codexHome: CodexIntegration.defaultCodexHome, herdr: transport, reportsURL: bridge.appending(path: "codex-reports.json"),
            dismissalsURL: bridge.appending(path: "codex-dismissed-questions.json")
        )
        // Gemini home from `HERDR_VIEW_GEMINI_HOME`, else `~/.gemini`; approvals share the hook bridge directory.
        let antigravity = AntigravityIntegration(bridge: bridge, input: client)
        return AppServices(
            session: session,
            commands: client,
            agents: AgentRegistry([claude, codex, antigravity]),
            keymaps: ServerVersionKeymapSource(client: client),
            terminals: HerdrTerminalFeedFactory(),
            themes: FileThemeStore(url: support.appending(path: "theme.json")),
            statuslines: FileStatuslineStore(url: support.appending(path: "statusline.json")),
            chatKeymaps: FileChatKeymapStore(url: support.appending(path: "chat-keys.json")),
            markdown: TextKitMarkdownRenderer(),
            channel: channel,
            // Created before launch finishes, so a notification click that launched the app reaches the notifier.
            alerts: AgentAlertCenter(notifier: SystemAgentNotifier(), claims: HerdrNotificationClaims(transport: transport)),
            installedBuilds: installedBuilds,
            runningBuild: Bundle.main.infoDictionary.flatMap(BuildVersion.init(info:)),
            // In the bridge directory, not the support directory: drafts belong to panes of one Herdr session, and a
            // test session with its own `$HERDR_VIEW_DIR` must not prune the drafts of the user session.
            drafts: FileDraftStore(url: bridge.appending(path: "drafts.json")),
            startupError: nil
        )
    }
}

/// Tells `AppRelaunch` whether AppKit restored saved window state at launch.
private final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ app: NSApplication, didDecodeRestorableState coder: NSCoder) {
        AppRelaunch.noteRestoredState()
    }
}
