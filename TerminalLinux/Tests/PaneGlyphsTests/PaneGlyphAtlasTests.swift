//
//  PaneGlyphAtlasTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import TerminalSurface
import Testing

@testable import PaneGlyphs

/// The atlas on the CPU: what it rasterizes, where it puts it, and what it
/// tells the renderer. Pango, Cairo and fontconfig need no display.
struct PaneGlyphAtlasTests {
    private func makeAtlas(size: CGFloat = 13, scale: CGFloat = 1, fontThicken: Bool = false) -> PaneGlyphAtlas {
        let atlas = PaneGlyphAtlas(font: BundledFonts.font(size: size, fontThicken: fontThicken), scale: scale)
        // A new atlas starts fully dirty; tests below want a clean slate.
        _ = atlas.takeDirtyRows()
        return atlas
    }

    // MARK: - Cache

    @Test func spaceHasNoEntry() {
        let atlas = makeAtlas()
        #expect(atlas.entry(for: .text(" ")) == nil)
        #expect(atlas.takeDirtyRows() == nil)
    }

    /// A blank glyph is laid out once, not once per cell, until the font or
    /// scale changes what it might draw.
    @Test func inklessGlyphIsRememberedUntilStartOver() {
        let atlas = makeAtlas()
        let blankBraille = GlyphKey.text("\u{2800}")
        #expect(atlas.entry(for: blankBraille) == nil)
        #expect(atlas.inkless == [blankBraille])
        #expect(atlas.entry(for: blankBraille) == nil)
        #expect(atlas.takeDirtyRows() == nil)

        atlas.reset(font: BundledFonts.font(size: 15), scale: 1)
        #expect(atlas.inkless.isEmpty)
        _ = atlas.entry(for: .text("A"))
        #expect(atlas.inkless.isEmpty)
    }

    /// Output can print endless distinct blank clusters, and nothing in the
    /// atlas fills up for them, so the remembered set has a bound of its own.
    @Test func inklessGlyphsStayBounded() {
        let atlas = makeAtlas()
        let blanks: [Character] = [" ", "\u{A0}", "\u{2800}", "\u{3000}", "\u{2002}", "\u{2003}", "\u{2008}", "\u{2009}", "\u{200A}"]
        var drawn = 0
        outer: for a in blanks {
            for b in blanks {
                for c in blanks {
                    for d in blanks {
                        _ = atlas.entry(for: .text(String([a, b, c, d])))
                        drawn += 1
                        if drawn > PaneGlyphAtlas.inklessLimit { break outer }
                    }
                }
            }
        }
        #expect(drawn == PaneGlyphAtlas.inklessLimit + 1)
        #expect(!atlas.inkless.isEmpty && atlas.inkless.count <= PaneGlyphAtlas.inklessLimit)
    }

    @Test func repeatedKeyIsServedFromTheCache() throws {
        let atlas = makeAtlas()
        let first = try #require(atlas.entry(for: .text("A")))
        let count = atlas.rasterizationCount
        let again = try #require(atlas.entry(for: .text("A")))
        #expect(atlas.rasterizationCount == count)
        #expect(again.uvOrigin == first.uvOrigin && again.uvSize == first.uvSize)
        #expect(again.bearing == first.bearing && again.size == first.size)
        #expect(atlas.takeDirtyRows() != nil)
        _ = atlas.entry(for: .text("A"))
        #expect(atlas.takeDirtyRows() == nil)
    }

    @Test func boldAndItalicAreDifferentGlyphs() throws {
        let atlas = makeAtlas()
        let regular = try #require(atlas.entry(for: .text("a")))
        let bold = try #require(atlas.entry(for: .text("a", bold: true)))
        let italic = try #require(atlas.entry(for: .text("a", italic: true)))
        let boxes = [regular, bold, italic].map { TexelBox($0, dimension: atlas.dimension) }
        #expect(Set(boxes.map { [$0.x, $0.y] }).count == 3)
        // Bold carries more ink. JetBrains Mono's italic "a" is a different
        // drawing in a box the same size, so compare the texels themselves.
        #expect(atlas.coverage(in: boxes[1]) > atlas.coverage(in: boxes[0]))
        #expect(italic.size != regular.size || atlas.texels(in: boxes[2]) != atlas.texels(in: boxes[0]))
    }

    // MARK: - Bearing (y up, from the baseline at the cell's left edge)

