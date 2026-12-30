import Foundation
import KeymapKit

/// Precedence of key bindings in one window: Herdr shortcuts, chat key bindings, agent key bindings, then the focused
/// view. Pure; generic over what an agent binding targets.
///
/// Policy, per key press:
/// 1. A pending chat or agent sequence takes the press (completes, or cancels and swallows it), while a chat still has
///    focus.
/// 2. The Herdr table (`ShellKeyBindings`: app shortcuts, the resolved Herdr keymap with the prefix, Mac conventions)
///    is tried next; its `.matched`, `.pending` and `.cancelled` win. So a Herdr chord wins exactly where the Herdr
///    config (or its defaults, when the config leaves the action alone) binds it.
/// 3. With a chat focused (`chatFocused`), chords without Command (Command chords belong to macOS and the menus) go to
///    the chat keymap (`ChatKeymap`: scrolling, interrupt, exit; every agent), then to the agent bindings of the focused
///    agent. A chat sequence shadows an agent sequence with the same chords or a prefix of them.
/// 4. Everything else reaches the focused view.
public struct WindowKeyDispatcher<AgentTarget: Sendable & Hashable>: Sendable {
    public enum Outcome: Sendable, Hashable {
        case herdr(Shortcut)
        case window(ShellCommand)
        case chat(ChatKeyAction, sequence: [KeyChord])
        case agent(AgentTarget, sequence: [KeyChord])
        /// The press belongs to a pending sequence or ended one without a match; swallow it.
        case swallowed
        case passOn
    }

    private var herdr: SequenceMatcher
    private var window: ChordSequenceMatcher<ShellCommand>?
    private var chat: ChordSequenceMatcher<ChatKeyAction>
    private var agent: ChordSequenceMatcher<AgentTarget>

    /// `agent`: bindings of the focused agent; empty for an agent without a keymap.
    public init(
        herdr: SequenceMatcher, chat: ChatKeymap, agent: ChordSequenceMatcher<AgentTarget> = .init([]),
        chatTimeout: Duration = .seconds(1)
    ) {
        self.herdr = herdr
        self.chat = ChordSequenceMatcher(chat.routing, timeout: chatTimeout)
        self.agent = agent
    }

    public init(
        bindings: ShellKeyBindings, chat: ChatKeymap, agent: ChordSequenceMatcher<AgentTarget> = .init([])
    ) {
        self.init(herdr: bindings.window == nil ? bindings.matcher() : SequenceMatcher([]), chat: chat, agent: agent)
        if let routes = bindings.window {
            window = ChordSequenceMatcher(routes.map { ($0.sequence, $0.command) })
        }
    }

    /// Herdr prefix pending, for the window prefix indicator.
    package var pendingPrefix: KeyChord? { window?.pending.first ?? herdr.pendingChord }
    public var herdrPending: Bool { pendingPrefix != nil }

    /// `textInputFocused`: a text input has keyboard focus (`TextInputPolicy` applies to Herdr chords).
    /// `chatFocused`: the focused split shows a chat, and the keyboard is in its prompt or in no text input.
    public mutating func handle(
        _ chord: KeyChord, at now: ContinuousClock.Instant = .now, textInputFocused: Bool, chatFocused: Bool,
        isRepeat: Bool = false
    ) -> Outcome {
        if chat.isPending(at: now), chatFocused {
            agent.reset()
            if case let .matched(action, sequence) = chat.handle(chord, at: now) { return .chat(action, sequence: sequence) }
            return .swallowed
        }
        if agent.isPending(at: now), chatFocused {
            chat.reset()
            if case let .matched(target, sequence) = agent.handle(chord, at: now) {
                return .agent(target, sequence: sequence)
            }
            return .swallowed
        }
        chat.reset()
        agent.reset()
        // Flock filters typing and editing chords when loading the bindings, before menu registration.
        if let result = window?.handle(chord) {
            switch result {
            case let .matched(command, sequence):
                if !chatFocused, sequence.count == 1, ShellKeyBindings.chatOnly(command, chord: chord) { return .passOn }
                // Focus moves to a neighboring session after an archive.
                if isRepeat, command == .closePane || command == .closeTab { return .swallowed }
                return .window(command)
            case .pending, .cancelled: return .swallowed
            case .unmatched: break
            }
        } else {
            switch herdr.handle(chord, textInputFocused: textInputFocused) {
            case let .matched(shortcut): return .herdr(shortcut)
            case .pending, .cancelled: return .swallowed
            case .unmatched: break
            }
        }
        guard chatFocused, !chord.normalized.modifiers.contains(.cmd) else { return .passOn }
        switch chat.handle(chord, at: now) {
        case let .matched(action, sequence): return .chat(action, sequence: sequence)
        case .pending, .cancelled: return .swallowed
        case .unmatched: break
        }
        switch agent.handle(chord, at: now) {
        case let .matched(target, sequence): return .agent(target, sequence: sequence)
        case .pending, .cancelled: return .swallowed
        case .unmatched: return .passOn
        }
    }

    public mutating func reset() {
        herdr.reset()
        window?.reset()
        chat.reset()
        agent.reset()
    }

