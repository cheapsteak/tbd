import AppKit
import CoreText
import Foundation
import TBDGhosttyShaderTypes
@testable import TBDGhosttyCore
@testable import TBDGhosttyTerminal
import TestSupport
import Testing

private let monacoAndMenloInstalled = NSFont(name: "Monaco", size: 12) != nil && NSFont(name: "Menlo", size: 12) != nil
private let monacoOrMenloNotInstalled: Comment = "Monaco or Menlo is not installed"

private let monacoInstalled = NSFont(name: "Monaco", size: 12) != nil
private let monacoNotInstalled: Comment = "Monaco is not installed"

/// Bold and italic text: each style in the family's own face for it where the family has one, a
/// fake bold where it has no heavier face for bold, as iTerm2 draws one, italic never faked, and
/// bold text in the bright palette colour.
///
/// Main actor, because a `FontSet` is built there, as is the `NSFontManager` these tests ask which
/// faces a family has.
@Suite(.fastPassBounded)
@MainActor
struct BoldAndItalicTests {
    // MARK: - Faces

    /// Each style is drawn in the family's own face for it, the font converted by `NSFontManager`
    /// with the style's traits, where the family has one. Bold italic in a family without that
    /// face is drawn in its bold face, upright, else its italic face, else its regular face. Bold is
    /// a fake bold exactly where the family has no heavier face to draw it in, whether or not the
    /// face it is drawn in is bold already. Nothing is slanted to stand in for a missing italic.
    /// Covered: Menlo, which has all four faces; Monaco, TBD's default, which has only a regular
    /// one; the system monospaced font, whose bold is its semibold; Menlo Bold chosen as the
    /// regular font, which has nothing heavier, so its bold and bold italic are fake bolds; and,
    /// where it is installed, PT Mono, which has a bold face and no italic.
    @Test(.enabled(if: monacoAndMenloInstalled, monacoOrMenloNotInstalled))
    func eachStyleIsDrawnInTheFamilysFaceOrAsAFakeBold() throws {
        var fonts: [NSFont] = [NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]
        for name in ["Monaco", "Menlo", "Menlo-Bold", "PTMono-Regular"] {
            if let font = NSFont(name: name, size: 12) { fonts.append(font) }
        }
        for font in fonts {
            let fontSet = FontSet(font: font, scale: 2)
            for style in FontStyle.allCases {
                let face: NSFont = expectedFace(of: font, for: style)
                let drawn: String = fontSet.postScriptName(for: style)
                let wanted: String = face.fontName
                #expect(drawn == wanted, "\(font.fontName) \(style) is drawn in \(drawn), not \(wanted)")
                // A face slanted to stand in for a missing italic carries the slant in its matrix.
                let shear: CGFloat = CTFontGetMatrix(fontSet.font(for: style)).c
                let wantedShear: CGFloat = CTFontGetMatrix(face as CTFont).c
                #expect(shear == wantedShear, "\(font.fontName) \(style)'s face is sheared by \(shear), not \(wantedShear)")
            }
        }

        // The names and fake bolds themselves, so the comparison above cannot pass with both sides
        // gone wrong.
        let monaco = FontSet(font: try #require(NSFont(name: "Monaco", size: 12)), scale: 2)
        let monacoFaces: [String] = FontStyle.allCases.map { monaco.postScriptName(for: $0) }
        #expect(monacoFaces == ["Monaco", "Monaco", "Monaco", "Monaco"], "Monaco's faces are \(monacoFaces)")
        let monacoFakeBolds: [Bool] = FontStyle.allCases.map { monaco.drawsFakeBold($0) }
        #expect(monacoFakeBolds == [false, true, false, true],
                "Monaco's fake bolds, regular to bold italic, are \(monacoFakeBolds)")
        let menlo = FontSet(font: try #require(NSFont(name: "Menlo", size: 12)), scale: 2)
        let menloFaces: [String] = FontStyle.allCases.map { menlo.postScriptName(for: $0) }
        #expect(menloFaces == ["Menlo-Regular", "Menlo-Bold", "Menlo-Italic", "Menlo-BoldItalic"],
                "Menlo's faces are \(menloFaces)")
        let menloFakeBolds: [Bool] = FontStyle.allCases.map { menlo.drawsFakeBold($0) }
        #expect(menloFakeBolds == [false, false, false, false], "Menlo's fake bolds are \(menloFakeBolds)")
        let system = FontSet(font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), scale: 2)
        let systemFakeBolds: [Bool] = FontStyle.allCases.map { system.drawsFakeBold($0) }
        #expect(systemFakeBolds == [false, false, false, false],
                "the system monospaced font's fake bolds are \(systemFakeBolds)")
        let menloBold = FontSet(font: try #require(NSFont(name: "Menlo-Bold", size: 12)), scale: 2)
        let menloBoldFaces: [String] = FontStyle.allCases.map { menloBold.postScriptName(for: $0) }
        #expect(menloBoldFaces == ["Menlo-Bold", "Menlo-Bold", "Menlo-BoldItalic", "Menlo-BoldItalic"],
                "Menlo Bold as the regular font has faces \(menloBoldFaces)")
        let menloBoldFakeBolds: [Bool] = FontStyle.allCases.map { menloBold.drawsFakeBold($0) }
        #expect(menloBoldFakeBolds == [false, true, false, true],
                "Menlo Bold as the regular font has fake bolds \(menloBoldFakeBolds), regular to bold italic")
        if let ptMonoFont = NSFont(name: "PTMono-Regular", size: 12) {
            let ptMono = FontSet(font: ptMonoFont, scale: 2)
            let ptMonoFaces: [String] = FontStyle.allCases.map { ptMono.postScriptName(for: $0) }
            #expect(ptMonoFaces == ["PTMono-Regular", "PTMono-Bold", "PTMono-Regular", "PTMono-Bold"],
                    "PT Mono's faces are \(ptMonoFaces)")
            let ptMonoFakeBolds: [Bool] = FontStyle.allCases.map { ptMono.drawsFakeBold($0) }
            #expect(ptMonoFakeBolds == [false, false, false, false], "PT Mono's fake bolds are \(ptMonoFakeBolds)")
        }
    }

    /// Monaco has only a regular face, so its bold is a fake bold, as iTerm2 draws one: at 2x each
    /// glyph is drawn twice, the second time half a point, one device pixel, to the right. The
    /// bitmap is one pixel wider than the regular glyph's and starts where it does, the ink reaches
    /// one column further right, and every pixel is the regular glyph composited over itself moved
    /// one pixel right, to within the one unit 8-bit compositing may round by.
    @Test(.enabled(if: monacoInstalled, monacoNotInstalled))
    func aFamilyWithNoBoldFaceDrawsBoldTwiceOnePixelApartAt2x() throws {
        for size: CGFloat in [12, 13] {
            let fontSet = FontSet(font: try #require(NSFont(name: "Monaco", size: size)), scale: 2)
            let shift: CGFloat = fontSet.fakeBoldShift
            #expect(shift == 1, "Monaco \(size) pt's fake bold at 2x is shifted \(shift) px, not 1")
            let shaper = GraphemeShaper(fontSet: fontSet)
            let rasterizer = GlyphRasterizer(fontSet: fontSet, metrics: CellMetrics(fontSet: fontSet))
            let characters: [Character] = ["l", "@", "W", "m"]
            for character in characters {
                let (regular, bold) = try regularAndBold(character, shaper: shaper, rasterizer: rasterizer,
                                                         label: "Monaco \(size) pt")
                let label = "Monaco \(size) pt bold \(character)"
                #expect(bold != regular, "\(label) is its regular glyph: \(ink(bold)) ink")
                let boldSize: [Int] = [bold.width, bold.height, bold.bearingX, bold.bearingTop]
                let wantedSize: [Int] = [regular.width + 1, regular.height, regular.bearingX, regular.bearingTop]
                #expect(boldSize == wantedSize,
                        "\(label)'s width, height, bearing and top are \(boldSize), not \(wantedSize)")
                let regularInk = try #require(inkedColumns(regular), "Monaco \(size) pt \(character) has no ink")
                let boldInk = try #require(inkedColumns(bold), "\(label) has no ink")
                let wantedInk: ClosedRange<Int> = regularInk.lowerBound...(regularInk.upperBound + 1)
                #expect(boldInk == wantedInk, "\(label)'s ink spans columns \(boldInk), not \(wantedInk)")
                if boldSize == wantedSize, let mismatch = drawnTwiceMismatch(bold, of: regular, shift: 1) {
                    Issue.record("\(label): \(mismatch)")
                }
            }
        }
    }

    /// At 1x the fake bold's shift is zero: the second draw lands on the first. The bitmap and its
    /// ink are exactly the regular glyph's, and only the anti-aliased edges are darker, every pixel
    /// the regular coverage composited over itself.
    @Test(.enabled(if: monacoInstalled, monacoNotInstalled))
    func aFamilyWithNoBoldFaceDrawsBoldTwiceInPlaceAt1x() throws {
        let fontSet = FontSet(font: try #require(NSFont(name: "Monaco", size: 12)), scale: 1)
        let shift: CGFloat = fontSet.fakeBoldShift
        #expect(shift == 0, "Monaco's fake bold at 1x is shifted \(shift) px, not 0")
        let shaper = GraphemeShaper(fontSet: fontSet)
        let rasterizer = GlyphRasterizer(fontSet: fontSet, metrics: CellMetrics(fontSet: fontSet))
        // Each has curves or diagonals, so anti-aliased edges a second draw darkens.
        let characters: [Character] = ["@", "W", "m"]
        for character in characters {
            let (regular, bold) = try regularAndBold(character, shaper: shaper, rasterizer: rasterizer,
                                                     label: "Monaco 12 pt at 1x")
            let label = "Monaco 12 pt bold \(character) at 1x"
            #expect(bold != regular, "\(label) is its regular glyph: \(ink(bold)) ink")
            let boldSize: [Int] = [bold.width, bold.height, bold.bearingX, bold.bearingTop]
            let wantedSize: [Int] = [regular.width, regular.height, regular.bearingX, regular.bearingTop]
            #expect(boldSize == wantedSize,
                    "\(label)'s width, height, bearing and top are \(boldSize), not \(wantedSize)")
            let regularInk = try #require(inkedColumns(regular), "Monaco 12 pt \(character) at 1x has no ink")
            let boldInk = try #require(inkedColumns(bold), "\(label) has no ink")
            #expect(boldInk == regularInk, "\(label)'s ink spans columns \(boldInk), not \(regularInk)")
            if boldSize == wantedSize, let mismatch = drawnTwiceMismatch(bold, of: regular, shift: 0) {
                Issue.record("\(label): \(mismatch)")
            }
        }
    }

    /// Italic is never faked: Monaco has no italic face, so its italic is its regular glyph, upright,
    /// pixel for pixel. Its bold italic is its fake bold, upright: the bold glyph, which is not the
    /// regular one.
    @Test(.enabled(if: monacoInstalled, monacoNotInstalled))
    func aFamilyWithOnlyARegularFaceDrawsItalicUprightAndBoldItalicAsItsFakeBold() throws {
        for size: CGFloat in [12, 13] {
            let fontSet = FontSet(font: try #require(NSFont(name: "Monaco", size: size)), scale: 2)
            let shaper = GraphemeShaper(fontSet: fontSet)
            let rasterizer = GlyphRasterizer(fontSet: fontSet, metrics: CellMetrics(fontSet: fontSet))
            let characters: [Character] = ["l", "@", "W", "m"]
            for character in characters {
                var drawn: [FontStyle: RasterizedGlyph] = [:]
                for style in FontStyle.allCases {
                    drawn[style] = try #require(rasterizer.rasterize(shaper.shape(character, style: style), style: style),
                                                "Monaco \(size) pt drew no \(style) \(character)")
                }
                let regular = try #require(drawn[.regular])
                let italic = try #require(drawn[.italic])
                let bold = try #require(drawn[.bold])
                let boldItalic = try #require(drawn[.boldItalic])
                #expect(italic == regular,
                        "Monaco \(size) pt italic \(character) is not its regular glyph: \(italic.width) × \(italic.height) px with \(ink(italic)) ink, against \(regular.width) × \(regular.height) px with \(ink(regular))")
                #expect(boldItalic == bold,
                        "Monaco \(size) pt bold italic \(character) is not its bold glyph: \(boldItalic.width) × \(boldItalic.height) px with \(ink(boldItalic)) ink, against \(bold.width) × \(bold.height) px with \(ink(bold))")
                #expect(boldItalic != regular, "Monaco \(size) pt bold italic \(character) is its regular glyph")
            }
        }
    }

    /// Menlo has a bold face, and bold is drawn in it once, as it is: a bold glyph is pixel for
    /// pixel the one Menlo Bold draws as a terminal's regular font, and it is not the regular glyph.
    @Test(.enabled(if: monacoAndMenloInstalled, monacoOrMenloNotInstalled))
    func aFamilyWithABoldFaceDrawsBoldOnceInThatFace() throws {
        let menlo = FontSet(font: try #require(NSFont(name: "Menlo", size: 12)), scale: 2)
        let menloBold = FontSet(font: try #require(NSFont(name: "Menlo-Bold", size: 12)), scale: 2)
        let shaper = GraphemeShaper(fontSet: menlo)
        let boldShaper = GraphemeShaper(fontSet: menloBold)
        let rasterizer = GlyphRasterizer(fontSet: menlo, metrics: CellMetrics(fontSet: menlo))
        let boldRasterizer = GlyphRasterizer(fontSet: menloBold, metrics: CellMetrics(fontSet: menloBold))
        let characters: [Character] = ["l", "@", "W"]
        for character in characters {
            let bold = try #require(rasterizer.rasterize(shaper.shape(character, style: .bold), style: .bold),
                                    "Menlo drew no bold \(character)")
            let regular = try #require(rasterizer.rasterize(shaper.shape(character, style: .regular), style: .regular),
                                       "Menlo drew no \(character)")
            let face = try #require(boldRasterizer.rasterize(boldShaper.shape(character, style: .regular), style: .regular),
                                    "Menlo Bold drew no \(character)")
            #expect(bold == face,
                    "Menlo's bold \(character) is not Menlo Bold's: \(ink(bold)) ink against \(ink(face))")
            #expect(bold != regular, "Menlo's bold \(character) is its regular glyph")
        }
    }

    /// Fake bold follows the cell's style, not the font a glyph comes from: Monaco has no 中, and in
    /// a bold cell the fallback font's glyph is drawn twice too, one pixel apart at 2x.
    @Test(.enabled(if: monacoInstalled, monacoNotInstalled))
    func aFallbackGlyphInAFakeBoldCellIsDrawnTwice() throws {
        let fontSet = FontSet(font: try #require(NSFont(name: "Monaco", size: 12)), scale: 2)
        let shaper = GraphemeShaper(fontSet: fontSet)
        let rasterizer = GlyphRasterizer(fontSet: fontSet, metrics: CellMetrics(fontSet: fontSet))
        let regularShaped = shaper.shape("中", style: .regular, cellSpan: 2)
        let boldShaped = shaper.shape("中", style: .bold, cellSpan: 2)
        let fontName: String = boldShaped.fontName
        try #require(fontName != fontSet.postScriptName(for: .bold), "Monaco drew 中 itself, not a fallback")
        try #require(!boldShaped.isColor, "中 came from a colour font, \(fontName)")
        let regular = try #require(rasterizer.rasterize(regularShaped, style: .regular), "\(fontName) drew no 中")
        let bold = try #require(rasterizer.rasterize(boldShaped, style: .bold), "\(fontName) drew no bold 中")
        #expect(bold != regular, "bold 中 from \(fontName) is its regular glyph: \(ink(bold)) ink")
        let scales: [CGFloat] = [regular.appliedScale, bold.appliedScale]
        try #require(scales == [1, 1], "中 from \(fontName) was scaled by \(scales), which this case does not cover")
        let boldSize: [Int] = [bold.width, bold.height, bold.bearingX, bold.bearingTop]
        let wantedSize: [Int] = [regular.width + 1, regular.height, regular.bearingX, regular.bearingTop]
        #expect(boldSize == wantedSize,
                "bold 中's width, height, bearing and top are \(boldSize), not \(wantedSize)")
        if boldSize == wantedSize, let mismatch = drawnTwiceMismatch(bold, of: regular, shift: 1) {
            Issue.record("bold 中 from \(fontName): \(mismatch)")
        }
    }

    /// A wide glyph whose ink is wider than its two cells is scaled to fit them, and in a fake-bold
    /// cell the second draw's one-pixel shift is part of what has to fit. The glyph is centred with
    /// the shift counted, so its bitmap stays within its two cells and the padding around them, and
    /// its ink is centred in them to within a pixel. CJK ideographs from Monaco's fallback font
    /// fit their cells as drawn, so here they are drawn one and a half and two times their size,
    /// as `aWideOrColourGlyphIsScaledToFitItsCells` enlarges one.
    @Test(.enabled(if: monacoInstalled, monacoNotInstalled))
    func aScaledWideGlyphInAFakeBoldCellIsCentredInItsCells() throws {
        let fontSet = FontSet(font: try #require(NSFont(name: "Monaco", size: 12)), scale: 2)
        let metrics = CellMetrics(fontSet: fontSet)
        let shaper = GraphemeShaper(fontSet: fontSet)
        let rasterizer = GlyphRasterizer(fontSet: fontSet, metrics: metrics)
        let slotWidth: Int = metrics.width * 2
        let padding: Int = rasterizer.padding
        let ideographs: [Character] = ["中", "一"]
        let enlargements: [CGFloat] = [1.5, 2]
        for ideograph in ideographs {
            let shaped = shaper.shape(ideograph, style: .bold, cellSpan: 2)
            let fontName: String = shaped.fontName
            try #require(!shaped.isColor, "\(ideograph) came from a colour font, \(fontName)")
            for enlargement in enlargements {
                let enlarged = CTFontCreateCopyWithAttributes(shaped.font, CTFontGetSize(shaped.font) * enlargement, nil, nil)
                let grapheme = ShapedGrapheme(font: enlarged, glyphs: shaped.glyphs, isColor: false, cellSpan: 2)
                let label = "bold \(ideograph) from \(fontName) at \(enlargement) times its size"
                let bold = try #require(rasterizer.rasterize(grapheme, style: .bold), "\(label) drew nothing")
                let scale: CGFloat = bold.appliedScale
                try #require(scale < 1, "\(label) was not scaled, which this case does not cover")
                let left: Int = bold.bearingX
                let right: Int = bold.bearingX + bold.width
                #expect(left >= -padding,
                        "\(label)'s bitmap starts at \(left) px, left of its cells and their \(padding) px of padding")
                #expect(right <= slotWidth + padding,
                        "\(label)'s bitmap ends at \(right) px, right of its \(slotWidth) px cells and their \(padding) px of padding")
                let ink = try #require(inkedColumns(bold), "\(label) has no ink")
                // Twice the ink's centre, in pixels from the cells' left edge, so it stays whole.
                let inkCentreTwice: Int = 2 * left + ink.lowerBound + ink.upperBound + 1
                #expect(abs(inkCentreTwice - slotWidth) <= 2,
                        "\(label)'s ink is centred \(Double(inkCentreTwice) / 2) px into its \(slotWidth) px cells, more than a pixel from their centre")
            }
        }
    }

    /// A colour glyph is a bitmap and is drawn once in any style: in Monaco, whose bold is a fake
    /// bold, a bold emoji is the regular one, pixel for pixel, while a bold letter is not its
    /// regular glyph.
    @Test(.enabled(if: monacoInstalled, monacoNotInstalled))
    func aColourGlyphIsDrawnOnceInAFakeBoldStyle() throws {
        let fontSet = FontSet(font: try #require(NSFont(name: "Monaco", size: 12)), scale: 2)
        let shaper = GraphemeShaper(fontSet: fontSet)
        let rasterizer = GlyphRasterizer(fontSet: fontSet, metrics: CellMetrics(fontSet: fontSet))
        try #require(fontSet.drawsFakeBold(.bold), "Monaco's bold is not a fake bold")

        let regularEmoji = shaper.shape("😀", style: .regular)
        let boldEmoji = shaper.shape("😀", style: .bold)
        try #require(boldEmoji.isColor, "the bold emoji came from \(boldEmoji.fontName), not a colour font")
        let regular = try #require(rasterizer.rasterize(regularEmoji, style: .regular), "the emoji drew nothing")
        let bold = try #require(rasterizer.rasterize(boldEmoji, style: .bold), "the bold emoji drew nothing")
        #expect(bold == regular,
                "the bold emoji is not the regular one: \(bold.width) × \(bold.height) px against \(regular.width) × \(regular.height) px")

        let letter = try regularAndBold("W", shaper: shaper, rasterizer: rasterizer, label: "Monaco 12 pt")
        #expect(letter.bold != letter.regular, "Monaco's bold W is its regular glyph, so the emoji shows nothing")
    }

    /// The glyph cache draws each cell in the cell's own style, so a fake bold reaches the atlas: in
    /// Monaco, whose bold is a fake bold, the bold `W` the cache packs is one pixel wider than its
    /// regular `W` at 2x, with the same bearing and top, and its pixels are the rasterizer's fake
    /// bold `W`. The cache has no Metal device here; its atlas keeps the pixels in a CPU buffer.
    @Test(.enabled(if: monacoInstalled, monacoNotInstalled))
    func theGlyphCacheDrawsAFakeBoldCellAsAFakeBold() throws {
        let fontSet = FontSet(font: try #require(NSFont(name: "Monaco", size: 12)), scale: 2)
        try #require(fontSet.drawsFakeBold(.bold), "Monaco's bold is not a fake bold")
        let cache = GlyphCache(fontSet: fontSet, device: nil)
        let letter: Character = "W"
        let regular = try #require(cache.glyph(for: letter, style: .regular), "the cache drew no \(letter)")
        let bold = try #require(cache.glyph(for: letter, style: .bold), "the cache drew no bold \(letter)")
        let boldSize: [Int] = [bold.slot.width, bold.slot.height, bold.bearingX, bold.bearingTop]
        let wantedSize: [Int] = [regular.slot.width + 1, regular.slot.height, regular.bearingX, regular.bearingTop]
        #expect(boldSize == wantedSize,
                "the cached bold \(letter)'s width, height, bearing and top are \(boldSize), not \(wantedSize)")

        let drawn = try #require(cache.rasterizer.rasterize(cache.shaper.shape(letter, style: .bold), style: .bold),
                                 "the cache's rasterizer drew no bold \(letter)")
        let slot = bold.slot
        var packed: [UInt8] = []
        for y in slot.y..<(slot.y + slot.height) {
            for x in slot.x..<(slot.x + slot.width) {
                packed += cache.grayscale.stagedPixel(x: x, y: y)
            }
        }
        #expect(packed == drawn.pixels, "the cached bold \(letter)'s pixels are not the rasterizer's fake bold \(letter)")
    }

    // MARK: - Colour

    /// Bold text is drawn in the colour SwiftTerm draws it in. SwiftTerm, with `useBrightColors`
    /// on as TBD leaves it, moves palette entries 0 to 6 to their bright twins 8 to 14 for bold
    /// text, and changes nothing else: not palette 7, not a bright or 256-colour entry, not the
    /// default foreground, and never the background. Under SGR 7 it is the colour the text takes
    /// after the swap that brightens.
    @Test(arguments: [
        BoldColorCase(sgr: "31", text: .palette(1), background: .defaultBackground),
        BoldColorCase(sgr: "1;31", text: .palette(9), background: .defaultBackground),
        BoldColorCase(sgr: "1;30", text: .palette(8), background: .defaultBackground),
        BoldColorCase(sgr: "1;36", text: .palette(14), background: .defaultBackground),
        BoldColorCase(sgr: "1;37", text: .palette(7), background: .defaultBackground),
        BoldColorCase(sgr: "1;91", text: .palette(9), background: .defaultBackground),
        BoldColorCase(sgr: "1;38;5;3", text: .palette(11), background: .defaultBackground),
        BoldColorCase(sgr: "1;38;5;100", text: .palette(100), background: .defaultBackground),
        BoldColorCase(sgr: "1", text: .defaultForeground, background: .defaultBackground),
        BoldColorCase(sgr: "1;32;44", text: .palette(10), background: .palette(4)),
        BoldColorCase(sgr: "1;7;32;44", text: .palette(12), background: .palette(2)),
        BoldColorCase(sgr: "1;7;32", text: .defaultBackground, background: .palette(2)),
        BoldColorCase(sgr: "1;7;44", text: .palette(12), background: .defaultForeground),
    ])
    func boldTextIsDrawnInSwiftTermsColour(_ given: BoldColorCase) throws {
        try withOneCellFrame("\u{1b}[\(given.sgr)mX") { surface in
            let colors = surface.colors
            let anchored = surface.glyphInstances().first { $0.gridPos.x == 0 && $0.gridPos.y == 0 }
            let glyph = try #require(anchored, "no glyph was built for the X")
            let text: UInt32 = glyph.color
            let wantedText: UInt32 = given.text.packed(colors)
            #expect(text == wantedText,
                    "SGR \(given.sgr) text is \(hex(text)), not \(given.text), \(hex(wantedText))")
            let background: UInt32 = glyph.bgColor
            let wantedBackground: UInt32 = given.background.packed(colors)
            #expect(background == wantedBackground,
                    "SGR \(given.sgr) background is \(hex(background)), not \(given.background), \(hex(wantedBackground))")
        }
    }

    /// A bold cell's underline colour (SGR 58) brightens by the same rule as its text, as in
    /// SwiftTerm.
    @Test(arguments: [
        BoldColorCase(sgr: "4;58;5;1", text: .palette(1), background: .defaultBackground),
        BoldColorCase(sgr: "1;4;58;5;1", text: .palette(9), background: .defaultBackground),
        BoldColorCase(sgr: "1;4;58;5;7", text: .palette(7), background: .defaultBackground),
        BoldColorCase(sgr: "1;4;58;5;9", text: .palette(9), background: .defaultBackground),
    ])
    func aBoldCellsUnderlineIsDrawnInSwiftTermsColour(_ given: BoldColorCase) throws {
        try withOneCellFrame("\u{1b}[\(given.sgr)mX") { surface in
            let underline = surface.rowRects.first?.first {
                $0.style == UInt32(TKZ_RECT_STYLE_UNDERLINE_SINGLE)
            }
            let rect = try #require(underline, "no underline was built for the X")
            let color: UInt32 = rect.color
            let wanted: UInt32 = given.text.packed(surface.colors)
            #expect(color == wanted, "SGR \(given.sgr) underline is \(hex(color)), not \(given.text), \(hex(wanted))")
        }
    }

    /// Builds the first frame of a terminal fed `text`, without a GPU, and hands `body` the surface.
    /// The palette's first sixteen entries must differ from one another, or a colour drawn from the
    /// wrong entry could not be told from the right one.
    private func withOneCellFrame(_ text: String, _ body: (TerminalSurface) throws -> Void) throws {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let builder = FrameBuilder(glyphCache: GlyphCache(fontSet: FontSet(font: font, scale: 2), device: nil))
        let terminal = try GhosttyTerminal(cols: 10, rows: 3, scrollbackLines: 100, callbacks: GhosttyTerminalCallbacks())
        defer { terminal.close() }
        terminal.feed(text: text)
        let surface = TerminalSurface()
        try surface.attach(terminal)
        try builder.update(surface)
        let base: [UInt32] = Array(surface.colors.palette.prefix(16))
        try #require(Set(base).count == 16, "the palette's first 16 entries are not distinct: \(base.map(hex))")
        try body(surface)
    }
}

