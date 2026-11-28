//
//  PaneGlyphAtlas.swift
//  TerminalLinux
//

import CGtk
import Foundation
import TerminalSurface

/// Rasterized glyphs packed into one square of BGRA pixels on the CPU.
///
/// The renderer draws a textured quad per cell, so every glyph has to exist
/// somewhere in a texture first. Pango over Cairo does the rasterizing, which
/// brings fontconfig's fallback chain and HarfBuzz's cluster shaping — the
/// counterparts of the CoreText line the macOS atlas draws. The pixels stay
/// here; the GL renderer uploads the rows `takeDirtyRows()` reports.
///
/// Packing is a shelf allocator: glyphs are appended along a row until it is
/// full, then a new row starts below. A monospace grid draws from a small,
/// quickly-saturating set of glyphs, so the simplest scheme that never
/// fragments badly is enough. There is no per-glyph eviction: an atlas full
/// at its largest size starts over empty, under a new generation, and the
/// instance builder re-requests what the screen still shows. Output is
/// untrusted, and a program can print enough distinct glyphs to fill any
/// atlas; refusing new glyphs from then on would leave every later character
/// it prints invisible for the rest of the session.
///
/// At most one start-over — growing, or emptying when full — happens between
/// two `takeDirtyRows()` calls, which the renderer makes once per frame.
/// `CellInstanceBuilder` rebuilds a frame once when the generation moves
/// under it, so a second move would leave that frame holding UVs into
/// contents already gone. It also keeps a frame whose glyphs cannot all fit
/// from emptying the atlas glyph after glyph: the glyphs that do not fit
/// that frame are refused, and the atlas starts over again only on a later
/// frame that asks for something new.
///
/// Threading: main actor only. Pango contexts and layouts are not thread-safe.
public final class PaneGlyphAtlas: GlyphAtlasPixels {
    static let initialDimension = 1024
    static let maximumDimension = 2048

    public private(set) var generation: UInt64 = 0
    public private(set) var dimension: Int
    public private(set) var font: PaneFont
    public private(set) var scale: CGFloat

    /// What the instance builder sizes cells with.
    public var metrics: CellMetrics { font.cellMetrics(scale: scale) }

    private var pixels: [UInt8]
    private var dirtyRows: Range<Int>?
    private var entries: [GlyphKey: GlyphEntry] = [:]
    /// Glyphs Pango laid out and found no ink in — U+2800 fills a braille
    /// graph's blank area, NBSP and U+3000 pad layouts — so a screen of them
    /// costs one layout each rather than one per cell of every rebuilt row.
    /// Nothing occupies the atlas for them, so nothing else bounds the set:
    /// output is untrusted and can print endless distinct blank clusters.
    private(set) var inkless: Set<GlyphKey> = []
    static let inklessLimit = 4096

    /// Shelf state, in device pixels.
    private var shelfX = 0
    private var shelfY = 0
    private var shelfHeight = 0
    /// Set when a glyph was refused, so the rest of the frame does not
    /// rasterize glyphs only to refuse them too.
    private var isFull = false
    /// Whether the atlas grew or emptied itself since the renderer last took
    /// its dirty rows: the once-a-frame limit on starting over.
    private var startedOverThisFrame = false

    /// Rebuilt on every reset: the hint style depends on the scale.
    private var rasterizer: Rasterizer

    public init(font: PaneFont, scale: CGFloat) {
        let scale = max(scale, 1)
        dimension = Self.initialDimension
        pixels = [UInt8](repeating: 0, count: Self.initialDimension * Self.initialDimension * 4)
        dirtyRows = 0..<Self.initialDimension
        self.font = font
        self.scale = scale
        rasterizer = Rasterizer(font: font, scale: scale)
    }

    /// Drops every glyph. Called when the font or the scale factor changes,
    /// since both invalidate the rasterization; a call that changes neither is
    /// a no-op, so the pane can call it on every settings or scale signal.
    public func reset(font: PaneFont, scale: CGFloat) {
        let scale = max(scale, 1)
        guard font.cellWidth != self.font.cellWidth
            || font.cellHeight != self.font.cellHeight
            || font.family != self.font.family
            || font.size != self.font.size
            || font.fontThicken != self.font.fontThicken
            || scale != self.scale
        else { return }
        self.font = font
        self.scale = scale
        rasterizer = Rasterizer(font: font, scale: scale)
        startOver(dimension: dimension)
    }

