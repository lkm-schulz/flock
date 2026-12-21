import AppKit
import AgentKit
import KeymapKit
import Observation
import ShellKit
import SwiftUI

/// Result of an agent key action in a chat split.
enum ChatKeyResult {
    case handled
    /// The key reaches the focused view unchanged.
    case passOn
    /// Second Escape of an idle chat with an empty draft: the window opens the rewind picker.
    case startRewind
}

/// What the agent menu offers for one chat: the agent, its controls and settings. The chat view keeps it current.
struct AgentMenuState: Equatable {
    /// Product name of the agent (`AgentIntegration.displayName`).
    var agentName = "Agent"
    /// Integration of the chat; its agent keymap (`AppServices.agentKeymap(for:)`) routes keys and fills the menu.
    var agentKind: AgentKind?
    var capabilities: AgentCapabilities = []
    /// `SessionStatus.settings` of the session; empty before the first status.
    var settings: [AgentSetting] = []
    var isWorking = false
    /// The conversation has a user prompt to rewind to (capability `rewind`).
    var hasPrompt = false

    /// Editable setting `id` with options to choose from.
    func choosable(_ id: AgentSettingID) -> AgentSetting? {
        settings.first { $0.id == id && $0.isEditable && $0.options.contains(where: \.isSelectable) }
    }
}

/// Receiver of agent key actions for one chat split. The chat view sets `perform`; the window model calls it
/// for the focused split. Observable for `menu`, which the agent menu reads.
@MainActor @Observable
final class ChatKeyTarget {
    var menu = AgentMenuState()
    /// Stops the running turn, as the stop button does.
    @ObservationIgnored var interrupt: () -> Void = {}
    /// Compacts the context (`AgentSession.compact`).
    @ObservationIgnored var compact: () -> Void = {}
    /// Runs an agent key action that passed the capability gate. `sequence`: the pressed sequence, empty when the
    /// action came from a menu and no sequence binds it. `promptFocused`: the prompt text view has keyboard focus.
    @ObservationIgnored var perform: (
        _ action: AgentKeyAction, _ sequence: [KeyChord], _ promptFocused: Bool
    ) -> ChatKeyResult = { _, _, _ in .passOn }
    /// Idle with an empty draft: Esc Esc opens the rewind picker instead of interrupting or clearing text.
    @ObservationIgnored var canRewind: () -> Bool = { false }
    @ObservationIgnored var showRewind: () -> Void = {}
    /// Asks to confirm a rewind to the last prompt (capability `rewind`, `AgentSession.rewind(beforePrompt:)`).
    @ObservationIgnored var rewindToLastPrompt: () -> Void = {}
    /// Replaces the draft with the text and sends it as the Return key does; for `DevCommand` live checks.
    @ObservationIgnored var send: (String) -> Void = { _ in }
    /// Chooses the option with the role in the request of the shown card, as its button does; for `DevCommand` live checks.
    @ObservationIgnored var answerRequest: (ApprovalOption.Role) -> Void = { _ in }
    /// Answers the questions card, one answer per question in order, as its Submit button does; for `DevCommand` live checks.
    @ObservationIgnored var answerQuestions: ([String]) -> Void = { _ in }
    /// Stops running background shell `n` (from 1, menu order), or every one for nil, as the shell menu does; for
    /// `DevCommand` live checks.
    @ObservationIgnored var stopShells: (Int?) -> Void = { _ in }
    /// Chooses an option of a setting, as its menu item does; for `DevCommand` live checks.
    @ObservationIgnored var chooseSetting: (AgentSettingID, String) -> Void = { _, _ in }
}

/// Menus of the chat controls that a key binding asked to open.
///
/// Contract:
/// - `request(_:)` records the menu and returns true when an anchor for it exists; false leaves nothing pending.
/// - An anchor (`chatMenuAnchor`) that sees its menu requested calls `claim(_:)`; the first claim wins and clears the
///   request, so a menu shown in both the prompt bar and the status line opens once.
/// - Views that offer the menus elsewhere (the status line) attach an anchor to their own control.
@MainActor @Observable
final class ChatMenuRequests {
    private(set) var requested: ChatMenu?
    @ObservationIgnored private var anchors: [ChatMenu: Int] = [:]