/// What a cell's colour should be: a palette entry or one of the default colours.
enum DrawnColor: Sendable, Hashable, CustomStringConvertible {
    case palette(Int)
    case defaultForeground
    case defaultBackground

    func packed(_ colors: SurfaceColors) -> UInt32 {
        switch self {
        case .palette(let index): return colors.palette[index]
        case .defaultForeground: return colors.foreground
        case .defaultBackground: return colors.background
        }
    }

    var description: String {
        switch self {
        case .palette(let index): return "palette \(index)"
        case .defaultForeground: return "the default foreground"
        case .defaultBackground: return "the default background"
        }
    }
}

/// One SGR sequence and the colours SwiftTerm draws a cell of it in.
struct BoldColorCase: Sendable, CustomTestStringConvertible {
    let sgr: String
    /// The text's colour, or for the underline cases the underline's.
    let text: DrawnColor
    let background: DrawnColor

    var testDescription: String { "SGR \(sgr)" }
}

/// A grayscale glyph's total coverage.
private func ink(_ glyph: RasterizedGlyph) -> Int {
    glyph.pixels.reduce(0) { $0 + Int($1) }
}

/// The face `style` is drawn in, worked out from `NSFontManager` directly: the family's face with
/// the style's traits; for bold italic, failing that, its bold face, then its italic face; and
/// failing those, the font itself.
@MainActor
private func expectedFace(of font: NSFont, for style: FontStyle) -> NSFont {
    switch style {
    case .regular:
        return font
    case .bold:
        return familyFace(of: font, with: [.boldFontMask]) ?? font
    case .italic:
        return familyFace(of: font, with: [.italicFontMask]) ?? font
    case .boldItalic:
        if let boldItalic = familyFace(of: font, with: [.boldFontMask, .italicFontMask]) { return boldItalic }
        if let bold = familyFace(of: font, with: [.boldFontMask]) { return bold }
        return familyFace(of: font, with: [.italicFontMask]) ?? font
    }
}

