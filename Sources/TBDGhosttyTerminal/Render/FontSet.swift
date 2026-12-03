// Adapted from tkzmux c961533 Sources/TkzTerminalRender/FontSet.swift (MIT, see LICENSE-tkzmux.txt). Takes an NSFont; no bundled faces.
// FontSet — CoreText font resolution for the terminal grid.
//
// TBD bundles no fonts: the caller hands in the `NSFont` it already shows terminals in, and this
// builds that face plus its bold, italic and bold-italic siblings at device-pixel size.
//
// Each style is drawn in the family's own face for it where the family has one. Bold is drawn
// heavier than the face it would otherwise be: in the family's bold face, or, where the family has
// nothing heavier, as a fake bold, as iTerm2 draws it. A fake bold draws each glyph twice, the
// second time `fakeBoldShift` device pixels to the right (`GlyphRasterizer` does the drawing). That
// holds whether or not the face is bold itself, so a bold face chosen as the terminal's font, which
// has nothing heavier, draws its bold text as a fake bold, and bold still stands out from regular.
// Italic is never faked: a family with no italic face draws italic upright. Bold italic takes the
// family's bold-italic face, else its bold face, upright, else its italic face as a fake bold, else
// the regular face as a fake bold. Monaco, TBD's default font, has only a regular face, so all four
// of its styles are that face, and its bold and bold italic are fake bolds. Menlo Bold as the
// terminal's font draws bold as a fake bold of itself, italic in Menlo Bold Italic, and bold italic
// as a fake bold of Menlo Bold Italic.

import AppKit
import CoreText
import Foundation

/// The four faces a terminal draws with.
enum FontStyle: UInt8, CaseIterable, Sendable, Hashable {
    case regular, bold, italic, boldItalic

    var isBold: Bool { self == .bold || self == .boldItalic }
    var isItalic: Bool { self == .italic || self == .boldItalic }

    init(bold: Bool, italic: Bool) {
        switch (bold, italic) {
        case (false, false): self = .regular
        case (true, false): self = .bold
        case (false, true): self = .italic
        case (true, true): self = .boldItalic
        }
    }

    /// The traits of this style's own face, which `NSFontManager` is asked to add to the regular
    /// face.
    var fontTraitMask: NSFontTraitMask {
        var mask: NSFontTraitMask = []
        if isBold { mask.insert(.boldFontMask) }
        if isItalic { mask.insert(.italicFontMask) }
        return mask
    }
}

/// A resolved family of faces at one point size and backing scale.
///
/// Not `Sendable`: `CTFont` is a CoreFoundation type without concurrency guarantees. The renderer
/// owns one `FontSet` on the main thread; tests create their own.
final class FontSet {
    /// The family of the font that was handed in.
    let resolvedFamily: String
    /// Point size in *points* (not device pixels).
    let pointSize: CGFloat
    /// Backing scale (2.0 on Retina).
    let scale: CGFloat
    /// Point size the `CTFont`s are actually built at: `pointSize * scale`, so rasterization is
    /// pixel-exact and every metric is already in device pixels.
    let pixelSize: CGFloat
    /// How far right, in device pixels, a fake bold's second draw lands (see `drawsFakeBold`): half
    /// a point on a Retina screen, which is one pixel at 2x. At 1x it is zero, and the second draw
    /// lands on the first, which darkens the glyph's anti-aliased edges and widens nothing.
    let fakeBoldShift: CGFloat

    private let faces: [FontStyle: CTFont]
    private let regular: CTFont
    private let fakeBoldStyles: Set<FontStyle>
    /// CTFont construction goes through one XPC connection; keep every construction on one side
    /// of this lock. `TerminalCellGeometry` builds its face under it too.
    static let coreTextLock = NSLock()

    /// Per-scalar fallback cache: scalar+style → the font CoreText picked for it.
    private var fallbackCache: [FallbackKey: CTFont] = [:]
    private var colorFontCache: [String: Bool] = [:]

    private struct FallbackKey: Hashable {
        let scalar: UInt32
        let style: FontStyle
    }

    // MARK: - Init

    /// Main actor only, because the faces come from `NSFontManager`, an AppKit object.
    ///
    /// - Parameters:
    ///   - font: the regular face, at the point size terminals are shown in.
    ///   - scale: backing scale factor; faces are built at `font.pointSize * scale`.
    @MainActor
    init(font: NSFont, scale: CGFloat) {
        let pointSize = max(font.pointSize, 1)
        let scale = max(scale, 1)
        self.pointSize = pointSize
        self.scale = scale
        let pixelSize = pointSize * scale
        self.pixelSize = pixelSize
        self.fakeBoldShift = scale > 1 ? 0.5 * scale : 0

        FontSet.coreTextLock.lock()
        let base = CTFontCreateCopyWithAttributes(font as CTFont, pixelSize, nil, nil)
        var faces: [FontStyle: CTFont] = [.regular: base]
        var fakeBoldStyles: Set<FontStyle> = []
        for style in FontStyle.allCases where style != .regular {
            let choice = FontSet.face(for: style, of: font)
            faces[style] = CTFontCreateCopyWithAttributes(choice.face as CTFont, pixelSize, nil, nil)
            if choice.fakeBold { fakeBoldStyles.insert(style) }
        }
        let family = CTFontCopyFamilyName(base) as String
        FontSet.coreTextLock.unlock()

        self.resolvedFamily = family
        self.regular = base
        self.faces = faces
        self.fakeBoldStyles = fakeBoldStyles
    }

