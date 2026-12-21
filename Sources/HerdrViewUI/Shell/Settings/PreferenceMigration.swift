import Foundation

package enum PreferenceMigration {
    private static let imported = "importedHerdrViewPreferences"
    private static let keys = [
        PreferenceKey.herdrPrefixEnabled, PreferenceKey.unfocusedSplitDim, PreferenceKey.revealTarget,
        PreferenceKey.markSeenInHerdr, PreferenceKey.compactTerminalRows, PreferenceKey.collapsedSidebar, PreferenceKey.chatBubbles,
        PreferenceKey.expandRunningTurn, PreferenceKey.messageTimes, PreferenceKey.chatWidth,
        PreferenceKey.chatScrollLine, PreferenceKey.chatScrollPage, PreferenceKey.promptHeightFraction,
        PreferenceKey.promptSpellCheck, PreferenceKey.promptPredictions, PreferenceKey.paceByWorkingHours,
        PreferenceKey.workingDays, PreferenceKey.workingHoursStart, PreferenceKey.workingHoursEnd,
        PreferenceKey.tableCopyFormat, PreferenceKey.alertNotifications, PreferenceKey.alertSound,
        PreferenceKey.alertSoundName, PreferenceKey.alertFinished, PreferenceKey.alertNeedsAttention,
        PreferenceKey.alertOnlyWhenHidden,
    ]

    package static func importHerdrView(
        into destination: URL, from source: URL, config: URL,
        defaults: UserDefaults = .standard, domain: String = "dev.herdrview.HerdrView"
    ) throws {
        guard !defaults.bool(forKey: imported) else { return }
        let previous = defaults.persistentDomain(forName: domain) ?? [:]
        for key in keys where defaults.object(forKey: key) == nil {
            if let value = previous[key] { defaults.set(value, forKey: key) }
        }

        let files = ["theme.json", "statusline.json", "chat-keys.json"].map { source.appending(path: $0) }
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for file in files + [config] {
            let target = destination.appending(path: file.lastPathComponent)
            guard manager.fileExists(atPath: file.path), !manager.fileExists(atPath: target.path) else { continue }
            // Read through dotfile symlinks. Copying the link would let later edits change the original.
            try Data(contentsOf: file).write(to: target, options: .withoutOverwriting)
        }
        defaults.set(true, forKey: imported)
    }
}