    /// The atlas entry for a glyph, rasterizing it on first use. Nil for a
    /// glyph with no ink (a space), one larger than the largest atlas, or one
    /// that does not fit a full atlas that already started over this frame.
    public func entry(for key: GlyphKey) -> GlyphEntry? {
        if let cached = entries[key] { return cached }
        guard !inkless.contains(key), !isFull, let text = key.content.string, !text.isEmpty
        else { return nil }
        switch rasterizer.rasterize(text: text, bold: key.bold, italic: key.italic) {
        case .drawn(let glyph):
            guard let rasterized = place(glyph) else { return nil }
            entries[key] = rasterized
            return rasterized
        case .inkless:
            if inkless.count >= Self.inklessLimit { inkless.removeAll(keepingCapacity: true) }
            inkless.insert(key)
            return nil
        case .failed:
            return nil
        }
    }

    public func withPixels<T>(_ body: (UnsafeRawBufferPointer) -> T) -> T {
        pixels.withUnsafeBytes(body)
    }

    /// The renderer calls this once per frame, after the instance builder
    /// has asked for that frame's glyphs, so it also ends the frame for the
    /// start-over limit: a full atlas may start over again from here on.
    public func takeDirtyRows() -> Range<Int>? {
        defer {
            dirtyRows = nil
            startedOverThisFrame = false
            isFull = false
        }
        return dirtyRows
    }

    /// How many glyphs Pango has drawn since the atlas was made — lets a test
    /// tell a cache hit from a second rasterization.
    private(set) var rasterizationCount = 0

    // MARK: - Rasterization

    /// Packs a freshly drawn glyph into the atlas.
    private func place(_ glyph: RasterizedGlyph) -> GlyphEntry? {
        rasterizationCount += 1
        // Nothing can hold a glyph larger than the largest atlas; one merely
        // larger than the current atlas grows it, in `allocate`.
        guard glyph.width <= Self.maximumDimension, glyph.height <= Self.maximumDimension,
              let origin = allocate(width: glyph.width, height: glyph.height)
        else { return nil }

        let atlasStride = dimension * 4
        pixels.withUnsafeMutableBytes { atlas in
            glyph.pixels.withUnsafeBytes { source in
                for row in 0..<glyph.height {
                    let target = atlas.baseAddress! + (origin.y + row) * atlasStride + origin.x * 4
                    target.copyMemory(
                        from: source.baseAddress! + row * glyph.stride, byteCount: glyph.width * 4
                    )
                }
            }
        }
        markDirty(origin.y..<(origin.y + glyph.height))

        let atlasDimension = Float(dimension)
        let pointsPerPixel = 1 / Float(scale)
        return GlyphEntry(
            uvOrigin: SIMD2(Float(origin.x) / atlasDimension, Float(origin.y) / atlasDimension),
            uvSize: SIMD2(Float(glyph.width) / atlasDimension, Float(glyph.height) / atlasDimension),
            size: SIMD2(Float(glyph.width), Float(glyph.height)) * pointsPerPixel,
            bearing: SIMD2(Float(glyph.bearingX), Float(glyph.bearingY)) * pointsPerPixel,
            isColor: glyph.isColor
        )
    }

    /// A place for a glyph of at most `maximumDimension` on each side.
    private func allocate(width: Int, height: Int) -> (x: Int, y: Int)? {
        if shelfX + width > dimension {
            // Start a new shelf below the tallest glyph on this one.
            shelfX = 0
            shelfY += shelfHeight
            shelfHeight = 0
        }
        guard width <= dimension, shelfY + height <= dimension else {
            // Growing, or emptying a full atlas, leaves room for any glyph
            // the caller let through, so this recurses at most once.
            guard !startedOverThisFrame else {
                isFull = true
                return nil
            }
            startedOverThisFrame = true
            startOver(dimension: min(dimension * 2, Self.maximumDimension))
            return allocate(width: width, height: height)
        }
        let origin = (x: shelfX, y: shelfY)
        shelfX += width
        shelfHeight = max(shelfHeight, height)
        return origin
    }

