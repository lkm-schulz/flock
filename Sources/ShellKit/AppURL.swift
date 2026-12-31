import Foundation
import HerdrKit

/// Pane of the Settings window, addressable by a `herdrview://settings?tab=` link.
public enum SettingsTab: String, Sendable, Hashable, CaseIterable {
    case general, appearance, statusline, shortcuts
    case chatKeys = "chat-keys"
    case notifications, integrations, storage
    case claude, codex, antigravity

    /// Panes of one agent each, in Flock only.
    public static let agents: [Self] = [.claude, .codex, .antigravity]
}

/// A `herdrview://` link: opens panes, splits or Settings from outside the app (`open 'herdrview://...'`).
///
/// Grammar (pane ids as Herdr prints them, e.g. `w1:p2`; `:` may be percent-encoded):
/// - `herdrview://open?pane=<id>`: shows the pane, focusing a window that already shows it.
/// - `herdrview://split?panes=<id>,<id>[&mode=chat|terminal,...]`: new window with one split per pane;
///   `mode` lists one mode per pane, missing entries are `chat`.
/// - `herdrview://settings[?tab=general|appearance|statusline|shortcuts|chat-keys|notifications|integrations]`; `flock://` links also take
///   `storage|claude|codex|antigravity`.
public enum AppURL: Sendable, Hashable {
    case open(PaneID)
    case workspace(WorkspaceID, from: PaneID?)
    case launch(PaneID, from: PaneID)
    case split([SplitRequest])
    case settings(SettingsTab?)

    public static let scheme = "herdrview"

    /// One column requested by a `split` link.
    public struct SplitRequest: Sendable, Hashable {
        public var pane: PaneID
        public var mode: SplitMode

        public init(pane: PaneID, mode: SplitMode = .chat) {
            self.pane = pane
            self.mode = mode
        }
    }

    /// Parses `url`; throws `AppURLError` naming the defect. The action is the host (`herdrview://open`) or, for
    /// the host-less form `herdrview:open`, the first path component.
    public init(_ url: URL, flock: Bool = false) throws(AppURLError) {
        try self.init(url, flock: flock, installation: .current)
    }

    package init(_ url: URL, flock: Bool, installation: FlockInstallation) throws(AppURLError) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == (flock ? installation.scheme : Self.scheme)
        else { throw .notAppURL(url.absoluteString) }
        let action = (components.host?.isEmpty == false ? components.host : components.path.split(separator: "/").first.map(String.init))?
            .lowercased() ?? ""
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }

        func paneID(_ value: String) throws(AppURLError) -> PaneID {
            guard flock else { return PaneID(rawValue: value) }
            let id = value.hasPrefix("Flock/") ? String(value.dropFirst(6)) : value
            guard let uuid = UUID(uuidString: id) else { throw .invalidValue("session", value) }
            return PaneID(rawValue: "Flock/" + uuid.uuidString)
        }

        switch action {
        case "workspace" where flock:
            guard let id = UUID(uuidString: url.lastPathComponent) else {
                throw .invalidValue("workspace", url.lastPathComponent)
            }
            let source: PaneID? = if let value = query["from"] { try paneID(value) } else { nil }
            self = .workspace(WorkspaceID(rawValue: "Flock/" + id.uuidString), from: source)
        case "session" where flock:
            let session = try paneID(url.lastPathComponent)
            if let source = query["from"] {
                self = .launch(session, from: try paneID(source))
            } else {
                self = .open(session)
            }
        case "open":
            guard let pane = query["pane"].flatMap(Self.paneID) else { throw .missingParameter("pane") }
            self = .open(try paneID(pane.rawValue))
        case "split":
            let panes = try Self.list(query["panes"]).map(paneID)
            guard !panes.isEmpty else { throw .missingParameter("panes") }
            let modes = try Self.list(query["mode"]).map { raw throws(AppURLError) in
                guard let mode = SplitMode(rawValue: raw.lowercased()) else { throw .invalidValue("mode", raw) }
                return mode
            }
            guard modes.count <= panes.count else { throw .invalidValue("mode", query["mode"] ?? "") }
            self = .split(panes.enumerated().map { index, pane in
                SplitRequest(pane: pane, mode: !flock && index < modes.count ? modes[index] : .chat)
            })
        case "settings":
            guard let raw = query["tab"], !raw.isEmpty else {
                self = .settings(nil)
                return
            }
            guard let tab = SettingsTab(rawValue: raw.lowercased()),
                  flock || (tab != .storage && !SettingsTab.agents.contains(tab)) else { throw .invalidValue("tab", raw) }
            self = .settings(tab)
        default:
            throw .unknownAction(action)
        }
    }

    private static func list(_ value: String?) -> [String] {
        (value ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func paneID(_ raw: String) -> PaneID? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : PaneID(rawValue: trimmed)
    }
}

public enum AppURLError: Error, Sendable, Hashable, LocalizedError {
    case notAppURL(String)
    case unknownAction(String)
    case missingParameter(String)
    case invalidValue(String, String)

    public var errorDescription: String? {
        switch self {
        case let .notAppURL(url): "“\(url)” is not a supported app link."
        case let .unknownAction(action): "Unknown link action “\(action)”; expected open, split or settings."
        case let .missingParameter(name): "The link has no “\(name)” value."
        case let .invalidValue(name, value): "“\(value)” is not a valid “\(name)” value."
        }
    }
}
