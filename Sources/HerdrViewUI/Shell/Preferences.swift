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
    static let cycleIncludesTerminals = "cycleIncludesTerminals"
    package static let herdrPrefixEnabled = "herdrPrefixEnabled"
    /// A finished agent the user saw (`SeenDwell`) is marked seen in Herdr (`HerdrSeenSync`). The key keeps the name
    /// from the time the mark was a Herdr focus, so the stored choice survives.
    static let markSeenInHerdr = "focusPaneInHerdr"
    static let confirmArchive = "confirmArchive"
    static let readDelay = "sessionReadDelaySeconds"
    /// Opacity of the theme background laid over unfocused splits, 0 (no dimming) to `UnfocusedSplitDim.maximum`.
    static let unfocusedSplitDim = "unfocusedSplitDim"
    /// Where the sidebar, the dock and pane navigation show a pane another split shows, `RevealTarget` raw value
    /// (default `focusedSplit`).
    static let revealTarget = "revealTarget"
    /// Plain terminal panes render as single-line sidebar rows.
    static let compactTerminalRows = "compactTerminalRows"
    /// What a collapsed sidebar leaves on screen, `CollapsedSidebar` raw value (default `rail`, the dock).
    static let collapsedSidebar = "collapsedSidebar"
    /// Chat shows prompts and closing messages as speech bubbles (default true).
    static let chatBubbles = "chatBubbles"
    /// The steps of a running turn show expanded until its reply shows or it ends (default false).
    static let expandRunningTurn = "expandRunningTurn"
    /// Which chat messages show their time, `MessageTimeStyle` raw value (default `every`).
    static let messageTimes = "messageTimes"
    /// Reading width of the chat, `ChatWidth` raw value (default `medium`).
    static let chatWidth = "chatWidth"
    /// Line step of chat key scrolls in points (`KeyScrollSteps.line`); unset is the standard step.
    static let chatScrollLine = "chatScrollLine"
    /// Page step of chat key scrolls as a fraction of the visible height (`KeyScrollSteps.pageFraction`).
    static let chatScrollPage = "chatScrollPage"
    /// Dock icon id (`AppIconCatalog`); empty = the icon the bundle was built with.
    static let appIcon = "appIcon"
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
    /// Working days as a bit mask, bit `n - 1` for `Calendar` weekday `n` (default Monday to Friday).
    static let workingDays = "workingDays"
    /// Start and end of the working hours, minutes after midnight (default 9:00 to 18:00).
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
    static let standard = 0.35
    static let maximum = 0.7
}