    /// Outcome of typing `sequence` into a focused chat with a fresh dispatcher.
    private static func outcome(
        of sequence: [KeyChord], chat: ChatKeymap, agent: ChordSequenceMatcher<AgentTarget>, bindings: ShellKeyBindings
    ) -> Outcome {
        var dispatcher = WindowKeyDispatcher(bindings: bindings, chat: chat, agent: agent)
        let start = ContinuousClock.now
        var outcome = Outcome.passOn
        for chord in sequence { outcome = dispatcher.handle(chord, at: start, textInputFocused: true, chatFocused: true) }
        return outcome
    }

    /// The `sequences` of agent `target` that reach it in a focused chat under this policy, for menus and Settings: not
    /// shadowed by a chat binding, an earlier agent binding, a Herdr chord or Command.
    public static func reachableSequences(
        of target: AgentTarget, among sequences: [[KeyChord]], chat: ChatKeymap,
        agent: ChordSequenceMatcher<AgentTarget>, bindings: ShellKeyBindings
    ) -> [[KeyChord]] {
        sequences.filter { sequence in
            outcome(of: sequence, chat: chat, agent: agent, bindings: bindings)
                == .agent(target, sequence: sequence.map(\.normalized))
        }
    }

    /// The sequences of chat `action` that reach it in a focused chat: not shadowed by a Herdr chord or Command.
    public static func reachableSequences(
        of action: ChatKeyAction, chat: ChatKeymap, bindings: ShellKeyBindings
    ) -> [[KeyChord]] {
        chat.sequences(for: action).filter { sequence in
            outcome(of: sequence, chat: chat, agent: .init([]), bindings: bindings)
                == .chat(action, sequence: sequence.map(\.normalized))
        }
    }
}

/// Detects the Escape double press that opens the rewind picker of the agent terminal. Pure.
///
/// Claude Code opens the picker on Esc Esc with an empty prompt while idle; with text, Esc Esc clears the text.
/// `press` returns true for the second of two presses within `window` that both happened idle with an empty draft;
/// any other press, or the second press of a pair, starts over.
public struct RewindTrigger: Sendable {
    /// Gap allowed between the two presses; Claude Code uses the same 800 ms for its exit double press.
    public static let window: Duration = .milliseconds(800)

    private var armedAt: ContinuousClock.Instant?

    public init() {}

    public mutating func press(at now: ContinuousClock.Instant = .now, idleWithEmptyDraft: Bool) -> Bool {
        guard idleWithEmptyDraft else {
            armedAt = nil
            return false
        }
        if let armedAt, now - armedAt <= Self.window {
            self.armedAt = nil
            return true
        }
        armedAt = now
        return false
    }
}

/// Ctrl+C and Ctrl+D of a chat (chat actions `interrupt` and `exit`). Pure.
///
/// Contract of `press(_:at:working:canInterrupt:draftEmpty:)`:
/// - Interrupt while the agent works: `.interrupt` when the session can interrupt (`canInterrupt`), else `.forward`, so
///   the agent terminal stops the turn.
/// - With a draft (text or attachments): interrupt gives `.clearDraft`; exit gives `.passOn`, so the prompt deletes
///   forward as in the agent terminals.
/// - Otherwise the app holds the key, whatever the agent: the first press gives `.arm` and `hint(at:)` names the key
///   until `window` passed; a second press of the same key within `window` gives `.quit`, and the caller sends the exit
///   sequence of the agent terminal (`TerminalExitKeys`).
/// - Every press other than the second of a pair disarms; a press of the other key arms that key.
public struct ExitKeyPress: Sendable {
    public enum Key: Sendable, Hashable {
        case interrupt, exit
    }

    public enum Effect: Sendable, Hashable {
        case interrupt
        case clearDraft
        /// The prompt text view handles the key.
        case passOn
        /// Sends the key to the pane.
        case forward
        /// Holds the key and shows the "press again to exit" hint.
        case arm
        /// Quits the agent with the exit sequence of its terminal.
        case quit
    }

    /// Gap allowed between the two presses; the 800 ms of the Claude Code exit double press.
    public static let window: Duration = .milliseconds(800)

    private var armed: (key: Key, at: ContinuousClock.Instant)?

    public init() {}

    public mutating func press(
        _ key: Key, at now: ContinuousClock.Instant = .now, working: Bool, canInterrupt: Bool = true,
        draftEmpty: Bool, canExit: Bool = true
    ) -> Effect {
        let previous = armed
        armed = nil
        if key == .interrupt, working { return canInterrupt ? .interrupt : .forward }
        guard draftEmpty else { return key == .interrupt ? .clearDraft : .passOn }
        guard canExit else { return .passOn }
        if let previous, previous.key == key, now - previous.at <= Self.window { return .quit }
        armed = (key, now)
        return .arm
    }

    /// Key whose "press again to exit" hint shows at `now`.
    public func hint(at now: ContinuousClock.Instant = .now) -> Key? {
        guard let armed, now - armed.at <= Self.window else { return nil }
        return armed.key
    }
}