    /// JetBrains Mono's descent is 0.3 em; "g" and "y" reach most of it.
    @Test func descenderHasNegativeBearingOfItsDepth() throws {
        let atlas = makeAtlas(size: 20)
        for text in ["g", "y"] {
            let entry = try #require(atlas.entry(for: .text(text)))
            // Below the baseline by the descender plus the one-point bleed.
            #expect(entry.bearing.y < -4 && entry.bearing.y > -(20 * 0.3 + 1 + 1), "\(text): \(entry.bearing)")
        }
    }

    @Test func baselineGlyphSitsOneBleedBelowTheBaseline() throws {
        let atlas = makeAtlas(size: 20)
        for text in ["A", "H", "x"] {
            let entry = try #require(atlas.entry(for: .text(text)))
            #expect(abs(entry.bearing.y - -1) <= 0.5, "\(text): \(entry.bearing)")
            // Cap height is about 0.73 em: the top is well above the baseline.
            if text != "x" {
                #expect(entry.bearing.y + entry.size.y > 20 * 0.65)
            }
            // The ink starts inside the cell, past the bleed.
            #expect(entry.bearing.x > -1 && entry.bearing.x < 12)
        }
    }

    @Test func accentRaisesTheTopNotTheBottom() throws {
        let atlas = makeAtlas(size: 20)
        let plain = try #require(atlas.entry(for: .text("e")))
        let accented = try #require(atlas.entry(for: .text("e\u{301}")))
        #expect(abs(accented.bearing.y - plain.bearing.y) <= 0.5)
        #expect(accented.bearing.y + accented.size.y > plain.bearing.y + plain.size.y + 3)
    }

    @Test func boxIsInPointsAndPlacesInkWhereTheCellExpectsIt() throws {
        let atlas = makeAtlas(size: 20)
        let metrics = atlas.metrics
        let underscore = try #require(atlas.entry(for: .text("_")))
        // "_" sits below the baseline and spans most of the cell.
        #expect(underscore.bearing.y < -1)
        #expect(underscore.bearing.x + underscore.size.x <= Float(metrics.cellWidth) + 2)
        #expect(underscore.size.x > Float(metrics.cellWidth) * 0.6)
    }

    // MARK: - Pixels

    @Test func inkIsInsideTheBoxAndTheBleedIsClean() throws {
        let atlas = makeAtlas(size: 20)
        for key in [GlyphKey.text("A"), .text("g"), .text("@", bold: true), .text("f", italic: true)] {
            let entry = try #require(atlas.entry(for: key))
            let box = TexelBox(entry, dimension: atlas.dimension)
            #expect(atlas.coverage(in: box) > 0)

            // The one-point (here one-pixel) ring around the ink is empty.
            for x in box.x..<(box.x + box.width) {
                #expect(atlas.texel(x: x, y: box.y) == [0, 0, 0, 0])
                #expect(atlas.texel(x: x, y: box.y + box.height - 1) == [0, 0, 0, 0])
            }
            for y in box.y..<(box.y + box.height) {
                #expect(atlas.texel(x: box.x, y: y) == [0, 0, 0, 0])
                #expect(atlas.texel(x: box.x + box.width - 1, y: y) == [0, 0, 0, 0])
            }
            // And the ink reaches the ring on every side, so the box is tight.
            let inner = TexelBox(
                GlyphEntry(
                    uvOrigin: entry.uvOrigin + SIMD2(1, 1) / Float(atlas.dimension),
                    uvSize: entry.uvSize - SIMD2(2, 2) / Float(atlas.dimension),
                    size: .zero, bearing: .zero, isColor: false
                ),
                dimension: atlas.dimension
            )
            let rows = (inner.y..<(inner.y + inner.height))
            let columns = (inner.x..<(inner.x + inner.width))
            #expect(columns.contains { atlas.texel(x: $0, y: inner.y)[3] > 0 })
            #expect(columns.contains { atlas.texel(x: $0, y: inner.y + inner.height - 1)[3] > 0 })
            #expect(rows.contains { atlas.texel(x: inner.x, y: $0)[3] > 0 })
            #expect(rows.contains { atlas.texel(x: inner.x + inner.width - 1, y: $0)[3] > 0 })
        }
    }