    /// Empties the atlas at `dimension`, invalidating every entry handed out.
    ///
    /// Most terminal sessions use far fewer than a thousand distinct glyph
    /// variants, which fit comfortably in a 1024² atlas (4 MiB), so the atlas
    /// grows to 2048² only for a session that actually needs it, and at
    /// 2048² starts over at the same size. Either way every existing UV is
    /// invalid: the instance builder observes `generation` and rebuilds all
    /// cached rows once against the new pixels, and the renderer re-sends
    /// the whole texture, which `dirtyRows` now covers.
    private func startOver(dimension: Int) {
        if dimension == self.dimension {
            // Cleared rather than left stale, so the texture the renderer
            // re-uploads holds nothing a wrong UV could still find.
            pixels.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
        } else {
            pixels = [UInt8](repeating: 0, count: dimension * dimension * 4)
        }
        self.dimension = dimension
        entries.removeAll(keepingCapacity: true)
        // A new font or scale may draw ink where the old one had none.
        inkless.removeAll(keepingCapacity: true)
        shelfX = 0
        shelfY = 0
        shelfHeight = 0
        isFull = false
        dirtyRows = 0..<dimension
        generation &+= 1
    }

    private func markDirty(_ rows: Range<Int>) {
        guard let dirtyRows else {
            self.dirtyRows = rows
            return
        }
        self.dirtyRows = min(dirtyRows.lowerBound, rows.lowerBound)..<max(dirtyRows.upperBound, rows.upperBound)
    }
}

/// One glyph drawn into its own Cairo surface, before it is packed.
struct RasterizedGlyph {
    /// Device pixels, bleed padding included.
    let width: Int
    let height: Int
    let stride: Int
    /// Cairo `ARGB32`: BGRA bytes, premultiplied.
    let pixels: [UInt8]
    /// From the text origin to the box's bottom-left, in device pixels, y up.
    let bearingX: Int
    let bearingY: Int
    let isColor: Bool
}

/// What Pango made of a glyph. "No ink" is an answer the atlas can keep for
/// the glyph; a Cairo failure is not.
enum Rasterization {
    case drawn(RasterizedGlyph)
    case inkless
    case failed
}

/// The Pango half of the atlas: a context set up for one font and scale, and a
/// layout reused for every glyph.
final class Rasterizer {
    private let font: PaneFont
    private let scale: CGFloat
    private let context: OpaquePointer
    private let layout: OpaquePointer
    /// Regular, bold, italic, bold-italic, built once.
    private let descriptions: [OpaquePointer]

    init(font: PaneFont, scale: CGFloat) {
        self.font = font
        self.scale = scale

        let options = cairo_font_options_create()!
        defer { cairo_font_options_destroy(options) }
        // Grayscale coverage only: the atlas has one coverage value per texel
        // (its alpha), so there is no room for LCD subpixel masks, and the
        // instance builder tints glyphs itself.
        cairo_font_options_set_antialias(options, CAIRO_ANTIALIAS_GRAY)
        // At scale 1 a stem a third of a pixel off the grid smears into two
        // grey columns; slight hinting snaps outlines vertically only, so
        // baselines and x-heights land on whole rows while advances and glyph
        // shapes — what keeps a monospace grid even — stay the font's own. At
        // scale 2 and above the pixels are dense enough that hinting buys
        // nothing and only distorts, which is also how CoreText draws.
        cairo_font_options_set_hint_style(
            options, scale < 2 ? CAIRO_HINT_STYLE_SLIGHT : CAIRO_HINT_STYLE_NONE
        )
        // Hinted metrics put every glyph origin on a whole pixel. Cairo 1.16
        // draws image-surface glyphs at whole-pixel positions anyway, so with
        // them on the extents Pango reports are where the ink really lands.
        cairo_font_options_set_hint_metrics(options, CAIRO_HINT_METRICS_ON)
        context = PaneFontLibrary.makeContext(options: options)
        layout = pango_layout_new(context)!

        let pixelSize = Double(font.size * scale)
        descriptions = [(false, false), (true, false), (false, true), (true, true)].map {
            font.makeDescription(bold: $0.0, italic: $0.1, pixelSize: pixelSize)
        }
    }

    deinit {
        descriptions.forEach { pango_font_description_free($0) }
        g_object_unref(UnsafeMutableRawPointer(layout))
        g_object_unref(UnsafeMutableRawPointer(context))
    }

