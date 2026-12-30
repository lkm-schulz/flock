import Foundation
import TOMLDecoder

/// Notification settings of terminal Herdr (`[ui.toast]` and `[ui.sound]` of `~/.config/herdr/config.toml`), which
/// HerdrView follows where it has no setting of its own.
///
/// Rules (as Herdr 0.9.5 applies them):
/// - `delay_seconds` defaults to 1.
/// - Sound paths resolve relative to the directory of the config file; `done_path` overrides `path` for finished
///   alerts, `request_path` for needs-attention alerts.
/// - A missing file, a file that does not parse, or a value of the wrong type yields the defaults for that file:
///   HerdrView keeps notifying with its own defaults rather than failing.
public struct HerdrNotificationConfig: Sendable, Hashable {
    public var delaySeconds: TimeInterval
    /// `[ui.sound] enabled`, default true.
    public var soundEnabled: Bool
    public var soundFile: URL?
    public var finishedSoundFile: URL?
    public var attentionSoundFile: URL?

    public static let defaultURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/herdr/config.toml")

    public init(
        delaySeconds: TimeInterval = 1, soundEnabled: Bool = true, soundFile: URL? = nil, finishedSoundFile: URL? = nil,
        attentionSoundFile: URL? = nil
    ) {
        self.delaySeconds = delaySeconds
        self.soundEnabled = soundEnabled
        self.soundFile = soundFile
        self.finishedSoundFile = finishedSoundFile
        self.attentionSoundFile = attentionSoundFile
    }

    /// Settings in `toml`, with sound paths relative to `directory`.
    public init(toml: String, directory: URL) {
        guard let root = try? TOMLDecoder().decode(Root.self, from: toml) else {
            self.init()
            return
        }
        func resolve(_ path: String?) -> URL? {
            guard let path, !path.isEmpty else { return nil }
            let expanded = (path as NSString).expandingTildeInPath
            return expanded.hasPrefix("/") ? URL(filePath: expanded) : directory.appending(path: expanded)
        }
        let sound = root.ui?.sound
        self.init(
            delaySeconds: root.ui?.toast?.delaySeconds.map(TimeInterval.init) ?? 1,
            soundEnabled: sound?.enabled ?? true,
            soundFile: resolve(sound?.path),
            finishedSoundFile: resolve(sound?.donePath),
            attentionSoundFile: resolve(sound?.requestPath)
        )
    }

    /// Settings of the config file at `url`; defaults when the file is missing or unreadable.
    public static func load(_ url: URL = defaultURL) -> HerdrNotificationConfig {
        guard let data = try? Data(contentsOf: url) else { return HerdrNotificationConfig() }
        return HerdrNotificationConfig(toml: String(decoding: data, as: UTF8.self), directory: url.deletingLastPathComponent())
    }

    /// Sound file Herdr plays for `kind`; nil when the config names none.
    public func soundFile(for kind: AgentAlertKind) -> URL? {
        switch kind {
        case .finished: finishedSoundFile ?? soundFile
        case .needsAttention: attentionSoundFile ?? soundFile
        }
    }

    private struct Root: Decodable {
        var ui: UI?
    }

    private struct UI: Decodable {
        var toast: Toast?
        var sound: Sound?
    }

    private struct Toast: Decodable {
        var delaySeconds: Int?
        enum CodingKeys: String, CodingKey { case delaySeconds = "delay_seconds" }
    }

    private struct Sound: Decodable {
        var enabled: Bool?
        var path: String?
        var donePath: String?
        var requestPath: String?
        enum CodingKeys: String, CodingKey { case enabled, path, donePath = "done_path", requestPath = "request_path" }
    }
}

/// Sound of one alert, played by the system with the notification.
public enum AlertSound: Sendable, Hashable {
    /// A sound shipped in the app bundle, by file name without extension.
    case bundled(String)
    /// The system alert sound.
    case system

    /// Sound for `kind`: the bundled sound the user picked in HerdrView, else the bundled sound named like the Herdr
    /// sound file for `kind` (`sounds/Heart.mp3` gives `Heart`), else `.system`. Names outside `bundled` are skipped.
    public static func resolve(
        _ kind: AgentAlertKind, userChoice: String?, herdr: HerdrNotificationConfig?, bundled: Set<String>
    ) -> AlertSound {
        let herdrName = herdr?.soundFile(for: kind)?.deletingPathExtension().lastPathComponent
        if let name = [userChoice, herdrName].compactMap({ $0 }).first(where: bundled.contains) { return .bundled(name) }
        return .system
    }
}