    /// The face `style` is drawn in, and whether it is a fake bold, in the order the file header
    /// gives: the family's own face for the style; for bold italic, its bold face; otherwise the
    /// nearest face it has, made bold by drawing twice when bold is wanted. A bold style with no
    /// heavier face is a fake bold even where its face is bold already, as for a bold face chosen
    /// as the terminal's regular font.
    @MainActor
    private static func face(for style: FontStyle, of font: NSFont) -> (face: NSFont, fakeBold: Bool) {
        switch style {
        case .regular:
            return (font, false)
        case .italic:
            return (sibling(of: font, adding: .italicFontMask) ?? font, false)
        case .bold:
            if let bold = sibling(of: font, adding: .boldFontMask) { return (bold, false) }
            return (font, true)
        case .boldItalic:
            let italic = sibling(of: font, adding: .italicFontMask)
            // Asked for a bold font with italic and bold added, `NSFontManager` returns the font's
            // italic face, as it does for italic alone: Menlo Bold Italic for Menlo Bold. That
            // face is no heavier than italic text, so it is not a bold-italic face here.
            if let boldItalic = sibling(of: font, adding: style.fontTraitMask),
               boldItalic.fontName != italic?.fontName {
                return (boldItalic, false)
            }
            if let bold = sibling(of: font, adding: .boldFontMask) { return (bold, false) }
            return (italic ?? font, true)
        }
    }

    /// `font`'s sibling with `traits` added, or `nil` when its family has no such face.
    ///
    /// The lookup is adapted from SwiftTerm (MIT, Copyright (c) 2019-2026 Miguel de Icaza,
    /// Sources/SwiftTerm/Mac/MacTerminalView.swift `FontSet.init` at cheapsteak/SwiftTerm b4db5b0).
    /// `NSFontManager.convert(_:toHaveTrait:)` returns the font it was given, unchanged, when the
    /// family has no face with all of `traits`, so a converted font with the same PostScript name
    /// means there is none. CoreText's own trait lookup, `CTFontCreateCopyWithSymbolicTraits`, is
    /// not used: it agrees with `NSFontManager` for Monaco, Menlo, SF Mono, Courier, PT Mono and
    /// Andale Mono, but over the 660 faces of one Mac's installed fonts it picked a different face
    /// for 140 of the 1,980 styles, Hiragino Sans' bold among them.
    @MainActor
    private static func sibling(of font: NSFont, adding traits: NSFontTraitMask) -> NSFont? {
        let converted = NSFontManager.shared.convert(font, toHaveTrait: traits)
        return converted.fontName == font.fontName ? nil : converted
    }

    // MARK: - Lookup

    /// The face `style` is drawn in: the family's face for it, or the nearest one it has (see the
    /// file header), which is the regular face itself when the family has only that.
    func font(for style: FontStyle) -> CTFont {
        faces[style] ?? regular
    }

    /// True when `style` is a fake bold: it is bold and the family has no heavier face to draw it
    /// in (see the file header), so `GlyphRasterizer` draws each of its glyphs twice, the second
    /// time `fakeBoldShift` device pixels to the right. It holds for every glyph drawn in the
    /// style, one from a fallback font included, with two exceptions, each drawn once: colour
    /// glyphs, which are bitmaps; and box-drawing characters, block elements and the Powerline
    /// separators, which `BoxSprites` draws to fit the cell in place of the font's glyphs, one
    /// sprite for every style, so they never reach the rasterizer.
    func drawsFakeBold(_ style: FontStyle) -> Bool {
        fakeBoldStyles.contains(style)
    }

    /// PostScript name of a face.
    func postScriptName(for style: FontStyle) -> String {
        CTFontCopyPostScriptName(font(for: style)) as String
    }

    /// The font that can draw `codepoints`, following CoreText's cascade list when the primary
    /// face has no glyph. Results are cached per (first scalar, style).
    func font(for codepoints: [Unicode.Scalar], style: FontStyle = .regular) -> CTFont {
        let primary = font(for: style)
        guard let first = codepoints.first else { return primary }

        let key = FallbackKey(scalar: first.value, style: style)
        if codepoints.count == 1, let cached = fallbackCache[key] { return cached }

        var utf16: [UniChar] = []
        for scalar in codepoints { utf16.append(contentsOf: Array(String(scalar).utf16)) }
        let string = String(decoding: utf16, as: UTF16.self) as CFString
        FontSet.coreTextLock.lock()
        let resolved = CTFontCreateForString(primary, string, CFRange(location: 0, length: utf16.count))
        FontSet.coreTextLock.unlock()

        if codepoints.count == 1 { fallbackCache[key] = resolved }
        return resolved
    }

    /// Convenience for a single scalar.
    func font(for scalar: Unicode.Scalar, style: FontStyle = .regular) -> CTFont {
        font(for: [scalar], style: style)
    }

    /// True when `font` carries colour glyph tables (Apple Color Emoji and friends), which must be
    /// rasterized into the BGRA atlas rather than the alpha one.
    func isColorFont(_ font: CTFont) -> Bool {
        let key = CTFontCopyPostScriptName(font) as String
        if let cached = colorFontCache[key] { return cached }
        let value = CTFontGetSymbolicTraits(font).contains(.colorGlyphsTrait)
        colorFontCache[key] = value
        return value
    }
}