    /// Grayscale antialiasing over a white source: every channel of a
    /// premultiplied texel is the coverage. Subpixel AA would split them.
    @Test func monochromeGlyphsAreWhiteCoverage() throws {
        let atlas = makeAtlas()
        let entry = try #require(atlas.entry(for: .text("W")))
        #expect(!entry.isColor)
        let texels = atlas.texels(in: TexelBox(entry, dimension: atlas.dimension))
        #expect(texels.allSatisfy { $0[0] == $0[3] && $0[1] == $0[3] && $0[2] == $0[3] })
        // Antialiased, not thresholded.
        #expect(texels.contains { $0[3] > 0 && $0[3] < 255 })
    }

    @Test func dirtyRowsCoverExactlyWhatWasDrawn() throws {
        let atlas = makeAtlas()
        let first = try #require(atlas.entry(for: .text("Q")))
        let box = TexelBox(first, dimension: atlas.dimension)
        #expect(atlas.takeDirtyRows() == box.y..<(box.y + box.height))
        #expect(atlas.takeDirtyRows() == nil)

        let second = try #require(atlas.entry(for: .text("j")))
        let third = try #require(atlas.entry(for: .text("|")))
        let boxes = [second, third].map { TexelBox($0, dimension: atlas.dimension) }
        let low = boxes.map(\.y).min()!
        let high = boxes.map { $0.y + $0.height }.max()!
        #expect(atlas.takeDirtyRows() == low..<high)
        #expect(atlas.takeDirtyRows() == nil)
    }

    // MARK: - Scale

    @Test func doubleScaleDoublesPixelsNotPoints() throws {
        try expectScaleDoubling(["M", "g"])
    }

    /// The same for an ideograph, which only a system font can supply. Without
    /// one Pango draws its missing-glyph hex box, whose size does not scale
    /// like a glyph's, so the case runs only where a font really covers it.
    @Test(.enabled { await PaneFontLibraryProbe.covers("中") })
    func doubleScaleDoublesFallbackGlyphPixelsNotPoints() throws {
        try expectScaleDoubling(["中"])
    }

    private func expectScaleDoubling(_ texts: [String]) throws {
        let single = makeAtlas(size: 13, scale: 1)
        let double = makeAtlas(size: 13, scale: 2)
        #expect(single.metrics.cellWidth == double.metrics.cellWidth)
        #expect(single.metrics.cellHeight == double.metrics.cellHeight)
        #expect(double.metrics.scale == 2)

        for text in texts {
            let one = try #require(single.entry(for: .text(text)))
            let two = try #require(double.entry(for: .text(text)))
            let onePixels = TexelBox(one, dimension: single.dimension)
            let twoPixels = TexelBox(two, dimension: double.dimension)
            // Each side of the doubled box is about twice as many texels —
            // hinting and whole-pixel ink boxes allow a couple either way.
            #expect(abs(twoPixels.width - onePixels.width * 2) <= 3, "\(text)")
            #expect(abs(twoPixels.height - onePixels.height * 2) <= 3, "\(text)")
            // In points they agree to within a pixel of the coarser atlas.
            #expect(abs(two.size.x - one.size.x) <= 1.5 && abs(two.size.y - one.size.y) <= 1.5)
            #expect(abs(two.bearing.y - one.bearing.y) <= 1)
            #expect(Float(twoPixels.width) / 2 == two.size.x)
        }
    }

    // MARK: - Reset and growth

    @Test func resetWithSameInputsIsANoOp() throws {
        let atlas = makeAtlas()
        let entry = try #require(atlas.entry(for: .text("A")))
        _ = atlas.takeDirtyRows()
        let generation = atlas.generation
        let count = atlas.rasterizationCount

        atlas.reset(font: BundledFonts.font(size: 13), scale: 1)
        #expect(atlas.generation == generation)
        #expect(atlas.takeDirtyRows() == nil)
        #expect(atlas.entry(for: .text("A"))?.uvOrigin == entry.uvOrigin)
        #expect(atlas.rasterizationCount == count)
    }

