import Foundation

/// One key with modifiers, in Herdr notation (`ctrl+shift+t`, `alt+1`, `f9`).
public struct KeyChord: Sendable, Hashable, Codable, CustomStringConvertible {
    public struct Modifiers: OptionSet, Sendable, Hashable, Codable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let ctrl = Modifiers(rawValue: 1 << 0)
        public static let shift = Modifiers(rawValue: 1 << 1)
        public static let alt = Modifiers(rawValue: 1 << 2)
        public static let cmd = Modifiers(rawValue: 1 << 3)
        public static let `super` = Modifiers(rawValue: 1 << 4)
    }

    public enum Key: Sendable, Hashable, Codable {
        /// A printable character, lowercase for letters (`shift` is a modifier).
        case character(Character)
        case enter, tab, esc, space, backspace, delete
        case left, right, up, down
        case pageUp, pageDown, home, end
        case function(Int)

        // Character is not Codable; encode as the Herdr token.
        public init(from decoder: Decoder) throws {
            let token = try decoder.singleValueContainer().decode(String.self)
            guard let key = KeyChord.key(token) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "key \(token)"))
            }
            self = key
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(KeyChord.token(self))
        }
    }

    public var modifiers: Modifiers
    public var key: Key

    public init(_ key: Key, modifiers: Modifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Parses `ctrl+shift+t`; nil for unknown tokens. Herdr names punctuation (`minus`, `comma`, `plus`, ...).
    public init?(herdr text: String) {
        var parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.popLast(), let key = Self.key(last) else { return nil }
        var modifiers: Modifiers = []
        for part in parts {
            switch part {
            case "ctrl": modifiers.insert(.ctrl)
            case "shift": modifiers.insert(.shift)
            case "alt": modifiers.insert(.alt)
            case "cmd": modifiers.insert(.cmd)
            case "super": modifiers.insert(.super)
            default: return nil
            }
        }
        self.init(key, modifiers: modifiers)
    }

    /// The chord with `super` folded into `cmd`; both name the Command key on macOS.
    public var normalized: KeyChord {
        guard modifiers.contains(.super) else { return self }
        var chord = self
        chord.modifiers.remove(.super)
        chord.modifiers.insert(.cmd)
        return chord
    }

    public var description: String {
        let names: [(Modifiers, String)] = [(.ctrl, "ctrl"), (.shift, "shift"), (.alt, "alt"), (.cmd, "cmd"), (.super, "super")]
        return (names.filter { modifiers.contains($0.0) }.map(\.1) + [Self.token(key)]).joined(separator: "+")
    }

    private static let named: [String: Character] = [
        "minus": "-", "comma": ",", "period": ".", "backtick": "`", "plus": "+", "ampersand": "&", "backslash": "\\",
    ]

    static func key(_ token: String) -> Key? {
        switch token {
        case "enter": return .enter
        case "tab": return .tab
        case "esc": return .esc
        case "space": return .space
        case "backspace": return .backspace
        case "delete": return .delete
        case "left": return .left
        case "right": return .right
        case "up": return .up
        case "down": return .down
        case "pageup": return .pageUp
        case "pagedown": return .pageDown
        case "home": return .home
        case "end": return .end
        default:
            if token.hasPrefix("f"), let n = Int(token.dropFirst()), (1...12).contains(n) { return .function(n) }
            if let c = named[token] { return .character(c) }
            if token.count == 1, let c = token.first { return .character(c) }
            return nil
        }
    }

    static func token(_ key: Key) -> String {
        switch key {
        case let .character(c): named.first { $0.value == c }?.key ?? String(c)
        case .enter: "enter"
        case .tab: "tab"
        case .esc: "esc"
        case .space: "space"
        case .backspace: "backspace"
        case .delete: "delete"
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        case .pageUp: "pageup"
        case .pageDown: "pagedown"
        case .home: "home"
        case .end: "end"
        case let .function(n): "f\(n)"
        }
    }
}

/// How a binding is triggered.
public enum KeyTrigger: Sendable, Hashable, Codable {
    /// Pressed directly.
    case direct(KeyChord)
    /// Pressed after the prefix chord (`prefix+<chord>`).
    case afterPrefix(KeyChord)
}

