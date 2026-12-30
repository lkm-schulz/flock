import FileStoreKit
import Foundation

/// sRGB color with alpha, components 0...1.
public struct RGBAColor: Sendable, Hashable, Codable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `0xRRGGBB`.
    public init(hex: UInt32, alpha: Double = 1) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255, alpha: alpha
        )
    }
}

/// Colors for one appearance.
public struct ThemePalette: Sendable, Hashable, Codable {
    public var background: RGBAColor
    public var foreground: RGBAColor
    public var accent: RGBAColor

    public init(background: RGBAColor, foreground: RGBAColor, accent: RGBAColor) {
        self.background = background
        self.foreground = foreground
        self.accent = accent
    }
}

/// A color for each appearance.
public struct AdaptiveColor: Sendable, Hashable, Codable {
    public var light: RGBAColor
    public var dark: RGBAColor

    public init(light: RGBAColor, dark: RGBAColor) {
        self.light = light
        self.dark = dark
    }

    /// The color for a dark or light color scheme.
    public func color(dark isDark: Bool) -> RGBAColor { isDark ? dark : light }

    /// Orange readable on light and dark backgrounds: contrast at least 4.5:1 on white and on near-black.
    public static let orange = AdaptiveColor(light: RGBAColor(hex: 0xC2410C), dark: RGBAColor(hex: 0xFFA657))

    /// `0xRRGGBB` for each appearance.
    public init(light: UInt32, dark: UInt32) {
        self.init(light: RGBAColor(hex: light), dark: RGBAColor(hex: dark))
    }
}

/// A font: family name (nil means the system font, or the system monospaced font for code) and size in points.
public struct FontSpec: Sendable, Hashable, Codable {
    /// Sizes the app offers, in points.
    public static let sizeRange: ClosedRange<Double> = 9...32

    public var family: String?
    public var size: Double

    public init(family: String? = nil, size: Double) {
        self.family = family
        self.size = size
    }
}

/// Look of the app. UI code resolves the palette by the effective color scheme (see `appearance`).
public struct Theme: Sendable, Hashable, Codable {
    /// Color scheme the app window uses.
    public enum Appearance: String, Sendable, Hashable, Codable, CaseIterable {
        /// Follow the system light/dark setting.
        case system
        case light
        case dark
    }

    public var name: String
    public var light: ThemePalette
    public var dark: ThemePalette
    public var bodyFont: FontSpec
    public var codeFont: FontSpec
    /// Extra points between lines of body text.
    public var lineSpacing: Double
    public var appearance: Appearance
    /// When true, UI code uses system colors (window background, label, control accent) and ignores the palettes;
    /// the palettes then hold approximations for places without a system color.
    public var usesSystemColors: Bool
    /// Opacity of the background of main windows, clamped to `backgroundOpacityRange`; text and controls stay opaque.
    public var backgroundOpacity: Double {
        didSet { backgroundOpacity = Self.clampedOpacity(backgroundOpacity) }
    }
    /// Blur of what shows behind a translucent main window; no effect at full opacity.
    public var backgroundBlur: Bool
    /// Text color of inline code spans in rendered Markdown while `colorInlineCode` is on.
    /// Applies with `usesSystemColors` too. Code blocks keep their syntax colors.
    public var inlineCode: AdaptiveColor
    /// True: inline code takes `inlineCode`; false: the body text color. A preference, not part of a preset.
    public var colorInlineCode: Bool

    /// Allowed `backgroundOpacity` values.
    public static let backgroundOpacityRange: ClosedRange<Double> = 0.5...1

