import AgentKit
import AppKit
import HerdrKit
import KeymapKit
import PerfKit
import ShellKit
import SwiftUI

/// Commands for agent live checks of an offscreen dev build (`HERDR_VIEW_OFFSCREEN`), which takes no keyboard input:
/// `scripts/dev-command.swift` posts them as distributed notifications, and every window performs them; a notification
/// with a `target` bundle identifier in its user info reaches the windows of that app only.
/// Release builds and visible dev builds ignore them, since only `offscreenWindow` turns the receiver on.
///
/// | Command | Effect |
/// | --- | --- |
/// | `toggleSidebar`, `toggleChatTerminal`, `newSplit`, `quickSwitch` | The shell command |
/// | `focusSplit <n>`, `selectAgent <n>`, `selectTab <n>`, `selectWorkspace <n>` | The shell command with offset `n` |
/// | `openInNewSplit [pane]` | Shows pane `pane` (default: the pane of the focused split) in a new split, also when a split shows it already |
/// | `show <pane>` | Shows pane `pane` as a sidebar click does, under the `RevealTarget` setting |
/// | `dockSeconds <s>` | Duration of the split dock opening and closing, to capture frames of it |
/// | `appearance light\|dark` | App appearance, until the theme changes |
/// | `chatScroll <scroll> [count] [ms]` | `count` Claude Code key scrolls (`ChatScroll` case name) of the focused chat, `ms` apart (default 30, the fastest macOS key repeat), as a held key repeats; bypasses the key dispatch |
/// | `chatSend <text>` | Sends `text` from the prompt of the focused chat split, as the Return key does |
/// | `answerQuestions <answer>\|<answer>...` | Answers the questions card of the focused chat split, one answer per question in order (an option label or free text), as its Submit button does |
/// | `allowRequest`, `denyRequest` | Allows or denies the request card of the focused chat split, as its Allow or Deny button does |
/// | `stopShell [n]`, `stopShells` | Stops running background shell `n` (default 1, menu order) of the focused chat split, or all of them, as the Stop and Stop All items of its shell menu do |
/// | `setting <id> <option>` | Chooses option `option` of setting `id` (`model`, `effort`, `mode`) in the focused chat split, as its menu item does |
/// | `rewind` | Opens the rewind picker of the focused chat split, as Esc Esc and the agent menu do |
/// | `rewindLastPrompt` | Asks to rewind the focused chat to its last prompt, as the agent menu does for sessions with capability `rewind` |
/// | `pressKey <chord>` | Presses `chord` (Herdr notation: `esc`, `ctrl+c`, `shift+tab`) in the focused split, the prompt in a chat |
/// | `perfWrite`, `perfReset` | Writes the performance report now; drops every measurement so far (`HERDR_VIEW_PERF`) |
/// | `type <text>`, `clearDraft` | Appends `text` to the prompt draft of the focused pane (interval `dev.type`, to the next frame commit); empties it |
/// | `scroll <lineUp\|halfPageUp\|pageUp\|top\|bottom\|...>` | The Claude Code scroll route on the focused chat (interval `dev.scroll`, to the next frame commit) |
/// | `moveDivider <fraction>` | Moves the first split divider by `fraction` of the split width, through the model as a divider drag reports it (interval `dev.resize.split`, to the next frame commit) |
/// | `sidebarWidth <pt>` | Width of the expanded sidebar, through the model as a sidebar divider drag reports it |
/// | `relaunchQuit` | Quits as Relaunch does (saves the windows, writes the keep-windows override) without reopening the app |
/// | `windowWidth <points>` | Sets the content width of the window, keeping its origin and height (interval `dev.resize.window`, to the next frame commit) |
/// | `windowSweep <steps> <points>...` | Resizes the window to each `points` content width in turn, each in `steps` even steps, one per committed frame, inside one live resize as a resize drag does (interval `dev.resize.window` per step) |
/// | `menuDump` | Writes the main menu (titles, subtitles, disabled marks; menus updated first) and the agent menu state of the focused chat of the window to `menu.txt` in `$HERDR_VIEW_DIR`; the menus of an offscreen app show no focused window, since its windows never become key |
enum DevCommand {
    static let notification = Notification.Name("dev.herdrview.dev.command")