/// Every Herdr TUI action bindable in `[keys]` (herdr 0.9.5 `--default-config`).
/// Indexed actions carry their 1-based index (`1..9` ranges expand to one binding per index).
public enum HerdrAction: Sendable, Hashable, Codable {
    case help, settings, detach, reloadConfig, openNotificationTarget, workspacePicker, goto
    case newWorkspace, newWorktree, openWorktree, removeWorktree, renameWorkspace, closeWorkspace
    case previousWorkspace, nextWorkspace, switchWorkspace(Int)
    case previousAgent, nextAgent, focusAgent(Int)
    case remoteImagePaste
    case newTab, renameTab, previousTab, nextTab, moveTabPrevious, moveTabNext, switchTab(Int), closeTab
    case renamePane, editScrollback, clearPane
    case focusPaneLeft, focusPaneDown, focusPaneUp, focusPaneRight
    case cyclePaneNext, cyclePanePrevious, lastPane
    case splitVertical, splitHorizontal, closePane
    /// `zoom`, alias `fullscreen`.
    case zoom
    case resizeMode, resizePaneLeft, resizePaneDown, resizePaneUp, resizePaneRight
    case toggleSidebar
    case navigateWorkspaceUp, navigateWorkspaceDown
    case navigatePaneLeft, navigatePaneDown, navigatePaneUp, navigatePaneRight

    /// Non-indexed actions; indexed ones (`switchWorkspace`, `focusAgent`, `switchTab`) are listed by `indexedConfigKeys`.
    public static let simpleActions: [HerdrAction] = [
        .help, .settings, .detach, .reloadConfig, .openNotificationTarget, .workspacePicker, .goto,
        .newWorkspace, .newWorktree, .openWorktree, .removeWorktree, .renameWorkspace, .closeWorkspace,
        .previousWorkspace, .nextWorkspace, .previousAgent, .nextAgent, .remoteImagePaste,
        .newTab, .renameTab, .previousTab, .nextTab, .moveTabPrevious, .moveTabNext, .closeTab,
        .renamePane, .editScrollback, .clearPane, .focusPaneLeft, .focusPaneDown, .focusPaneUp, .focusPaneRight,
        .cyclePaneNext, .cyclePanePrevious, .lastPane, .splitVertical, .splitHorizontal, .closePane, .zoom,
        .resizeMode, .resizePaneLeft, .resizePaneDown, .resizePaneUp, .resizePaneRight, .toggleSidebar,
        .navigateWorkspaceUp, .navigateWorkspaceDown,
        .navigatePaneLeft, .navigatePaneDown, .navigatePaneUp, .navigatePaneRight,
    ]

    public static let indexedConfigKeys = ["switch_workspace", "focus_agent", "switch_tab"]

    /// Actions Herdr runs only inside navigate mode; their keys are not global shortcuts.
    public var isNavigateMode: Bool {
        switch self {
        case .navigateWorkspaceUp, .navigateWorkspaceDown, .navigatePaneLeft, .navigatePaneDown, .navigatePaneUp,
             .navigatePaneRight:
            true
        default: false
        }
    }

    /// 1-based index of an indexed action, nil for the others.
    public var index: Int? {
        switch self {
        case let .switchWorkspace(i), let .focusAgent(i), let .switchTab(i): i
        default: nil
        }
    }

    /// Key in the `[keys]` table of `config.toml`.
    public var configKey: String {
        switch self {
        case .switchWorkspace: return "switch_workspace"
        case .focusAgent: return "focus_agent"
        case .switchTab: return "switch_tab"
        default:
            // camelCase case name to snake_case.
            let name = String(describing: self)
            return name.reduce(into: "") { result, c in
                if c.isUppercase { result += "_" + c.lowercased() } else { result.append(c) }
            }
        }
    }

