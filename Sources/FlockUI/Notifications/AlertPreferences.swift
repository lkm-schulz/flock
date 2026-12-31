import Foundation
import NotifyKit

extension PreferenceKey {
    /// System notifications for agent alerts (default true).
    static let alertNotifications = "alertNotifications"
    /// Sound with each notification (default true).
    static let alertSound = "alertSound"
    /// Name of the bundled sound the user picked; an empty value uses the system sound in Flock (`AlertSound.resolve`).
    package static let alertSoundName = "alertSoundName"
    /// Alert when an agent finishes (default true).
    static let alertFinished = "alertFinished"
    /// Alert when an agent needs input (default true).
    static let alertNeedsAttention = "alertNeedsAttention"
    /// Alert only for panes the user does not see (`AgentAlertPolicy.onlyWhenHidden`, default true).
    static let alertOnlyWhenHidden = "alertOnlyWhenHidden"
}

/// Alert settings from `UserDefaults.standard`, with defaults for unset keys.
struct AlertPreferences {
    var notifications: Bool
    var sound: Bool
    var soundName: String?
    var kinds: Set<AgentAlertKind>
    var onlyWhenHidden: Bool

    static var current: AlertPreferences {
        let defaults = UserDefaults.standard
        func flag(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
        var kinds: Set<AgentAlertKind> = []
        if flag(PreferenceKey.alertFinished) { kinds.insert(.finished) }
        if flag(PreferenceKey.alertNeedsAttention) { kinds.insert(.needsAttention) }
        let name = defaults.string(forKey: PreferenceKey.alertSoundName) ?? ""
        return AlertPreferences(
            notifications: flag(PreferenceKey.alertNotifications), sound: flag(PreferenceKey.alertSound),
            soundName: name.isEmpty ? nil : name, kinds: kinds,
            onlyWhenHidden: flag(PreferenceKey.alertOnlyWhenHidden)
        )
    }
}