    @MainActor
    static func perform(_ text: String, in model: WindowModel) {
        let words = text.split(separator: " ").map(String.init)
        guard let name = words.first else { return }
        let number = words.count > 1 ? Double(words[1]) : nil
        let offset = Int(number ?? 1)
        switch name {
        case "toggleSidebar": model.perform(.toggleSidebar)
        case "toggleChatTerminal": model.perform(.toggleChatTerminal)
        case "newSplit": model.perform(.newSplit)
        case "quickSwitch": model.perform(.quickSwitch)
        case "focusSplit": model.perform(.focusSplit(offset: offset))
        case "selectAgent": model.perform(.selectAgent(offset: offset))
        case "selectTab": model.perform(.selectTab(offset: offset))
        case "selectWorkspace": model.perform(.selectWorkspace(offset: offset))
        case "openInNewSplit":
            if let pane = words.count > 1 ? PaneID(rawValue: words[1]) : model.focusedPane { model.openInNewSplit(pane) }
        case "show": if words.count > 1 { model.show(PaneID(rawValue: words[1])) }
        case "dockSeconds": SplitDock.seconds = number ?? 0.38
        case "appearance": NSApp.appearance = NSAppearance(named: words.last == "dark" ? .darkAqua : .aqua)
        case "chatScroll": scrollChat(Array(words.dropFirst()), in: model)
        case "rewind": model.rewindFocusedChat()
        case "rewindLastPrompt": model.rewindFocusedChatToLastPrompt()
        case "allowRequest": model.answerRequestInFocusedChat(.allowOnce)
        case "denyRequest": model.answerRequestInFocusedChat(.deny)
        case "answerQuestions":
            model.answerQuestionsInFocusedChat(String(text.dropFirst(name.count + 1)).components(separatedBy: "|"))
        case "stopShell": model.stopShellsInFocusedChat(offset)
        case "stopShells": model.stopShellsInFocusedChat(nil)
        case "setting": if words.count > 2 { model.chooseSettingInFocusedChat(AgentSettingID(rawValue: words[1]), option: words[2]) }
        case "chatSend": model.sendFromFocusedChat(String(text.dropFirst(name.count + 1)))
        case "pressKey": for chord in words.dropFirst().compactMap({ KeyChord(herdr: $0) }) { model.pressKeyInFocusedSplit(chord) }
        case "relaunchQuit": AppRelaunch.quit(saving: model.services.windows)
        case "perfWrite": Perf.recorder.flush()
        case "perfReset": Perf.recorder.reset()
        case "type":
            guard let pane = model.focusedPane else { return }
            let interval = Perf.begin("dev.type", .views)
            model.services.drafts[pane].text += words.dropFirst().joined(separator: " ")
            MainRunLoop.afterCommit { Perf.end(interval) }
        case "clearDraft":
            if let pane = model.focusedPane { model.services.drafts[pane].text = "" }
        case "scroll":
            guard let scroll = words.count > 1 ? Self.scrolls[words[1]] : nil else { return }
            let interval = Perf.begin("dev.scroll", .views)
            model.performAgentAction(.scroll(scroll))
            MainRunLoop.afterCommit { Perf.end(interval) }
        case "sidebarWidth": if let number { model.sidebarWidth = number }
        case "moveDivider":
            let splits = model.layout.splits
            guard splits.count > 1 else { return }
            // Widths in weight units, as a drag of the AppKit divider reports them (`SplitLayout.dragDivider`).
            let shift = (number ?? 0) * splits.reduce(0) { $0 + $1.weight }
            let left = splits[0].weight + shift, right = splits[1].weight - shift
            guard left > 0, right > 0 else { return }
            let interval = Perf.begin("dev.resize.split", .views)
            model.layout.dragDivider(0, leftWidth: left, rightWidth: right)
            MainRunLoop.afterCommit { Perf.end(interval) }
        case "windowWidth":
            guard let window = model.window, let number else {
                print("DevCommand: windowWidth needs a width in points")
                return
            }
            resizeWindow(window, toWidth: number) {}
        case "windowSweep":
            let targets = words.dropFirst(2).map { Double($0) }
            guard let window = model.window, let steps = Int(words.count > 1 ? words[1] : ""), steps > 0,
                  !targets.isEmpty, !targets.contains(nil)
            else {
                print("DevCommand: windowSweep needs a positive step count and at least one width in points")
                return
            }
            var start = window.contentView?.frame.width ?? window.frame.width
            var widths: [CGFloat] = []
            for target in targets.compactMap({ $0 }) {
                widths += (1...steps).map { start + (target - start) * CGFloat($0) / CGFloat(steps) }
                start = target
            }
            if let content = window.contentView { announceLiveResize(content, starting: true) }
            sweepWindow(window, widths: widths)
        case "menuDump": dumpMainMenu(agentMenu: model.focusedChatMenu, keyed: model.focusedAgentKeymap != nil)
        default: print("DevCommand: unknown command \(text)")
        }
    }