    /// Inverse of `configKey`; `index` applies to indexed actions. Accepts the `fullscreen` alias.
    public init?(configKey: String, index: Int? = nil) {
        switch (configKey, index) {
        case let ("switch_workspace", i?): self = .switchWorkspace(i)
        case let ("focus_agent", i?): self = .focusAgent(i)
        case let ("switch_tab", i?): self = .switchTab(i)
        case ("fullscreen", nil): self = .zoom
        case (_, nil):
            guard let action = Self.simpleActions.first(where: { $0.configKey == configKey }) else { return nil }
            self = action
        default: return nil
        }
    }
}

/// `[[keys.command]]` entry: a key that runs a command.
public struct KeyCommand: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable { case shell, pane, popup }

    /// Popup size along one axis: terminal cells or percent of the session.
    public enum Extent: Sendable, Hashable, Codable {
        case cells(Int)
        case percent(Int)
    }

    public var trigger: KeyTrigger
    public var kind: Kind
    public var command: String
    public var width: Extent?
    public var height: Extent?

    public init(trigger: KeyTrigger, kind: Kind, command: String, width: Extent? = nil, height: Extent? = nil) {
        self.trigger = trigger
        self.kind = kind
        self.command = command
        self.width = width
        self.height = height
    }
}

/// Problem found while resolving a keymap, shown to the user.
public struct KeymapDiagnostic: Sendable, Hashable, Codable, CustomStringConvertible {
    public enum Severity: String, Sendable, Hashable, Codable {
        /// The keymap applies, except for the named entry, which keeps its default; or a side condition such as
        /// outdated embedded defaults.
        case warning
        /// The config was not applied at all (TOML syntax error); the keymap is the last valid one. Worth a banner.
        case error
    }

    public var severity: Severity
    public var message: String

    public init(_ severity: Severity, _ message: String) {
        self.severity = severity
        self.message = message
    }

    public var description: String { message }
}

/// Resolved Herdr key bindings: defaults merged with the user `[keys]` table.
/// Parsing and merge rules: `Keymap(configTOML:keepingOnSyntaxError:)`.
public struct Keymap: Sendable, Hashable, Codable {
    public var prefix: KeyChord
    /// Every trigger per action in config order; unbound actions have no entry.
    public var bindings: [HerdrAction: [KeyTrigger]]
    public var commands: [KeyCommand]
    /// Problems with the user config or the defaults, in the order found.
    public var issues: [KeymapDiagnostic]

    public init(
        prefix: KeyChord, bindings: [HerdrAction: [KeyTrigger]] = [:], commands: [KeyCommand] = [],
        issues: [KeymapDiagnostic] = []
    ) {
        self.prefix = prefix
        self.bindings = bindings
        self.commands = commands
        self.issues = issues
    }

    /// Messages of `issues`, in order.
    public var diagnostics: [String] { issues.map(\.message) }

    /// The first issue of severity `.error`: the config was not applied.
    public var error: KeymapDiagnostic? { issues.first { $0.severity == .error } }

    /// The action a trigger runs, if any. When several actions share a trigger, the result is unspecified.
    public func action(for trigger: KeyTrigger) -> HerdrAction? {
        bindings.first { $0.value.contains(trigger) }?.key
    }
}

/// Failure of a keymap operation.
public enum KeymapError: Error, Sendable, Hashable, LocalizedError {
    case io(path: String, reason: String)
    case notImplemented(String)

    public var errorDescription: String? {
        switch self {
        case let .io(path, reason): "Cannot read \(path): \(reason)"
        case let .notImplemented(detail): "Not implemented yet: \(detail)"
        }
    }
}

/// Current Herdr keymap with live updates.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `keymaps()` returns a new stream per call. The first element is the current keymap; later elements follow
///   changes of the config file, each a complete `Keymap`. Elements repeat only on change.
/// - Parse problems do not fail the stream: they appear in `Keymap.issues`. A broken entry keeps its default
///   (`.warning`); a TOML syntax error keeps the last keymap that parsed, or the Herdr defaults before any did
///   (`.error`).
/// - The stream fails only when the config exists and cannot be read (`KeymapError.io`).
/// - Runs until the consumer cancels.
public protocol KeymapSource: Sendable {
    func keymaps() -> AsyncThrowingStream<Keymap, Error>
}
