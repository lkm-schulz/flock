import AgentKit
import AppKit
import HerdrKit
import NotifyKit
import Observation
import ShellKit

/// Turns agent state changes into notifications with sound (`AgentAlertScheduler`), presents them through an
/// `AgentNotifier`, reveals the pane of a clicked notification, and holds the Herdr notification claim while the app
/// presents alerts, so terminal Herdr stays quiet meanwhile.
@MainActor @Observable
public final class AgentAlertCenter {
    /// Last known system permission for notifications.
    public private(set) var permission: NotificationPermission = .notDetermined
    /// Whether terminal Herdr leaves the alerts to the app.
    public private(set) var ownership: NotificationOwnership = .idle

    @ObservationIgnored private let notifier: any AgentNotifier
    @ObservationIgnored private let claims: (any NotificationClaimSource)?
    @ObservationIgnored private let replyPreview: (@MainActor (PaneID) async -> String?)?
    @ObservationIgnored private let configURL: URL
    @ObservationIgnored private var herdrConfig = HerdrNotificationConfig()
    @ObservationIgnored private var scheduler = AgentAlertScheduler()
    @ObservationIgnored private var lastInput = AgentAlertInput(activities: [:])
    /// Pending `step` at the scheduler deadline.
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var claimTask: Task<Void, Never>?
    @ObservationIgnored private weak var services: AppServices?

    /// `claims` nil never claims (a transport without held connections); `configURL` is the Herdr config whose
    /// toast delay and sound files apply.
    public init(
        notifier: any AgentNotifier, claims: (any NotificationClaimSource)?,
        configURL: URL = HerdrNotificationConfig.defaultURL,
        replyPreview: (@MainActor (PaneID) async -> String?)? = nil
    ) {
        self.notifier = notifier
        self.claims = claims
        self.configURL = configURL
        self.replyPreview = replyPreview
    }

    /// Runs for the app lifetime.
    func run(services: AppServices) async {
        self.services = services
        herdrConfig = HerdrNotificationConfig.load(configURL)
        settingsChanged()
        async let observing: Void = observe(services)
        async let clicks: Void = followClicks(services.windows)
        async let activations: Void = followActivations()
        _ = await (observing, clicks, activations)
        claimTask?.cancel()
    }

    /// Applies changed alert settings: asks for notification permission when notifications are on, then takes or
    /// returns the Herdr claim. The request also adds sound to a permission granted before alerts had sound (checked
    /// live); the system prompts only the first time.
    func settingsChanged() {
        let preferences = AlertPreferences.current
        Task {
            permission = await notifier.permission()
            if preferences.notifications, permission == .notDetermined || permission == .allowed {
                permission = await notifier.requestPermission()
            }
            updateClaim()
        }
    }

    /// Reads the permission again, e.g. after the user may have changed it in System Settings.
    func refreshPermission() async {
        permission = await notifier.permission()
        updateClaim()
    }

    /// Holds the Herdr claim only while the app can present alerts: notifications on and allowed by the system.
    /// Otherwise terminal Herdr alerts.
    private func updateClaim() {
        let claiming = AlertPreferences.current.notifications && permission == .allowed
        if claiming, claimTask == nil, let claims {
            claimTask = Task { await NotificationOwnership.keep(claims) { [weak self] in self?.ownership = $0 } }
        } else if !claiming, let claimTask {
            claimTask.cancel()
            self.claimTask = nil
            ownership = .idle
        }
    }