    @Test func resetWithNewInputsStartsOver() throws {
        let atlas = makeAtlas()
        _ = try #require(atlas.entry(for: .text("A")))
        let generation = atlas.generation

        atlas.reset(font: BundledFonts.font(size: 15), scale: 1)
        #expect(atlas.generation == generation + 1)
        #expect(atlas.takeDirtyRows() == 0..<atlas.dimension)
        #expect(atlas.metrics.cellWidth == 9)
        // Every texel was cleared, and the next glyph lands at the origin.
        #expect(atlas.withPixels { $0.allSatisfy { $0 == 0 } })
        let again = try #require(atlas.entry(for: .text("A")))
        #expect(again.uvOrigin == .zero)

        atlas.reset(font: atlas.font, scale: 2)
        #expect(atlas.generation == generation + 2)
        atlas.reset(font: BundledFonts.font(size: 15, fontThicken: true), scale: 2)
        #expect(atlas.generation == generation + 3)
    }

    /// Glyphs at 300 points are a few hundred texels each, so a handful of
    /// letters fills 1024² and a few dozen fill 2048².
    private static let bigLetters: [GlyphKey] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
        .flatMap { character in
            [false, true].flatMap { bold in
                [false, true].map { italic in GlyphKey.text(String(character), bold: bold, italic: italic) }
            }
        }