    func rasterize(text: String, bold: Bool, italic: Bool) -> Rasterization {
        pango_layout_set_font_description(layout, descriptions[(bold ? 1 : 0) + (italic ? 2 : 0)])
        pango_layout_set_text(layout, text, -1)

        var ink = PangoRectangle()
        pango_layout_get_extents(layout, &ink, nil)
        guard ink.width > 0, ink.height > 0 else { return .inkless }

        let isColor = runsUseColorFont(layout)
        let thicken = font.fontThicken && !isColor
        // CoreText's stroke width of -2 is two percent of the point size,
        // centered on the outline, so the ink grows by half of it each way.
        let strokeWidth = thicken ? Double(font.size * scale) * 0.02 : 0

        // The ink box in layout space (device pixels, y down from the layout's
        // top), widened to whole pixels so the glyph can be drawn at an
        // integral offset and land exactly where the bearing says.
        let units = Double(PANGO_SCALE)
        let grow = strokeWidth / 2
        let left = Int((Double(ink.x) / units - grow).rounded(.down))
        let top = Int((Double(ink.y) / units - grow).rounded(.down))
        let right = Int((Double(ink.x + ink.width) / units + grow).rounded(.up))
        let bottom = Int((Double(ink.y + ink.height) / units + grow).rounded(.up))
        // Hinted metrics make the baseline whole already; rounding matches
        // the whole-pixel position Cairo draws the glyphs at.
        let baseline = Int((Double(pango_layout_get_baseline(layout)) / units).rounded())

        // A point of bleed on each side keeps linear sampling from picking up
        // a neighbour's ink along the shared edge.
        let padding = Int(scale.rounded(.up))
        let width = right - left + padding * 2
        let height = bottom - top + padding * 2

        let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, Int32(width), Int32(height))
        let cairo = cairo_create(surface)
        defer {
            cairo_destroy(cairo)
            cairo_surface_destroy(surface)
        }
        guard cairo_surface_status(surface) == CAIRO_STATUS_SUCCESS else { return .failed }
        // White, so a monochrome glyph's premultiplied pixel is its coverage
        // in every channel; color bitmaps ignore the source and keep their RGB.
        cairo_set_source_rgba(cairo, 1, 1, 1, 1)
        // Draw relative to the glyph's own ink box so the bearing below is the
        // only thing that positions it in the cell.
        cairo_move_to(cairo, Double(padding - left), Double(padding - top))
        if thicken {
            // The fill-and-stroke CoreText does for a negative stroke width.
            // Outlines drawn as paths are not hinted, so this also matches
            // CoreText's unhinted look; only the thickened face pays for it.
            pango_cairo_layout_path(cairo, layout)
            cairo_fill_preserve(cairo)
            cairo_set_line_width(cairo, strokeWidth)
            cairo_stroke(cairo)
        } else {
            pango_cairo_show_layout(cairo, layout)
        }
        cairo_surface_flush(surface)

        let stride = Int(cairo_image_surface_get_stride(surface))
        guard let data = cairo_image_surface_get_data(surface) else { return .failed }
        // Layout space is y down from the top; the bearing is y up from the
        // baseline. The box's bottom edge sits `padding` below the ink's.
        return .drawn(RasterizedGlyph(
            width: width, height: height, stride: stride,
            pixels: Array(UnsafeBufferPointer(start: data, count: stride * height)),
            bearingX: left - padding,
            bearingY: baseline - (bottom + padding),
            isColor: isColor
        ))
    }

    /// Whether any run was drawn from a font with color glyph tables
    /// (`CBDT`, `sbix`, `COLR` or `SVG `). Checking the runs, not the
    /// configured family, matters: the terminal font is never a color font,
    /// but fontconfig's fallback for an emoji is.
    private func runsUseColorFont(_ layout: OpaquePointer) -> Bool {
        let colorTables: [hb_tag_t] = ["CBDT", "sbix", "COLR", "SVG "].map { tag in
            tag.unicodeScalars.reduce(0) { $0 << 8 | hb_tag_t($1.value) }
        }
        var line = 0
        while let layoutLine = pango_layout_get_line_readonly(layout, Int32(line)) {
            var run = layoutLine.pointee.runs
            while let node = run {
                if let item = node.pointee.data?.assumingMemoryBound(to: PangoGlyphItem.self),
                   let font = item.pointee.item.pointee.analysis.font,
                   let hbFont = pango_font_get_hb_font(font),
                   let face = hb_font_get_face(hbFont) {
                    for tag in colorTables {
                        let blob = hb_face_reference_table(face, tag)
                        defer { hb_blob_destroy(blob) }
                        if hb_blob_get_length(blob) > 0 { return true }
                    }
                }
                run = node.pointee.next
            }
            line += 1
        }
        return false
    }
}
