import AppKit
import SwiftMath

/// LaTeX rendered by SwiftMath into template images, so SwiftUI tints them with the foreground colour.
/// LaTeX that SwiftMath cannot parse renders as its monospaced source.
@MainActor
enum MathImages {
    struct Rendered {
        var image: NSImage
        /// Points below the baseline; inline math shifts down by this much.
        var descent: CGFloat
    }

    private struct Key: Hashable {
        var latex: String
        var fontSize: CGFloat
        var display: Bool
    }

    private static var cache: [Key: Rendered] = [:]

    static func render(_ latex: String, fontSize: CGFloat, display: Bool) -> Rendered {
        let key = Key(latex: latex, fontSize: fontSize, display: display)
        if let cached = cache[key] { return cached }
        var math = MathImage(
            latex: latex, fontSize: fontSize, textColor: .black, labelMode: display ? .display : .text,
            textAlignment: .left
        )
        // Latin Modern hairlines read dimmer than the system body font; Fira Math matches its stroke weight.
        math.font = .firaFont
        let (error, image, layout) = math.asImage()
        let rendered = if error == nil, let image {
            Rendered(image: image, descent: layout?.descent ?? 0)
        } else {
            source(latex, fontSize: fontSize)
        }
        rendered.image.isTemplate = true
        // Bounded: chat math repeats little, so dropping everything at the limit costs one re-render per formula.
        if cache.count > 2000 {
            cache.removeAll()
            // Tints are keyed by image identity, which a new image may reuse.
            tints.removeAll()
        }
        cache[key] = rendered
        return rendered
    }

    private struct TintKey: Hashable {
        var image: ObjectIdentifier
        var color: NSColor
    }

    private static var tints: [TintKey: NSImage] = [:]

    /// `image` filled with `color`, for AppKit text where template images are not tinted.
    static func tinted(_ image: NSImage, color: NSColor) -> NSImage {
        let key = TintKey(image: ObjectIdentifier(image), color: color)
        if let cached = tints[key] { return cached }
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        if tints.count > 2000 { tints.removeAll() }
        tints[key] = tinted
        return tinted
    }

    private static func source(_ latex: String, fontSize: CGFloat) -> Rendered {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize * 0.85, weight: .regular)
        let text = NSAttributedString(string: latex, attributes: [.font: font, .foregroundColor: NSColor.black])
        let size = text.size()
        let image = NSImage(size: size, flipped: false) { _ in
            text.draw(at: .zero)
            return true
        }
        return Rendered(image: image, descent: -font.descender)
    }
}
