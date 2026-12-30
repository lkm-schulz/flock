import AppKit
import AVFAudio
import HerdrKit
import NotifyKit
import os
import UserNotifications

/// `AgentNotifier` on the macOS notification center. Alert sounds are the AIFF files in the resources of the app bundle
/// (`scripts/install-flock.sh` copies `Resources/Sounds`), where `UNNotificationSound(named:)` finds them.
///
/// Create it before the app finishes launching: it becomes the delegate of the notification center, and a click that
/// launched the app is delivered to the delegate set at that time.
@MainActor
public final class SystemAgentNotifier: AgentNotifier {
    private let center: UNUserNotificationCenter?
    private let delegate: Delegate?
    private var listeners: [AsyncStream<PaneID>.Continuation] = []
    /// Clicks that arrived before any listener.
    private var unclaimedClicks: [PaneID] = []
    private let player = AlertSoundPlayer()
    public let sounds: [String]

    public init() {
        // The notification center raises an exception in a process without a bundle (bare SwiftPM executable).
        sounds = (Bundle.main.urls(forResourcesWithExtension: Self.soundExtension, subdirectory: nil) ?? [])
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard Bundle.main.bundleIdentifier != nil else {
            center = nil
            delegate = nil
            return
        }
        let center = UNUserNotificationCenter.current()
        let delegate = Delegate()
        self.center = center
        self.delegate = delegate
        center.delegate = delegate
        delegate.onClick = { [weak self] pane in self?.clicked(pane) }
    }

    public func permission() async -> NotificationPermission {
        guard let center else { return Self.noBundle }
        return Self.permission(await center.notificationSettings().authorizationStatus)
    }

    public func requestPermission() async -> NotificationPermission {
        guard let center else { return Self.noBundle }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        return await permission()
    }

    public func post(_ alert: AgentAlert) async {
        guard let center, await permission() == .allowed else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.subtitle = alert.subtitle
        content.body = alert.body
        content.userInfo = [Self.paneKey: alert.pane.rawValue]
        content.sound = switch alert.sound {
        case nil: nil
        case .system: .default
        case let .bundled(name): UNNotificationSound(named: UNNotificationSoundName("\(name).\(Self.soundExtension)"))
        }
        // One notification per pane: a newer alert replaces the older one in Notification Center.
        let request = UNNotificationRequest(identifier: "pane:\(alert.pane.rawValue)", content: content, trigger: nil)
        do {
            try await center.add(request)
        } catch {
            // `post` has no caller to report to: the alert is fire and forget.
            Self.log.error("Notification for pane \(alert.pane.rawValue, privacy: .public) not posted: \(error, privacy: .public)")
        }
    }

    public func preview(_ sound: AlertSound) {
        guard case let .bundled(name) = sound,
              let file = Bundle.main.url(forResource: name, withExtension: Self.soundExtension)
        else { return NSSound.beep() }
        player.play(file)
    }

    public func clicks() -> AsyncStream<PaneID> {
        let (stream, continuation) = AsyncStream<PaneID>.makeStream()
        for pane in unclaimedClicks { continuation.yield(pane) }
        unclaimedClicks = []
        listeners.append(continuation)
        return stream
    }

    private func clicked(_ pane: PaneID) {
        if listeners.isEmpty { unclaimedClicks.append(pane) }
        for listener in listeners { listener.yield(pane) }
    }

    private nonisolated static let paneKey = "pane"
    private static let soundExtension = "aiff"
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.flock.Flock", category: "notifications")
    private static let noBundle = NotificationPermission.unavailable("Notifications need the app bundle; this process runs without one.")

    private static func permission(_ status: UNAuthorizationStatus) -> NotificationPermission {
        switch status {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .authorized, .provisional, .ephemeral: .allowed
        @unknown default: .denied
        }
    }

    private final class Delegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        /// Set once on the main actor before any notification can arrive.
        @MainActor var onClick: ((PaneID) -> Void)?

        // The app posts only alerts the user should see, so they show as banners with sound while the app is active too.
        func userNotificationCenter(
            _ center: UNUserNotificationCenter, willPresent notification: UNNotification
        ) async -> UNNotificationPresentationOptions {
            [.banner, .list, .sound]
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
                  let raw = response.notification.request.content.userInfo[SystemAgentNotifier.paneKey] as? String
            else { return }
            await MainActor.run { onClick?(PaneID(rawValue: raw)) }
        }
    }
}

/// Plays sound previews on a serial queue. The first sound of a process starts the audio server, which blocked the main
/// thread for about 0.5 s (sampled in the dev build).
private final class AlertSoundPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.flock.alert-sound", qos: .userInitiated)
    /// Confined to `queue`. Keeps the sound playing; `AVAudioPlayer` stops when deallocated.
    private var playing: AVAudioPlayer?

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.flock.Flock", category: "notifications")

    /// Plays `file`, or the system alert sound when `file` does not decode; stops the sound playing before.
    func play(_ file: URL) {
        queue.async { [self] in
            playing?.stop()
            do {
                playing = try AVAudioPlayer(contentsOf: file)
                playing?.play()
            } catch {
                playing = nil
                Self.log.error("Sound \(file.lastPathComponent, privacy: .public) not playable: \(error, privacy: .public)")
                DispatchQueue.main.async { NSSound.beep() }
            }
        }
    }
}