    public init(
        name: String, light: ThemePalette, dark: ThemePalette, bodyFont: FontSpec, codeFont: FontSpec,
        lineSpacing: Double, appearance: Appearance = .system, usesSystemColors: Bool = false,
        backgroundOpacity: Double = 1, backgroundBlur: Bool = true, inlineCode: AdaptiveColor = .orange,
        colorInlineCode: Bool = false
    ) {
        self.name = name
        self.light = light
        self.dark = dark
        self.bodyFont = bodyFont
        self.codeFont = codeFont
        self.lineSpacing = lineSpacing
        self.appearance = appearance
        self.usesSystemColors = usesSystemColors
        self.backgroundOpacity = Self.clampedOpacity(backgroundOpacity)
        self.backgroundBlur = backgroundBlur
        self.inlineCode = inlineCode
        self.colorInlineCode = colorInlineCode
    }

    /// True when main windows let the desktop show through.
    public var isTranslucent: Bool { backgroundOpacity < 1 }

    /// This theme with the preferences of `other`: appearance, font sizes, background opacity and blur, and
    /// `colorInlineCode`. Presets define colors, font families and line spacing only, so choosing or comparing a preset
    /// keeps the preferences the user chose.
    public func withPreferences(of other: Theme) -> Theme {
        var theme = withFontSizes(of: other)
        theme.appearance = other.appearance
        theme.backgroundOpacity = other.backgroundOpacity
        theme.backgroundBlur = other.backgroundBlur
        theme.colorInlineCode = other.colorInlineCode
        return theme
    }

    /// This theme with the body and code font `points` larger, so their difference stays; nil when either size would
    /// leave `FontSpec.sizeRange`.
    public func resizingFonts(by points: Double) -> Theme? {
        var theme = self
        theme.bodyFont.size += points
        theme.codeFont.size += points
        return [theme.bodyFont, theme.codeFont].allSatisfy { FontSpec.sizeRange.contains($0.size) } ? theme : nil
    }

    /// This theme with the font sizes of `other`.
    public func withFontSizes(of other: Theme) -> Theme {
        var theme = self
        theme.bodyFont.size = other.bodyFont.size
        theme.codeFont.size = other.codeFont.size
        return theme
    }

    /// This theme, named "Custom" when it carries the name of one of `presets` but no longer matches its definition.
    /// Preferences are no part of a preset, so changing them keeps the name.
    public func renamedIfCustomized(from presets: [Theme]) -> Theme {
        guard let preset = presets.first(where: { $0.name == name }), withPreferences(of: preset) != preset else { return self }
        var theme = self
        theme.name = "Custom"
        return theme
    }

    private static func clampedOpacity(_ value: Double) -> Double {
        value.isNaN ? 1 : min(max(value, backgroundOpacityRange.lowerBound), backgroundOpacityRange.upperBound)
    }

    /// The palette for a dark or light color scheme.
    public func palette(dark isDark: Bool) -> ThemePalette { isDark ? dark : light }

    private enum CodingKeys: String, CodingKey {
        case name, light, dark, bodyFont, codeFont, lineSpacing, appearance, usesSystemColors, backgroundOpacity
        case backgroundBlur, inlineCode, colorInlineCode
    }

    // Files saved before `appearance`, `usesSystemColors`, `backgroundOpacity` and `backgroundBlur` existed decode with
    // their defaults. Without `inlineCode`, the color comes from the preset of the same name, else orange. Files saved
    // before `colorInlineCode` existed held `inlineCode` only while inline code was colored.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .name)
        let inlineCode = try container.decodeIfPresent(AdaptiveColor.self, forKey: .inlineCode)
        self.init(
            name: name,
            light: try container.decode(ThemePalette.self, forKey: .light),
            dark: try container.decode(ThemePalette.self, forKey: .dark),
            bodyFont: try container.decode(FontSpec.self, forKey: .bodyFont),
            codeFont: try container.decode(FontSpec.self, forKey: .codeFont),
            lineSpacing: try container.decode(Double.self, forKey: .lineSpacing),
            appearance: try container.decodeIfPresent(Appearance.self, forKey: .appearance) ?? .system,
            usesSystemColors: try container.decodeIfPresent(Bool.self, forKey: .usesSystemColors) ?? false,
            backgroundOpacity: try container.decodeIfPresent(Double.self, forKey: .backgroundOpacity) ?? 1,
            backgroundBlur: try container.decodeIfPresent(Bool.self, forKey: .backgroundBlur) ?? true,
            inlineCode: inlineCode ?? Self.presets.first { $0.name == name }?.inlineCode ?? .orange,
            colorInlineCode: try container.decodeIfPresent(Bool.self, forKey: .colorInlineCode) ?? (inlineCode != nil)
        )
    }

    /// The System preset.
    public static let `default` = Theme.system
}