    /// Rereads the permission whenever the app becomes active: the user may have changed it in System Settings.
    private func followActivations() async {
        for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification)
            .map({ _ in () }) {
            await refreshPermission()
        }
    }

    /// Names of the sounds the user can pick.
    var sounds: [String] { notifier.sounds }

    /// Plays the sound alerts of `kind` play now.
    func previewSound(_ kind: AgentAlertKind = .finished) {
        notifier.preview(sound(for: kind, userChoice: AlertPreferences.current.soundName, herdr: HerdrNotificationConfig.load(configURL)))
    }

    /// Sound of `kind` alerts when the user picked none, shown in Settings.
    func herdrSound(for kind: AgentAlertKind) -> AlertSound {
        sound(for: kind, userChoice: nil, herdr: HerdrNotificationConfig.load(configURL))
    }

    /// File name of the Herdr sound for `kind` when no bundled sound has its name; nil otherwise.
    func unbundledHerdrSound(for kind: AgentAlertKind) -> String? {
        guard let file = HerdrNotificationConfig.load(configURL).soundFile(for: kind),
              !notifier.sounds.contains(file.deletingPathExtension().lastPathComponent)
        else { return nil }
        return file.lastPathComponent
    }

    private func sound(for kind: AgentAlertKind, userChoice: String?, herdr: HerdrNotificationConfig) -> AlertSound {
        AlertSound.resolve(kind, userChoice: userChoice, herdr: herdr, bundled: Set(notifier.sounds))
    }

    private func observe(_ services: AppServices) async {
        let inputs = Observations { [services] in Self.input(of: services) }
        for await input in inputs {
            lastInput = input
            step()
        }
    }

    private static func input(of services: AppServices) -> AgentAlertInput {
        let snapshot = services.session.snapshot
        var activities: [PaneID: PaneActivity] = [:]
        for pane in snapshot.panes {
            let activity = services.activity(of: pane, agent: snapshot.agent(in: pane.id))
            activities[pane.id] = activity == .done && services.session.manuallyUnread.contains(pane.id) ? .idle : activity
        }
        return AgentAlertInput(activities: activities, watched: services.windows.watchedPanes)
    }

    /// Feeds `lastInput` to the scheduler, presents due alerts and schedules the next deadline.
    private func step() {
        let preferences = AlertPreferences.current
        let policy = AgentAlertPolicy(
            kinds: preferences.kinds, onlyWhenHidden: preferences.onlyWhenHidden, delay: herdrConfig.delaySeconds
        )
        let now = ProcessInfo.processInfo.systemUptime
        let due = scheduler.update(lastInput, policy: policy, at: now)
        if !due.isEmpty { present(due, preferences: preferences) }
        timer?.cancel()
        guard let deadline = scheduler.deadline else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(deadline - now, 0)))
            guard !Task.isCancelled else { return }
            self?.step()
        }
    }

    private func present(_ events: [AgentAlertEvent], preferences: AlertPreferences) {
        // Read per batch, so edits of the Herdr config apply from the next alert on.
        herdrConfig = HerdrNotificationConfig.load(configURL)
        guard preferences.notifications, let snapshot = services?.session.snapshot else { return }
        // Input requests can post immediately and carry the batch sound while previews load.
        let ordered = replyPreview == nil ? events : events.sorted { $0.kind == .needsAttention && $1.kind == .finished }
        let alerts = AgentAlert.sounding(
            ordered.compactMap { AgentAlert($0, in: snapshot, agents: services?.agentSupport ?? .none) }
        ) { kind in
            preferences.sound ? sound(for: kind, userChoice: preferences.soundName, herdr: herdrConfig) : nil
        }
        for alert in alerts {
            Task {
                var alert = alert
                if alert.kind == .finished, let replyPreview {
                    let preview = await replyPreview(alert.pane)
                    let current = AlertPreferences.current
                    guard current.notifications, current.kinds.contains(.finished),
                          lastInput.activities[alert.pane] == .done,
                          !current.onlyWhenHidden || !lastInput.watched.contains(alert.pane) else { return }
                    if let preview { alert.body = preview }
                }
                await notifier.post(alert)
            }
        }
    }

    private func followClicks(_ windows: WindowDirectory) async {
        for await pane in notifier.clicks() {
            NSApp.activate()
            windows.reveal(pane)
        }
    }
}
