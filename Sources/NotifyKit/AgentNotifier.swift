import Foundation
import HerdrKit

/// Whether the system lets the app post notifications.
public enum NotificationPermission: Sendable, Hashable {
    /// The user was never asked.
    case notDetermined
    case denied
    case allowed
    /// The process cannot post notifications at all (no app bundle); the reason names why.
    case unavailable(String)
}

/// Presents alerts to the user as system notifications, each with an optional sound.
///
/// Contract:
/// - Isolation: `@MainActor`.
/// - `permission()` reads the current system permission; `requestPermission()` asks the system to allow alerts and
///   their sound (the system prompts the user only while the permission is `.notDetermined`) and returns the
///   resulting permission.
/// - `post` shows one notification per call; without permission it does nothing. The system plays `alert.sound` with
///   the notification, so Focus and the notification settings of the app decide whether it is heard.
/// - `sounds` lists the names `AlertSound.bundled` can take; `preview` plays a sound now, regardless of Focus.
/// - `clicks()` yields the pane of each notification the user clicked, also of a click that launched the app;
///   one stream per caller, valid for the app lifetime.
@MainActor
public protocol AgentNotifier: AnyObject {
    func permission() async -> NotificationPermission
    func requestPermission() async -> NotificationPermission
    func post(_ alert: AgentAlert) async
    var sounds: [String] { get }
    func preview(_ sound: AlertSound)
    func clicks() -> AsyncStream<PaneID>
}