// MARK: - Presets

extension Theme {
    /// Built-in themes in menu order.
    public static let presets: [Theme] = [.system, .vesper, .paper, .fjord, .sage]

    /// System colors and fonts; the palettes approximate the macOS 26 window background, label and blue accent.
    public static let system = Theme(
        name: "System",
        light: ThemePalette(background: RGBAColor(hex: 0xFFFFFF), foreground: RGBAColor(hex: 0x1D1D1F), accent: RGBAColor(hex: 0x0088FF)),
        dark: ThemePalette(background: RGBAColor(hex: 0x1E1E1E), foreground: RGBAColor(hex: 0xECECEC), accent: RGBAColor(hex: 0x0091FF)),
        bodyFont: FontSpec(size: 14), codeFont: FontSpec(size: 13), lineSpacing: 3, usesSystemColors: true,
        inlineCode: .orange
    )

    public static let flock: Theme = {
        var theme = Theme.system
        theme.name = "Flock"
        theme.usesSystemColors = false
        theme.dark.background = RGBAColor(hex: 0x010101)
        theme.dark.accent = theme.light.accent
        theme.backgroundOpacity = 0.66
        theme.colorInlineCode = true
        return theme
    }()

    /// Matches the Herdr `vesper` theme: near-black with a warm peach accent. The light variant keeps the accent hue.
    public static let vesper = Theme(
        name: "Vesper",
        light: ThemePalette(background: RGBAColor(hex: 0xF7F5F2), foreground: RGBAColor(hex: 0x101010), accent: RGBAColor(hex: 0xB0662E)),
        dark: ThemePalette(background: RGBAColor(hex: 0x101010), foreground: RGBAColor(hex: 0xEDEDED), accent: RGBAColor(hex: 0xFFC799)),
        bodyFont: FontSpec(size: 14), codeFont: FontSpec(size: 13), lineSpacing: 3,
        inlineCode: AdaptiveColor(light: 0x1A6B59, dark: 0x99FFE4)
    )

    /// Warm paper and ink, a serif body for long reading.
    public static let paper = Theme(
        name: "Paper",
        light: ThemePalette(background: RGBAColor(hex: 0xFBF8F1), foreground: RGBAColor(hex: 0x2B2722), accent: RGBAColor(hex: 0x9A5B2F)),
        dark: ThemePalette(background: RGBAColor(hex: 0x22201C), foreground: RGBAColor(hex: 0xE6DFD3), accent: RGBAColor(hex: 0xD49A6A)),
        bodyFont: FontSpec(family: "New York", size: 15), codeFont: FontSpec(size: 13), lineSpacing: 4,
        inlineCode: AdaptiveColor(light: 0xA3392B, dark: 0xE8907E)
    )

    /// Cool blue-grey with a muted frost accent.
    public static let fjord = Theme(
        name: "Fjord",
        light: ThemePalette(background: RGBAColor(hex: 0xF4F6F8), foreground: RGBAColor(hex: 0x2E3440), accent: RGBAColor(hex: 0x4C6E9A)),
        dark: ThemePalette(background: RGBAColor(hex: 0x262B33), foreground: RGBAColor(hex: 0xD8DEE9), accent: RGBAColor(hex: 0x88A9C9)),
        bodyFont: FontSpec(size: 14), codeFont: FontSpec(size: 13), lineSpacing: 3,
        inlineCode: AdaptiveColor(light: 0x84507A, dark: 0xC9A0C2)
    )

