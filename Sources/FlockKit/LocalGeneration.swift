import Foundation

package enum LocalGeneration: String, CaseIterable, Sendable {
    case off, automatic, always

    package static var preferences: UserDefaults {
        UserDefaults(suiteName: FlockIPC.service + ".generation")!
    }

    package enum Key {
        package static let inbox = "attentionInbox"
        package static let digest = "workspaceDigest"
        package static let catchUp = "catchUp"
        package static let cleanup = "promptCleanup"
        package static let tools = "toolSummaries"
        package static let summaries = "previewSummaries"
        package static let titles = "sessionTitles"
    }

    package static func current(_ key: String) -> Self {
        guard let value = preferences.string(forKey: key) else { return .automatic }
        return Self(rawValue: value) ?? .off
    }

    func allows(lowPower: Bool) -> Bool {
        switch self {
        case .off: false
        case .automatic: !lowPower
        case .always: true
        }
    }

    package var allowed: Bool {
        allows(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
}