    @MainActor
    private static func dumpMainMenu(agentMenu: AgentMenuState?, keyed: Bool) {
        guard let directory = ProcessInfo.processInfo.environment["HERDR_VIEW_DIR"], let menu = NSApp.mainMenu else { return }
        var lines: [String] = []
        func dump(_ menu: NSMenu, depth: Int) {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            for item in menu.items where !item.isHidden {
                if item.isSeparatorItem { continue }
                let subtitle = item.subtitle.map { " [\($0)]" } ?? ""
                let state = item.isEnabled ? "" : " (disabled)"
                lines.append(String(repeating: "  ", count: depth) + item.title + subtitle + state)
                if let submenu = item.submenu { dump(submenu, depth: depth + 1) }
            }
        }
        dump(menu, depth: 0)
        if let agentMenu {
            let settings = agentMenu.settings.map { "\($0.id.rawValue)\(agentMenu.choosable($0.id) == nil ? "" : " (choosable)")" }
            lines.append("agent menu state: \(agentMenu.agentName), keymap \(keyed), working \(agentMenu.isWorking)")
            let named: [(String, AgentCapabilities)] = [
                ("interrupt", .interrupt), ("compaction", .compaction), ("rewind", .rewind), ("terminalDialogs", .terminalDialogs),
                ("subagents", .subagents), ("interruptSubagent", .interruptSubagent),
            ]
            lines.append("  capabilities: \(named.filter { agentMenu.capabilities.contains($0.1) }.map(\.0).joined(separator: ", "))")
            lines.append("  settings: \(settings.joined(separator: ", "))")
        } else {
            lines.append("agent menu state: no focused chat")
        }
        try? lines.joined(separator: "\n").write(toFile: directory + "/menu.txt", atomically: true, encoding: .utf8)
    }

    /// Sets the content width of `window`, keeping its origin and height; `done` runs after the frame commit.
    @MainActor
    private static func resizeWindow(_ window: NSWindow, toWidth width: CGFloat, done: @escaping @MainActor () -> Void) {
        let interval = Perf.begin("dev.resize.window", .views)
        let height = window.contentView?.frame.height ?? window.frame.height
        window.setContentSize(CGSize(width: width, height: height))
        if let reached = window.contentView?.frame.width, abs(reached - width) >= 1 {
            print("DevCommand: window content width \(reached) instead of \(width) (window minimum)")
        }
        MainRunLoop.afterCommit {
            Perf.end(interval)
            done()
        }
    }

    /// One width per committed frame, as a live window resize drag delivers them; ends the live resize after the last.
    @MainActor
    private static func sweepWindow(_ window: NSWindow, widths: [CGFloat]) {
        guard let width = widths.first else {
            if let content = window.contentView { announceLiveResize(content, starting: false) }
            return
        }
        resizeWindow(window, toWidth: width) {
            DispatchQueue.main.async { sweepWindow(window, widths: Array(widths.dropFirst())) }
        }
    }

    /// Calls the live resize hooks on every view of a tree, as AppKit does around a window resize drag; a
    /// programmatic frame change is no live resize.
    @MainActor
    private static func announceLiveResize(_ view: NSView, starting: Bool) {
        if starting { view.viewWillStartLiveResize() } else { view.viewDidEndLiveResize() }
        for subview in view.subviews { announceLiveResize(subview, starting: starting) }
    }

    private static let scrolls: [String: ChatScroll] = [
        "lineUp": .lineUp, "lineDown": .lineDown, "halfPageUp": .halfPageUp, "halfPageDown": .halfPageDown,
        "pageUp": .pageUp, "pageDown": .pageDown, "top": .top, "bottom": .bottom,
    ]

    @MainActor
    private static func scrollChat(_ arguments: [String], in model: WindowModel) {
        guard let name = arguments.first, let scroll = scrolls[name] else {
            print("DevCommand: chatScroll needs one of \(scrolls.keys.sorted())")
            return
        }
        let count = arguments.count > 1 ? Int(arguments[1]) ?? 1 : 1
        let interval = arguments.count > 2 ? Double(arguments[2]) ?? 30 : 30
        Task {
            for index in 0..<count {
                if index > 0 { try? await Task.sleep(for: .milliseconds(interval)) }
                model.performAgentAction(.scroll(scroll))
            }
        }
    }
}

extension EnvironmentValues {
    /// The window performs `DevCommand`s; set for offscreen dev windows only.
    @Entry var acceptsDevCommands = false
}

/// Performs `DevCommand`s on `model` while `\.acceptsDevCommands` is set.
struct DevCommandReceiver: ViewModifier {
    let model: WindowModel
    @Environment(\.acceptsDevCommands) private var accepts

    func body(content: Content) -> some View {
        if accepts {
            content.onReceive(DistributedNotificationCenter.default().publisher(for: DevCommand.notification)) { note in
                // Agents run offscreen dev builds in parallel; a targeted command leaves the other builds alone.
                if let target = note.userInfo?["target"] as? String, target != Bundle.main.bundleIdentifier { return }
                if let text = note.object as? String { DevCommand.perform(text, in: model) }
            }
        } else {
            content
        }
    }
}