/// `font`'s family face with `traits`, or `nil` when the family has none, which `NSFontManager`
/// says by returning the font it was given.
@MainActor
private func familyFace(of font: NSFont, with traits: NSFontTraitMask) -> NSFont? {
    let converted = NSFontManager.shared.convert(font, toHaveTrait: traits)
    return converted.fontName == font.fontName ? nil : converted
}

/// `character` drawn regular and bold, each shaped and rasterized in its own style.
private func regularAndBold(_ character: Character, shaper: GraphemeShaper, rasterizer: GlyphRasterizer,
                            label: String) throws -> (regular: RasterizedGlyph, bold: RasterizedGlyph) {
    let regular = try #require(rasterizer.rasterize(shaper.shape(character, style: .regular), style: .regular),
                               "\(label) drew no \(character)")
    let bold = try #require(rasterizer.rasterize(shaper.shape(character, style: .bold), style: .bold),
                            "\(label) drew no bold \(character)")
    return (regular, bold)
}

/// A grayscale glyph's alpha at column `x`, row `y`, and 0 outside its bitmap.
private func alpha(_ glyph: RasterizedGlyph, _ x: Int, _ y: Int) -> Int {
    guard x >= 0, x < glyph.width, y >= 0, y < glyph.height else { return 0 }
    return Int(glyph.pixels[y * glyph.bytesPerRow + x])
}