    @Test func fillingGrowsOnceThenStartsOverWhenFull() throws {
        let atlas = makeAtlas(size: 300)
        #expect(atlas.dimension == 1024)
        let keys = Self.bigLetters

        // Up to the growth.
        let generation = atlas.generation
        var index = 0
        var lastBeforeGrowth: GlyphKey?
        while atlas.dimension == 1024, index < keys.count {
            if atlas.entry(for: keys[index]) != nil, atlas.dimension == 1024 {
                lastBeforeGrowth = keys[index]
            }
            index += 1
        }
        #expect(atlas.dimension == 2048)
        #expect(atlas.generation == generation + 1)
        #expect(atlas.takeDirtyRows() == 0..<2048)
        // The glyph that triggered growth is the new atlas's first.
        let trigger = try #require(atlas.entry(for: keys[index - 1]))
        #expect(trigger.uvOrigin == .zero)
        #expect(trigger.uvSize.x < 0.5)

        // Entries from before growth were dropped and re-rasterize on demand.
        let earlier = try #require(lastBeforeGrowth)
        let count = atlas.rasterizationCount
        #expect(atlas.entry(for: earlier) != nil)
        #expect(atlas.rasterizationCount == count + 1)

        // Up to full: on a new frame, the glyph that does not fit empties the
        // atlas under a new generation and becomes its first, so output can
        // never make later text invisible for good.
        _ = atlas.takeDirtyRows()
        var overflow: GlyphKey?
        while overflow == nil, index < keys.count {
            let before = atlas.generation
            let entry = atlas.entry(for: keys[index])
            if atlas.generation != before {
                overflow = keys[index]
                #expect(entry?.uvOrigin == .zero)
            } else {
                #expect(entry != nil)
            }
            index += 1
        }
        _ = try #require(overflow, "2048² never filled")
        #expect(atlas.dimension == 2048)
        #expect(atlas.generation == generation + 2)
        #expect(atlas.takeDirtyRows() == 0..<2048)
        // Every row below the new first glyph — all full of ink a moment
        // ago — was cleared.
        let first = try #require(atlas.entry(for: overflow!))
        let firstBox = TexelBox(first, dimension: atlas.dimension)
        #expect(atlas.withPixels { pixels in
            pixels[(firstBox.height * 2048 * 4)...].allSatisfy { $0 == 0 }
        })
        // What it held before is gone, and comes back on demand.
        let countAfter = atlas.rasterizationCount
        #expect(atlas.entry(for: earlier) != nil)
        #expect(atlas.rasterizationCount == countAfter + 1)
    }

    /// One frame asking for more than 2048² holds: the atlas starts over
    /// once, then refuses what does not fit instead of emptying itself again
    /// — which would hand the instance builder a second generation inside the
    /// frame it rebuilds only once. The next frame may start over again.
    @Test func aFrameThatCannotFitStartsOverOnlyOnce() throws {
        let atlas = makeAtlas(size: 300)
        let keys = Self.bigLetters
        let generation = atlas.generation

        // One frame: grow, then fill. Growing was this frame's start-over,
        // so the first glyph that does not fit 2048² is refused, not a reset.
        var refused: GlyphKey?
        var index = 0
        while refused == nil, index < keys.count {
            if atlas.entry(for: keys[index]) == nil { refused = keys[index] }
            index += 1
        }
        let full = try #require(refused, "2048² never filled")
        #expect(atlas.dimension == 2048)
        #expect(atlas.generation == generation + 1)

        // The rest of the frame: nothing new, nothing rasterized in vain, and
        // what the atlas holds is still served.
        let settled = atlas.rasterizationCount
        #expect(atlas.entry(for: full) == nil)
        #expect(atlas.entry(for: keys[keys.count - 1]) == nil)
        #expect(atlas.entry(for: keys[index - 2]) != nil)
        #expect(atlas.rasterizationCount == settled)
        #expect(atlas.generation == generation + 1)

        // The next frame starts over and takes the refused glyph first.
        _ = atlas.takeDirtyRows()
        let recovered = try #require(atlas.entry(for: full))
        #expect(recovered.uvOrigin == .zero)
        #expect(atlas.generation == generation + 2)
        // And, still within that frame, it does not start over a second time.
        var refusedAgain = false
        for key in keys where atlas.entry(for: key) == nil {
            refusedAgain = true
            break
        }
        #expect(refusedAgain)
        #expect(atlas.generation == generation + 2)
    }

    /// The smallest bundled-font size at which `text` rasterizes larger than
    /// the initial atlas on both sides but still fits the largest one.
    private func sizeOutgrowingTheInitialAtlas(_ text: String) -> CGFloat? {
        for size in stride(from: CGFloat(1200), through: 2400, by: 100) {
            let rasterizer = Rasterizer(font: BundledFonts.font(size: size), scale: 1)
            guard case .drawn(let glyph) = rasterizer.rasterize(text: text, bold: false, italic: false)
            else { continue }
            if glyph.width > PaneGlyphAtlas.initialDimension, glyph.height > PaneGlyphAtlas.initialDimension,
               glyph.width <= PaneGlyphAtlas.maximumDimension, glyph.height <= PaneGlyphAtlas.maximumDimension {
                return size
            }
        }
        return nil
    }

    /// A glyph wider and taller than 1024² but within 2048² grows the atlas,
    /// as a full shelf would, rather than being dropped.
    @Test func aGlyphLargerThanTheAtlasGrowsIt() throws {
        let size = try #require(sizeOutgrowingTheInitialAtlas("W"), "no size puts W between 1024 and 2048 texels")
        let atlas = makeAtlas(size: size)
        #expect(atlas.dimension == 1024)
        let generation = atlas.generation

        let entry = try #require(atlas.entry(for: .text("W")))
        #expect(atlas.dimension == 2048)
        #expect(atlas.generation == generation + 1)
        #expect(entry.uvOrigin == .zero)
        let box = TexelBox(entry, dimension: atlas.dimension)
        #expect(box.width > 1024 && box.height > 1024)
        #expect(atlas.coverage(in: box) > 0)
        #expect(atlas.takeDirtyRows() == 0..<2048)
    }

    /// A glyph larger than 2048² can never fit, so it changes nothing.
    @Test func aGlyphLargerThanTheLargestAtlasIsRefused() throws {
        let atlas = makeAtlas(size: 4000)
        let generation = atlas.generation
        #expect(atlas.entry(for: .text("W")) == nil)
        #expect(atlas.dimension == 1024)
        #expect(atlas.generation == generation)
        #expect(atlas.takeDirtyRows() == nil)
        // Refused for its size, not remembered as blank.
        #expect(atlas.inkless.isEmpty)
    }

    // MARK: - Fallback, clusters and color

    /// The probe the font-dependent tests are gated on must itself tell a
    /// covered character from one no font has, or the gates mean nothing.
    @Test func coverageProbeTellsCoveredFromMissing() {
        #expect(PaneFontLibraryProbe.covers("Mg"))
        // Supplementary Private Use Area-B: no font ships a glyph here.
        #expect(!PaneFontLibraryProbe.covers("\u{10FFFD}"))
    }

    /// Needs a system CJK font. Without one Pango's hex box still has ink and
    /// about the right width, so the test would pass against the box and prove
    /// nothing; it is skipped instead.
    @Test(.enabled { await PaneFontLibraryProbe.covers("中語") })
    func wideCJKGlyphFallsBackAndSpansTwoCells() throws {
        let atlas = makeAtlas(size: 20)
        let cell = Float(atlas.metrics.cellWidth)
        for text in ["中", "語"] {
            let entry = try #require(atlas.entry(for: .text(text)))
            #expect(!entry.isColor)
            // An ideograph is about one em: 20 points against 12-point cells,
            // plus the bleed — far past one cell and about two.
            #expect(entry.size.x > cell * 1.5 && entry.size.x < cell * 2.25, "\(text): \(entry.size)")
        }
    }

    @Test func combiningClusterIsOneGlyph() throws {
        let atlas = makeAtlas(size: 20)
        let base = try #require(atlas.entry(for: .text("a")))
        let cluster = try #require(atlas.entry(for: .text("a\u{308}\u{323}")))
        // Marks above and below: the box grows both ways but stays one cell.
        #expect(cluster.bearing.y < base.bearing.y)
        #expect(cluster.bearing.y + cluster.size.y > base.bearing.y + base.size.y)
        #expect(cluster.size.x < Float(atlas.metrics.cellWidth) + 3)
    }

    @Test func nerdFontIconComesFromTheBundledSymbolsFont() throws {
        let atlas = makeAtlas(size: 20)
        // nf-dev-git (U+E702), which JetBrains Mono lacks.
        let entry = try #require(atlas.entry(for: .text("\u{E702}")))
        #expect(!entry.isColor)
        #expect(atlas.coverage(in: TexelBox(entry, dimension: atlas.dimension)) > 255 * 20)
    }

    @Test(.enabled { await PaneFontLibraryProbe.hasColorEmojiFont })
    func emojiIsAColorGlyphWithItsOwnRGB() throws {
        let atlas = makeAtlas(size: 20)
        let emoji = try #require(atlas.entry(for: .text("\u{1F600}")))
        #expect(emoji.isColor)
        let texels = atlas.texels(in: TexelBox(emoji, dimension: atlas.dimension))
        // Real color: some texel's channels differ, which white coverage never does.
        #expect(texels.contains { $0[0] != $0[2] && $0[3] > 0 })
        #expect(emoji.size.x > Float(atlas.metrics.cellWidth))
        #expect(atlas.entry(for: .text("A"))?.isColor == false)
    }

    // MARK: - Thickening

    @Test func thickeningAddsInkWithoutMovingTheGlyph() throws {
        let plain = makeAtlas(size: 20)
        let thick = makeAtlas(size: 20, fontThicken: true)
        let regular = try #require(plain.entry(for: .text("H")))
        let heavier = try #require(thick.entry(for: .text("H")))
        let regularInk = plain.coverage(in: TexelBox(regular, dimension: plain.dimension))
        let heavierInk = thick.coverage(in: TexelBox(heavier, dimension: thick.dimension))
        #expect(heavierInk > regularInk)
        #expect(abs(heavier.bearing.y - regular.bearing.y) <= 1)
        #expect(abs(heavier.bearing.x - regular.bearing.x) <= 1)
        // Color glyphs keep their artwork.
        if PaneFontLibraryProbe.hasColorEmojiFont {
            #expect(thick.entry(for: .text("\u{1F600}"))?.isColor == true)
        }
    }
}

