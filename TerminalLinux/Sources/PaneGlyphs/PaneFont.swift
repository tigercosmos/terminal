//
//  PaneFont.swift
//  TerminalLinux
//

import CGtk
import Foundation
import TerminalSurface

/// The terminal font: a family and size resolved to its four faces, and the
/// cell geometry they imply. The Linux half of the macOS `TerminalFont`
/// policy plus the metrics in `AlacrittyMetrics`.
///
/// Sizes are in points. Pango sizes are given as absolute sizes, so a 13-point
/// font has a 13-unit em exactly as CoreText's does, regardless of the
/// screen's DPI setting; device pixels enter only when the atlas rasterizes.
public nonisolated struct PaneFont: Equatable, Sendable {
    public static let defaultSize: CGFloat = 13
    public static let bundledFamily = "JetBrains Mono"
    /// Attached after the primary family, the way the macOS font carries it
    /// as a cascade entry, so PUA icon glyphs (file-type symbols, git glyphs,
    /// nf-md-*) render without a user-installed patched font.
    public static let symbolsFamily = "Symbols Nerd Font Mono"
    /// Last resort when even the bundled family is missing: fontconfig's
    /// monospace alias, the counterpart of `monospacedSystemFont`.
    static let systemMonospaceFamily = "monospace"

    /// The family the faces come from, after fallback.
    public let family: String
    public let size: CGFloat
    /// CoreText's negative-stroke thickening; see `PaneGlyphAtlas`.
    public let fontThicken: Bool

    /// Cell geometry in points; `cellMetrics(scale:)` adds the scale.
    public let cellWidth: CGFloat
    public let cellHeight: CGFloat
    /// Baseline measured down from the top of the cell.
    public let baseline: CGFloat

    /// Resolves a family name to a terminal-ready font. Empty means the
    /// bundled default, and an unknown family falls back to it too; if the
    /// bundled family was never registered, fontconfig's monospace stands in.
    @MainActor
    public init(family requested: String, size: CGFloat, fontThicken: Bool = false) {
        let size = max(size, 1)
        let family: String
        if !requested.isEmpty, requested != Self.bundledFamily,
           PaneFontLibrary.hasFamily(requested) {
            family = requested
        } else if PaneFontLibrary.hasFamily(Self.bundledFamily) {
            family = Self.bundledFamily
        } else {
            family = Self.systemMonospaceFamily
        }
        self.family = family
        self.size = size
        self.fontThicken = fontThicken

        let measured = Self.measure(family: family, size: size)
        // Round to whole points so column positions stay on pixel boundaries
        // and glyphs do not shimmer as the grid scrolls.
        cellWidth = max(1, measured.advance.rounded())
        cellHeight = max(1, (measured.ascent + measured.descent + measured.leading).rounded())
        baseline = (measured.ascent + measured.leading / 2).rounded()
    }

    public func cellMetrics(scale: CGFloat) -> CellMetrics {
        CellMetrics(cellWidth: cellWidth, cellHeight: cellHeight, baseline: baseline, scale: scale)
    }

    /// The face fontconfig actually picked for a style, as Pango describes it
    /// ("JetBrains Mono Bold 13px"). A family without a true bold or italic
    /// face gets a synthesized one, which Pango still reports by style.
    @MainActor
    public func faceDescription(bold: Bool, italic: Bool) -> String {
        let options = cairo_font_options_create()!
        defer { cairo_font_options_destroy(options) }
        let context = PaneFontLibrary.makeContext(options: options)
        defer { g_object_unref(UnsafeMutableRawPointer(context)) }
        let description = makeDescription(bold: bold, italic: italic, pixelSize: Double(size))
        defer { pango_font_description_free(description) }

        guard let font = pango_font_map_load_font(
            UnsafeMutablePointer(PaneFontLibrary.fontMap), context, description
        ) else { return "" }
        defer { g_object_unref(UnsafeMutableRawPointer(font)) }
        let resolved = pango_font_describe_with_absolute_size(font)
        defer { pango_font_description_free(resolved) }
        guard let string = pango_font_description_to_string(resolved) else { return "" }
        defer { g_free(string) }
        return String(cString: string)
    }

    /// A Pango description of one face at `pixelSize` device pixels, with the
    /// symbols font after the primary family. The caller frees it.
    func makeDescription(bold: Bool, italic: Bool, pixelSize: Double) -> OpaquePointer {
        let description = pango_font_description_new()!
        pango_font_description_set_family(description, "\(family),\(Self.symbolsFamily)")
        pango_font_description_set_weight(description, bold ? PANGO_WEIGHT_BOLD : PANGO_WEIGHT_NORMAL)
        pango_font_description_set_style(description, italic ? PANGO_STYLE_ITALIC : PANGO_STYLE_NORMAL)
        pango_font_description_set_absolute_size(description, pixelSize * Double(PANGO_SCALE))
        return description
    }

    // MARK: - Measuring

    private struct Measurement {
        var advance: CGFloat
        var ascent: CGFloat
        var descent: CGFloat
        var leading: CGFloat
    }

    /// The regular face's vertical metrics and the advance of "0", in points
    /// and unrounded. Metric hinting is off: hinted metrics are rounded to
    /// whole units at the measuring size, and the rounding rules above must
    /// see the font's true values, as CoreText's do.
    @MainActor
    private static func measure(family: String, size: CGFloat) -> Measurement {
        let options = cairo_font_options_create()!
        cairo_font_options_set_hint_metrics(options, CAIRO_HINT_METRICS_OFF)
        cairo_font_options_set_hint_style(options, CAIRO_HINT_STYLE_NONE)
        defer { cairo_font_options_destroy(options) }
        let context = PaneFontLibrary.makeContext(options: options)
        defer { g_object_unref(UnsafeMutableRawPointer(context)) }

        // Only the primary family: the metrics are the regular face's, never a
        // fallback's.
        let description = pango_font_description_new()!
        defer { pango_font_description_free(description) }
        pango_font_description_set_family(description, family)
        pango_font_description_set_absolute_size(description, Double(size) * Double(PANGO_SCALE))

        let units = CGFloat(PANGO_SCALE)
        var ascent = size * 0.8
        var descent = size * 0.2
        var height = ascent + descent
        var digitWidth = size * 0.6
        if let font = pango_font_map_load_font(
            UnsafeMutablePointer(PaneFontLibrary.fontMap), context, description
        ) {
            if let metrics = pango_font_get_metrics(font, nil) {
                ascent = CGFloat(pango_font_metrics_get_ascent(metrics)) / units
                descent = CGFloat(pango_font_metrics_get_descent(metrics)) / units
                // Pango's height is ascent + descent + the font's line gap.
                height = CGFloat(pango_font_metrics_get_height(metrics)) / units
                digitWidth = CGFloat(pango_font_metrics_get_approximate_digit_width(metrics)) / units
                pango_font_metrics_unref(metrics)
            }
            g_object_unref(UnsafeMutableRawPointer(font))
        }

        let layout = pango_layout_new(context)!
        defer { g_object_unref(UnsafeMutableRawPointer(layout)) }
        pango_layout_set_font_description(layout, description)
        pango_layout_set_text(layout, "0", -1)
        var logical = PangoRectangle()
        pango_layout_get_extents(layout, nil, &logical)
        // The macOS code falls back to the font's widest advance when "0" has
        // no width; Pango's average digit width is the nearest it offers.
        let advance = logical.width > 0 ? CGFloat(logical.width) / units : digitWidth

        return Measurement(
            advance: advance, ascent: ascent, descent: descent,
            leading: max(0, height - ascent - descent)
        )
    }
}