/// The leftmost and rightmost columns of a grayscale glyph that hold any ink.
private func inkedColumns(_ glyph: RasterizedGlyph) -> ClosedRange<Int>? {
    var first: Int?
    var last: Int?
    for x in 0..<glyph.width {
        for y in 0..<glyph.height where alpha(glyph, x, y) != 0 {
            if first == nil { first = x }
            last = x
            break
        }
    }
    guard let first, let last else { return nil }
    return first...last
}

/// Coverage `top` drawn over coverage `bottom` in an 8-bit alpha bitmap: source-over, rounded.
private func sourceOver(_ top: Int, _ bottom: Int) -> Int {
    top + bottom - (top * bottom + 127) / 255
}

/// How `bold` departs from `regular` drawn twice, the second time `shift` pixels to the right, or
/// `nil` when it does not. The two must share an origin and a height. Each pixel may be one unit
/// from the exact composite, which is as far as 8-bit compositing rounds.
private func drawnTwiceMismatch(_ bold: RasterizedGlyph, of regular: RasterizedGlyph, shift: Int) -> String? {
    var mismatches = 0
    var firstMismatch: String?
    for y in 0..<bold.height {
        for x in 0..<bold.width {
            let wanted = sourceOver(alpha(regular, x - shift, y), alpha(regular, x, y))
            let drawn = alpha(bold, x, y)
            guard abs(drawn - wanted) > 1 else { continue }
            mismatches += 1
            if firstMismatch == nil { firstMismatch = "(\(x), \(y)) is \(drawn), not \(wanted)" }
        }
    }
    guard let firstMismatch else { return nil }
    return "\(mismatches) of \(bold.width * bold.height) pixels are not the regular glyph drawn twice "
        + "\(shift) px apart; the first, \(firstMismatch)"
}

private func hex(_ color: UInt32) -> String {
    String(color, radix: 16)
}
