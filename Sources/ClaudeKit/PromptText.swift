import AgentKit
import Foundation

public extension UserPrompt {
    /// `text` as Claude Code records it; `pasted_content` tags split it into parts (`PromptText.parts`).
    init(text: String, imagePaths: [String] = [], images: [InlineImage] = []) {
        self.init(parts: PromptText.parts(text), imagePaths: imagePaths, images: images)
    }
}

/// Markup Claude Code adds to recorded prompt text.
///
/// Claude Code 2.1.326 records pasted text between `<pasted_content id="7d19">` and `</pasted_content id="7d19">` lines
/// (older versions without `id`), an attached image as an `[Image #N]` placeholder and the source of a pasted image
/// file as `[Image: source: <path>]`. A prompt sent through Herdr arrives as one paste, so its whole text is wrapped.
public enum PromptText {
    /// Typed and pasted parts of `text`, in order. Pasted text keeps its indentation and loses only the line breaks
    /// that frame the tags; typed text is trimmed, and empty typed parts are dropped. An opening tag without a closing
    /// tag is typed text.
    public static func parts(_ text: String) -> [PromptPart] {
        var parts: [PromptPart] = []
        var rest = Substring(text)
        func addTyped(_ text: Substring) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append(.typed(trimmed)) }
        }
        while let open = rest.firstMatch(of: openTag),
              let close = rest[open.range.upperBound...].firstMatch(of: closeTag) {
            addTyped(rest[..<open.range.lowerBound])
            let pasted = rest[open.range.upperBound..<close.range.lowerBound].trimmingCharacters(in: .newlines)
            if !pasted.isEmpty { parts.append(.pasted(pasted)) }
            rest = rest[close.range.upperBound...]
        }
        addTyped(rest)
        return parts
    }

    /// Text of `parts`, parts separated by a blank line.
    public static func joined(_ parts: [PromptPart]) -> String { UserPrompt.joined(parts) }

    /// `text` for comparing a draft with its record: `pasted_content` tags, image placeholders and image source
    /// markers removed, whitespace runs collapsed to one space.
    public static func normalized(_ text: String) -> String {
        text.replacing(openTag, with: " ").replacing(closeTag, with: " ")
            .replacing(imagePlaceholder, with: " ").replacing(imageSource, with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `text` without `[Image #N]` placeholders, trimmed.
    static func removingImagePlaceholders(_ text: String) -> String {
        text.replacing(imagePlaceholder, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated(unsafe) private static let openTag = /<pasted_content(?: id="[^"]*")?>/
    nonisolated(unsafe) private static let closeTag = /<\/pasted_content(?: id="[^"]*")?>/
    nonisolated(unsafe) private static let imagePlaceholder = /\[Image #\d+\]/
    nonisolated(unsafe) private static let imageSource = /\[Image: source: [^\]]*\]/
}
