import SwiftUI
import ThemeKit

/// Typography a `MarkdownRenderer` applies. Colors come from the SwiftUI environment: `markdownTextColor` and
/// `markdownTextLevel` (set with `markdownForeground` and `markdownSecondary`), else the chat theme.
public struct MarkdownStyle: Sendable, Hashable {
    /// Body family; nil means the system font.
    public var fontFamily: String?
    public var fontSize: Double
    /// Monospaced family for code; nil means the system monospaced font.
    public var codeFamily: String?
    public var codeFontSize: Double
    /// Extra points between lines.
    public var lineSpacing: Double

    public init(
        fontFamily: String? = nil, fontSize: Double, codeFamily: String? = nil, codeFontSize: Double,
        lineSpacing: Double
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.codeFamily = codeFamily
        self.codeFontSize = codeFontSize
        self.lineSpacing = lineSpacing
    }

    public init(theme: ThemeKit.Theme) {
        self.init(
            fontFamily: theme.bodyFont.family, fontSize: theme.bodyFont.size, codeFamily: theme.codeFont.family,
            codeFontSize: theme.codeFont.size, lineSpacing: theme.lineSpacing
        )
    }

    public var bodyFont: Font { body(scaledBy: 1) }
    public var codeFont: Font { code(scaledBy: 1) }

    /// Body font at `factor` times the body size.
    public func body(scaledBy factor: Double, weight: Font.Weight = .regular) -> Font {
        let size = fontSize * factor
        let font: Font = fontFamily.map { Font.custom($0, size: size) } ?? Font.system(size: size)
        return font.weight(weight)
    }

    /// Code font at `factor` times the code size.
    public func code(scaledBy factor: Double) -> Font {
        let size = codeFontSize * factor
        return codeFamily.map { Font.custom($0, size: size) } ?? Font.system(size: size, design: .monospaced)
    }
}

/// Renders the Markdown body of chat messages (assistant text, user prompts, plans).
///
/// Contract:
/// - Isolation: `@MainActor`; called from `View.body`.
/// - `render` is pure and cheap enough to call on every body evaluation; it starts no work outside the returned
///   view's lifecycle. Parsing and asynchronous rendering (diagrams, math, highlighting) happen inside the returned view.
/// - Never fails: unsupported or malformed syntax renders as text.
/// - The returned view is at most as wide as proposed and grows vertically; its text is selectable. Text without
///   full-width blocks (code, tables, rules, diagrams) is only as wide as its longest line, so a bubble fits a short
///   message; callers that need the whole width add a frame.
/// - Text color follows `markdownTextColor` and `markdownTextLevel`, not `foregroundStyle`: callers changing the
///   color of rendered Markdown use `markdownForeground(_:)` or `markdownSecondary()`.
/// - `renderStreaming` renders text that grows by appends (a reply still streaming): the cost of one update stays
///   bounded by the end of the text, not its whole length. The view may break text selection and block layout at
///   points where `render` would not; callers show the text with `render` once it is final.
@MainActor
public protocol MarkdownRenderer {
    func render(_ markdown: String, style: MarkdownStyle) -> AnyView
    func renderStreaming(_ markdown: String, style: MarkdownStyle) -> AnyView
    /// Text that `render` shows and find can highlight, in reading order: without Markdown syntax, link targets, and the
    /// source of diagrams and display math.
    func searchText(_ markdown: String, style: MarkdownStyle) -> String
}

/// Hierarchical level of rendered Markdown text.
public enum MarkdownTextLevel: Sendable {
    case primary, secondary
}

extension EnvironmentValues {
    /// Base text color of rendered Markdown; nil: the chat theme foreground.
    /// AppKit text cannot read the SwiftUI `foregroundStyle`; set this where rendered Markdown gets a custom foreground.
    @Entry public var markdownTextColor: Color?
    /// Level of rendered Markdown text; set with `markdownSecondary()`.
    @Entry public var markdownTextLevel: MarkdownTextLevel = .primary
    /// True: inline code takes the text color instead of the chat theme inline code color, for text on a tinted
    /// background where the theme color may not be legible.
    @Entry public var markdownPlainInlineCode = false
}

public extension View {
    /// `foregroundStyle(.secondary)` for content that includes rendered Markdown.
    func markdownSecondary() -> some View {
        foregroundStyle(.secondary).environment(\.markdownTextLevel, .secondary)
    }

    /// `foregroundStyle(color)` for content that includes rendered Markdown.
    func markdownForeground(_ color: Color) -> some View {
        foregroundStyle(color).environment(\.markdownTextColor, color)
    }
}

/// `MarkdownRenderer` showing the source as plain text; for previews and as a fallback.
public struct PlainTextRenderer: MarkdownRenderer {
    public init() {}

    public func render(_ markdown: String, style: MarkdownStyle) -> AnyView {
        AnyView(
            Text(markdown).font(style.bodyFont).lineSpacing(style.lineSpacing)
        )
    }

    public func renderStreaming(_ markdown: String, style: MarkdownStyle) -> AnyView { render(markdown, style: style) }

    public func searchText(_ markdown: String, style: MarkdownStyle) -> String { markdown }
}