    /// Soft green-grey with a moss accent.
    public static let sage = Theme(
        name: "Sage",
        light: ThemePalette(background: RGBAColor(hex: 0xF5F7F2), foreground: RGBAColor(hex: 0x2A302A), accent: RGBAColor(hex: 0x587A4F)),
        dark: ThemePalette(background: RGBAColor(hex: 0x1F231F), foreground: RGBAColor(hex: 0xDCE3D8), accent: RGBAColor(hex: 0x9CC28E)),
        bodyFont: FontSpec(size: 14), codeFont: FontSpec(size: 13), lineSpacing: 3,
        inlineCode: AdaptiveColor(light: 0xA0522D, dark: 0xE0A880)
    )
}

/// Failure of a theme operation.
public enum ThemeError: Error, Sendable, Hashable, LocalizedError {
    case io(path: String, reason: String)
    /// The theme file exists but cannot be read or decoded; `backupPath` keeps a copy before the next save.
    case unreadable(path: String, reason: String, backupPath: String)

    public var errorDescription: String? {
        switch self {
        case let .io(path, reason): "Cannot access \(path): \(reason)"
        case let .unreadable(path, reason, backupPath):
            "Cannot read the theme at \(path): \(reason). Saving a theme moves the file to \(backupPath)."
        }
    }
}

/// Theme in effect plus the problem with the stored theme, if any.
public struct ThemeState: Sendable, Hashable {
    /// Theme to show: the stored one, or while `error` is set the last one read (`ThemeStore.defaultTheme` before any).
    public var theme: Theme
    public var error: ThemeError?

    public init(theme: Theme, error: ThemeError? = nil) {
        self.theme = theme
        self.error = error
    }
}

/// Persisted current theme.
///
/// Contract:
/// - Isolation: implementations are `Sendable`.
/// - `states()` returns a new stream per call. The first element is the current state: the stored theme, or
///   `defaultTheme` when none is stored. Later elements follow `save` calls and external changes; consecutive elements
///   differ. A stored theme that cannot be read keeps the last theme the stream yielded and sets `error`
///   (`ThemeError.unreadable`); it is never replaced without a backup. Never fails.
/// - `themes()` is `states()` reduced to distinct themes.
/// - `save` persists the theme and returns after every live stream received it. An unreadable stored file moves to
///   its backup path first. Throws `ThemeError.io`.
public protocol ThemeStore: Sendable {
    var defaultTheme: Theme { get }
    func states() -> AsyncStream<ThemeState>
    func save(_ theme: Theme) async throws
}

public extension ThemeStore {
    var defaultTheme: Theme { .default }

    func themes() -> AsyncStream<Theme> {
        let states = states()
        return AsyncStream { continuation in
            let task = Task {
                var last: Theme?
                for await state in states where state.theme != last {
                    last = state.theme
                    continuation.yield(state.theme)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `ThemeStore` over a JSON file (default `~/Library/Application Support/HerdrView/theme.json`), on `JSONFileStore`.
public final class FileThemeStore: ThemeStore {
    public let defaultTheme: Theme
    public var url: URL { file.url }
    private let file: JSONFileStore<Theme>

    public init(
        url: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/HerdrView/theme.json"),
        defaultTheme: Theme = .default
    ) {
        self.defaultTheme = defaultTheme
        file = JSONFileStore(url: url, defaultValue: defaultTheme)
    }

    public func states() -> AsyncStream<ThemeState> {
        file.states { ThemeState(theme: $0.value, error: $0.error.map(ThemeError.init)) }
    }

    public func save(_ theme: Theme) async throws {
        do {
            try await file.save(theme)
        } catch {
            throw ThemeError(error)
        }
    }
}

extension ThemeError {
    init(_ error: FileStoreError) {
        switch error {
        case let .io(path, reason): self = .io(path: path, reason: reason)
        case let .unreadable(path, reason, backupPath): self = .unreadable(path: path, reason: reason, backupPath: backupPath)
        }
    }
}
