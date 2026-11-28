//
//  DiffAppearance.swift
//  TerminalLinux
//
//  The colours of terminal/CompareDiffView.swift (`removedTint`,
//  `addedTint`, the column backgrounds, the annotation's alpha) at c8401e4.
//

import CGtk
import Foundation
import GtkInterop

/// What the diff is drawn with: the terminal font and the theme's colours,
/// for the system's current light or dark.
///
/// The app builds it from its appearance (`Appearance.terminal` for the
/// font, `Appearance.themeColors` and `isDark` for the rest) and hands it to
/// `DiffSurfaceFactory.appearance` whenever either changes.
public struct DiffAppearance: Equatable {
    /// A fontconfig family name; empty for the desktop's monospace.
    public var fontFamily: String
    /// The size in pixels, as `PaneFont.size` measures it.
    public var fontSize: Double
    public var colors: ThemeColors
    public var isDark: Bool
    /// A GtkSourceView style scheme for syntax colours — the editor's
    /// generated one when it has made it, so the two match. Nil picks the
    /// stock Adwaita or Adwaita-dark.
    public var styleSchemeID: String?

    public init(
        fontFamily: String, fontSize: Double, colors: ThemeColors, isDark: Bool, styleSchemeID: String? = nil
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.colors = colors
        self.isDark = isDark
        self.styleSchemeID = styleSchemeID
    }

    /// Default Dark's colours at 13 px, for a surface made before the app
    /// has handed one over, and for tests.
    public static let fallback = DiffAppearance(
        fontFamily: "", fontSize: 13,
        colors: ThemeColors(
            terminalBackground: "#1e1e1e", terminalForeground: "#d4d4d4", accent: "#3b82f6",
            added: "#28a745", removed: "#d73a49", sidebarBackground: "#252526"
        ),
        isDark: true
    )

    var schemeID: String { styleSchemeID ?? (isDark ? "Adwaita-dark" : "Adwaita") }

    /// The CSS for both columns. Every colour goes through `gdk_rgba_parse`
    /// and back out, and the family is stripped of anything that could end
    /// the declaration: theme files and settings are user-supplied, and a
    /// value like `red; } * { …` would otherwise inject rules.
    var css: String {
        let colors = palette
        let family = Self.cssFamily(fontFamily)
        let size = String(format: "%.1f", max(4, min(fontSize, 96)))
        return """
        textview.\(DiffCSS.column) { font-family: \(family); font-size: \(size)px; }
        textview.\(DiffCSS.column) > text { background-color: \(colors.editable); color: \(colors.text); }
        textview.\(DiffCSS.column).\(DiffCSS.readOnly) > text { background-color: \(colors.readOnly); }
        textview.\(DiffCSS.column) > text > selection { background-color: \(colors.selection); }
        label.\(DiffCSS.annotation) { font-family: \(family); font-size: \(size)px; color: \(colors.annotation); }
        .\(DiffCSS.currentRow) { background-color: \(colors.currentRow); }
        """
    }

    /// The colours, resolved to CSS `rgba()` strings.
    var palette: DiffPalette {
        let background = Self.rgba(colors.terminalBackground) ?? Self.rgba(Self.fallback.colors.terminalBackground)!
        let foreground = Self.rgba(colors.terminalForeground) ?? Self.rgba(Self.fallback.colors.terminalForeground)!
        let added = Self.rgba(colors.added) ?? Self.rgba(Self.fallback.colors.added)!
        let removed = Self.rgba(colors.removed) ?? Self.rgba(Self.fallback.colors.removed)!
        let accent = Self.rgba(colors.accent) ?? Self.rgba(Self.fallback.colors.accent)!
        return DiffPalette(
            editable: Self.css(background),
            // The read-only side sits one surface step back from the
            // editable one, so which half takes typing is obvious without
            // reading the header — macOS's `lineHighlight` background.
            readOnly: Self.css(Self.mix(background, foreground, isDark ? 0.05 : 0.04)),
            text: Self.css(foreground),
            // Strong enough to read at a glance over either appearance and
            // light enough for syntax colours to stay legible: macOS's 0.16.
            addedRow: Self.css(added, alpha: 0.16),
            removedRow: Self.css(removed, alpha: 0.16),
            addedText: Self.css(added, alpha: 0.38),
            removedText: Self.css(removed, alpha: 0.38),
            // Dimmed enough to read as an annotation, not as code: macOS's
            // 0.38.
            annotation: Self.css(foreground, alpha: 0.38),
            currentRow: Self.css(foreground, alpha: isDark ? 0.06 : 0.03),
            selection: Self.css(accent, alpha: 0.35)
        )
    }

    private static func rgba(_ value: String) -> GdkRGBA? {
        var rgba = GdkRGBA()
        return gdk_rgba_parse(&rgba, value) != 0 ? rgba : nil
    }

    private static func mix(_ base: GdkRGBA, _ other: GdkRGBA, _ amount: Float) -> GdkRGBA {
        GdkRGBA(
            red: base.red + (other.red - base.red) * amount,
            green: base.green + (other.green - base.green) * amount,
            blue: base.blue + (other.blue - base.blue) * amount,
            alpha: 1
        )
    }

    private static func css(_ color: GdkRGBA, alpha: Float = 1) -> String {
        func channel(_ value: Float) -> Int { Int((max(0, min(1, value)) * 255).rounded()) }
        return "rgba(\(channel(color.red)), \(channel(color.green)), \(channel(color.blue)), \(String(format: "%.3f", alpha)))"
    }

    /// A family name as a quoted CSS string, followed by `monospace` so an
    /// unknown family still gets a fixed-width face.
    static func cssFamily(_ family: String) -> String {
        let cleaned = family.unicodeScalars.filter {
            $0 != "\"" && $0 != "\\" && $0 != ";" && $0 != "{" && $0 != "}" && $0 != "'"
                && !CharacterSet.controlCharacters.contains($0)
        }
        let name = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "monospace" : "\"\(name)\", monospace"
    }
}

/// `DiffAppearance`'s colours as CSS values, ready to paste.
struct DiffPalette: Equatable {
    var editable: String
    var readOnly: String
    var text: String
    var addedRow: String
    var removedRow: String
    var addedText: String
    var removedText: String
    var annotation: String
    var currentRow: String
    var selection: String
}

/// The diff's own CSS classes.
enum DiffCSS {
    static let surface = "terminal-diff"
    static let column = "terminal-diff-column"
    static let readOnly = "terminal-diff-read-only"
    static let annotation = "terminal-diff-annotation"
    static let currentRow = "terminal-diff-current-row"
    static let header = "terminal-diff-header"
    static let notice = "terminal-diff-notice"
    static let dirtyDot = "terminal-diff-dirty"
}
