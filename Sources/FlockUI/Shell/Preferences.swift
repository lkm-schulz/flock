import Foundation
import ShellKit
import StatuslineKit
import SwiftUI

/// `UserDefaults` keys of app preferences, shared by `@AppStorage` in Settings and the code reading them.
package enum PreferenceKey {
    static let directoryCommand = "directoryCommand"
    static let terminalApp = "terminalApp"
    static let terminal = "terminal"
    static let customTerminalCommand = "customTerminalCommand"
    static let reuseHerdrClient = "reuseHerdrClient"
    package static let herdrPrefixEnabled = "herdrPrefixEnabled"
    /// A finished agent the user saw (`SeenDwell`) is marked seen in Herdr (`HerdrSeenSync`). The key keeps the name
    /// from the time the mark was a Herdr focus, so the stored choice survives.
    static let markSeenInHerdr = "focusPaneInHerdr"
    static let playfulAnimations = "playfulAnimations"
    static let confirmArchive = "confirmArchive"
    /// IDs of the commands last run from the command palette (`RecentCommands`).
    static let recentCommands = "recentCommands"
    package static let sessionPreviews = "showSessionPreviews"
    static let readDelay = "sessionReadDelaySeconds"
    /// Opacity of the theme background laid over unfocused splits, 0 (no dimming) to `UnfocusedSplitDim.maximum`.
    static let unfocusedSplitDim = "unfocusedSplitDim"
    /// Where the sidebar, the dock and pane navigation show a pane another split shows, `RevealTarget` raw value
    /// (default `focusedSplit`).
    static let revealTarget = "revealTarget"
    /// Plain terminal panes render as single-line sidebar rows.
    package static let compactTerminalRows = "compactTerminalRows"
    /// What a collapsed sidebar leaves on screen, `CollapsedSidebar` raw value (default `rail`, the dock).
    static let collapsedSidebar = "collapsedSidebar"
    static let expandSidebarOnSwitch = "expandSidebarOnSwitch"
    static let sidebarSwitchDuration = "sidebarSwitchDuration"
    /// Chat shows prompts and closing messages as speech bubbles (default true).
    static let chatBubbles = "chatBubbles"
    /// Keep steps expanded until the turn ends (on by default in Flock).
    package static let expandRunningTurn = "expandRunningTurn"
    static let showStepGuide = "showStepGuide"
    /// Which chat messages show their time, `MessageTimeStyle` raw value (default `every`).
    static let messageTimes = "messageTimes"
    /// Reading width of the chat, `ChatWidth` raw value (default `medium`).
    static let chatWidth = "chatWidth"
    /// Reading width of message windows (`MessageWindow`), `ChatWidth` raw value (default `medium`); set in their toolbar.
    static let messageWindowWidth = "messageWindowWidth"
    /// Line step of chat key scrolls in points (`KeyScrollSteps.line`); unset is the standard step.
    static let chatScrollLine = "chatScrollLine"
    /// Page step of chat key scrolls as a fraction of the visible height (`KeyScrollSteps.pageFraction`).
    static let chatScrollPage = "chatScrollPage"
    /// Maximum prompt input height as a fraction of the chat height (`PromptHeightLimit`); unset is the default.
    static let promptHeightFraction = "promptHeightFraction"
    /// Prompt input checks spelling while typing (default true); Edit › Spelling and Grammar writes it too.
    static let promptSpellCheck = "promptSpellCheck"
    /// Prompt input shows inline predictions while typing (default false); they also need the macOS setting.
    static let promptPredictions = "promptPredictions"
    /// Selected Settings tab (`SettingsTab` raw value); `herdrview://settings?tab=` sets it.
    static let settingsTab = "settingsTab"
    /// Usage pace counts working time only (`WorkSchedule`), default false.
    static let paceByWorkingHours = "paceByWorkingHours"
    /// Working days as a bit mask, bit `n - 1` for `Calendar` weekday `n` (default Sunday to Friday).
    static let workingDays = "workingDays"
    /// Start and end of the working hours, minutes after midnight (default 9:00 to 21:00).
    static let workingHoursStart = "workingHoursStart"
    static let workingHoursEnd = "workingHoursEnd"
    /// Pasteboard format of a table in a chat selection, `TableCopyFormat` raw value (default `markdown`).
    static let tableCopyFormat = "tableCopyFormat"
}

extension TerminalLaunchSettings {
    /// Current settings from `UserDefaults.standard`, with defaults for unset keys.
    static var current: TerminalLaunchSettings {
        let defaults = UserDefaults.standard
        return TerminalLaunchSettings(
            terminal: defaults.string(forKey: PreferenceKey.terminal).flatMap(TerminalChoice.init) ?? .automatic,
            customCommand: defaults.string(forKey: PreferenceKey.customTerminalCommand) ?? "",
            reuseClient: defaults.object(forKey: PreferenceKey.reuseHerdrClient) as? Bool ?? true
        )
    }
}

extension RevealTarget {
    /// Current setting from `UserDefaults.standard`.
    static var current: RevealTarget {
        UserDefaults.standard.string(forKey: PreferenceKey.revealTarget).flatMap(RevealTarget.init) ?? .focusedSplit
    }
}

enum SidebarSwitch {
    static let standard = SidebarReveal.Timing().hold

    static func parse(_ text: String) -> TimeInterval? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard normalized.allSatisfy({ $0 == "." || $0.isNumber }),
              let seconds = Double(normalized), isValid(seconds) else { return nil }
        return seconds
    }

    private static func isValid(_ seconds: TimeInterval) -> Bool {
        seconds > 0 && seconds <= 10
    }

    static func duration(in defaults: UserDefaults = .standard) -> TimeInterval {
        guard defaults.object(forKey: PreferenceKey.expandSidebarOnSwitch) as? Bool != false else { return 0 }
        let seconds = defaults.double(forKey: PreferenceKey.sidebarSwitchDuration)
        return isValid(seconds) ? seconds : standard
    }
}

extension CollapsedSidebar {
    /// Current setting from `UserDefaults.standard`; the dock when unset.
    static var current: CollapsedSidebar {
        UserDefaults.standard.string(forKey: PreferenceKey.collapsedSidebar).flatMap(CollapsedSidebar.init) ?? .dock
    }
}

extension WorkSchedule {
    /// Bit `n - 1` set for each working weekday `n`.
    var weekdayMask: Int { weekdays.reduce(0) { $0 | 1 << ($1 - 1) } }

    static func weekdays(mask: Int) -> Set<Int> { Set((1...7).filter { mask & 1 << ($0 - 1) != 0 }) }
}

/// Working-hours pace setting from `UserDefaults.standard`, updating the view on change.
struct WorkSchedulePreference: DynamicProperty {
    @AppStorage(PreferenceKey.paceByWorkingHours) private var isEnabled = false
    @AppStorage(PreferenceKey.workingDays) private var days = WorkSchedule.standard.weekdayMask
    @AppStorage(PreferenceKey.workingHoursStart) private var start = WorkSchedule.standard.start
    @AppStorage(PreferenceKey.workingHoursEnd) private var end = WorkSchedule.standard.end

    /// Schedule the usage pace follows; nil while pacing by working hours is off.
    var schedule: WorkSchedule? {
        isEnabled ? WorkSchedule(weekdays: WorkSchedule.weekdays(mask: days), start: start, end: end) : nil
    }
}

/// Range and default of `PreferenceKey.unfocusedSplitDim`.
enum UnfocusedSplitDim {
    static let standard = 0.16
    static let maximum = 0.7
}