    func request(_ menu: ChatMenu) -> Bool {
        guard anchors[menu, default: 0] > 0 else { return false }
        requested = menu
        return true
    }

    func claim(_ menu: ChatMenu) -> Bool {
        guard requested == menu else { return false }
        requested = nil
        return true
    }

    func addAnchor(_ menu: ChatMenu) { anchors[menu, default: 0] += 1 }
    func removeAnchor(_ menu: ChatMenu) { anchors[menu, default: 0] -= 1 }
}

extension EnvironmentValues {
    @Entry var chatMenuRequests: ChatMenuRequests?
}

extension View {
    /// Pops up `items` below this view when a key binding requests `menu`. SwiftUI `Menu` cannot be opened from code,
    /// so the anchor shows an AppKit menu with the same entries.
    /// `enabled` false attaches nothing, for controls that offer the menu only sometimes.
    func chatMenuAnchor(
        _ menu: ChatMenu, enabled: Bool = true, items: @escaping @MainActor () -> [NSMenuItem]
    ) -> some View {
        modifier(ChatMenuAnchorModifier(menu: menu, enabled: enabled, items: items))
    }
}

private struct ChatMenuAnchorModifier: ViewModifier {
    let menu: ChatMenu
    let enabled: Bool
    let items: @MainActor () -> [NSMenuItem]
    @Environment(\.chatMenuRequests) private var requests

    func body(content: Content) -> some View {
        content.background {
            if enabled, let requests {
                MenuAnchor(isRequested: requests.requested == menu, claim: { requests.claim(menu) }, items: items)
                    .onAppear { requests.addAnchor(menu) }
                    .onDisappear { requests.removeAnchor(menu) }
            }
        }
    }
}

extension View {
    package func popupMenu(isPresented: Binding<Bool>, items: @escaping @MainActor () -> [NSMenuItem]) -> some View {
        background {
            MenuAnchor(isRequested: isPresented.wrappedValue, claim: {
                guard isPresented.wrappedValue else { return false }
                isPresented.wrappedValue = false
                return true
            }, items: items)
        }
    }
}

private struct MenuAnchor: NSViewRepresentable {
    let isRequested: Bool
    let claim: @MainActor () -> Bool
    let items: @MainActor () -> [NSMenuItem]

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard isRequested else { return }
        // Pop up after the update pass; a menu tracking loop inside a view update blocks SwiftUI.
        Task { @MainActor in
            // Views without a window (layout candidates that are not shown) leave the request to the shown one.
            guard view.window != nil, claim() else { return }
            let popup = NSMenu()
            popup.items = items()
            popup.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 4 : -4), in: view)
        }
    }
}

/// Menu item that runs a closure.
@MainActor
package final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    package init(_ title: String, checked: Bool = false, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}

extension ChatControls {
    /// AppKit entries of the menu of `setting`, for `chatMenuAnchor`.
    static func settingMenuItems(_ setting: AgentSetting, perform: @escaping (Action) -> Void) -> [NSMenuItem] {
        let groups = groupedEntries(setting)
        let items = { (entries: [Entry]) in
            entries.map { entry in
                let item = ClosureMenuItem(entry.option.label, checked: entry.checked == true) {
                    perform(.setting(setting.id, entry.option.id))
                }
                item.image = entry.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                return item
            }
        }
        guard !groups.other.isEmpty else { return items(groups.primary) }
        let other = NSMenuItem(title: "Other", action: nil, keyEquivalent: "")
        other.submenu = NSMenu(title: "Other")
        other.submenu?.items = items(groups.other)
        return items(groups.primary) + [other]
    }
}