/// Whether this machine can show color emoji at all. The bundled fonts have
/// none, so the color test depends on a system font and says so.
enum PaneFontLibraryProbe {
    @MainActor static var hasColorEmojiFont: Bool {
        BundledFonts.register()
        return PaneFontLibrary.hasFamily("Noto Color Emoji")
    }

    /// Whether some installed font really covers every character of `text`
    /// in the pane's own font chain — the regular face plus fontconfig's
    /// fallback, as the atlas lays it out.
    ///
    /// Asked of Pango rather than judged from the rasterized result: for a
    /// character no font covers, Pango draws a hex box that has ink and a
    /// plausible size, so "it drew something" cannot tell the two apart. Pango
    /// counts those boxes as unknown glyphs.
    @MainActor static func covers(_ text: String) -> Bool {
        let font = BundledFonts.font(size: 13)
        let options = cairo_font_options_create()!
        defer { cairo_font_options_destroy(options) }
        let context = PaneFontLibrary.makeContext(options: options)
        defer { g_object_unref(UnsafeMutableRawPointer(context)) }
        let description = font.makeDescription(bold: false, italic: false, pixelSize: 13)
        defer { pango_font_description_free(description) }
        let layout = pango_layout_new(context)!
        defer { g_object_unref(UnsafeMutableRawPointer(layout)) }
        pango_layout_set_font_description(layout, description)
        pango_layout_set_text(layout, text, -1)
        return pango_layout_get_unknown_glyphs_count(layout) == 0
    }
}
