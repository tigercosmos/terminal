//
//  EditorAppearance.swift
//  TerminalLinux
//
//  The colours of terminal/SourceTextEditor.swift (`EditorPalette.theme`) at
//  c8401e4, with the syntax colours taken from the terminal's own palette.
//

import CGtk
import Foundation
import ShellInterfaces

/// The colours the editor draws with in one appearance, light or dark: the
/// terminal theme's foreground, background, cursor and sixteen ANSI colours.
public struct EditorColors: Equatable {
    public var foreground: UInt32
    public var background: UInt32
    public var cursor: UInt32
    /// ANSI 0–15, packed 0xRRGGBB.
    public var ansi: [UInt32]

    public init(foreground: UInt32, background: UInt32, cursor: UInt32, ansi: [UInt32]) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.ansi = ansi.count >= 16 ? Array(ansi.prefix(16)) : ansi + Array(repeating: foreground, count: 16 - ansi.count)
    }
}

/// What every editor shares: the terminal's font, and its theme in both
/// appearances, so a file reads like the terminal beside it — as macOS
/// builds `EditorPalette` from the terminal theme.
public struct EditorAppearance: Equatable {
    /// A fontconfig family; empty for the bundled default.
    public var fontFamily: String
    /// In pixels, as the terminal draws its font: macOS points at 1×.
    public var fontSize: Double
    public var dark: EditorColors
    public var light: EditorColors

    public init(fontFamily: String, fontSize: Double, dark: EditorColors, light: EditorColors) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.dark = dark
        self.light = light
    }

    /// The terminals' appearance, as the settings piece hands it to the
    /// sessions factory.
    public init(_ terminal: TerminalAppearance) {
        let font = terminal.resolvedFont
        self.init(
            fontFamily: font.family, fontSize: Double(font.size),
            dark: Self.colors(terminal, dark: true), light: Self.colors(terminal, dark: false)
        )
    }

    public func colors(dark isDark: Bool) -> EditorColors { isDark ? dark : light }

    private static func colors(_ terminal: TerminalAppearance, dark: Bool) -> EditorColors {
        var palette = terminal.palette(dark: dark)
        let ansi = withUnsafeBytes(of: &palette.palette) { Array($0.bindMemory(to: UInt32.self).prefix(16)) }
        return EditorColors(
            foreground: palette.foreground, background: palette.background, cursor: palette.cursor, ansi: ansi
        )
    }
}

// MARK: - Style schemes

/// GtkSourceView style schemes generated from the terminal's colours, one
/// per appearance, written as XML files into a directory of the app's
/// cache — GtkSourceView 5.4 loads schemes only from files on a search
/// path. Each scheme's ID carries a hash of its colours, so a theme change
/// is a new scheme rather than a stale one cached under the old ID.
///
/// Ownership: the editor piece keeps one; it owns its own scheme manager,
/// so the app's schemes never mix with the system's.
final class EditorStyleSchemes {
    let directory: URL
    private let manager: OpaquePointer

    init(directory: URL) {
        self.directory = directory
        manager = gtk_source_style_scheme_manager_new()
        let path = strdup(directory.path)
        var paths: [UnsafePointer<CChar>?] = [UnsafePointer(path), nil]
        paths.withUnsafeMutableBufferPointer { gtk_source_style_scheme_manager_set_search_path(manager, $0.baseAddress) }
        free(path)
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(manager))
    }

    /// The scheme for `colors`, written and loaded when it is new; nil when
    /// it could not be written, which leaves GtkSourceView's default.
    func scheme(for colors: EditorColors, dark: Bool) -> OpaquePointer? {
        let xml = Self.schemeXML(colors, dark: dark)
        let id = "terminal-editor-\(dark ? "dark" : "light")-\(Self.hash(xml))"
        if let existing = gtk_source_style_scheme_manager_get_scheme(manager, id) { return existing }
        let file = directory.appendingPathComponent("terminal-editor-\(dark ? "dark" : "light").xml")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(xml.replacingOccurrences(of: "@ID@", with: id).utf8).write(to: file, options: .atomic)
        } catch {
            return nil
        }
        gtk_source_style_scheme_manager_force_rescan(manager)
        return gtk_source_style_scheme_manager_get_scheme(manager, id)
    }

    /// The scheme as XML, with `@ID@` for its ID. The editor's own colours
    /// follow macOS's `EditorPalette`: text and background are the terminal's,
    /// the caret the accent, the current line 4 % and the gutter 30 % of the
    /// way from background to text. Syntax takes the ANSI colours a shell
    /// prompt would, so a theme's character carries into its files.
    static func schemeXML(_ colors: EditorColors, dark: Bool) -> String {
        let foreground = colors.foreground
        let background = colors.background
        let ansi = colors.ansi
        func hex(_ value: UInt32) -> String { String(format: "#%06x", value & 0xff_ffff) }
        func mix(_ amount: Double, toward other: UInt32, from base: UInt32 = background) -> String {
            hex(blend(base, other, amount))
        }
        let styles: [(String, String)] = [
            ("text", "foreground=\"\(hex(foreground))\" background=\"\(hex(background))\""),
            ("selection", "background=\"\(mix(0.35, toward: colors.cursor))\""),
            ("selection-unfocused", "background=\"\(mix(0.2, toward: colors.cursor))\""),
            ("cursor", "foreground=\"\(hex(colors.cursor))\""),
            ("current-line", "background=\"\(mix(0.04, toward: foreground))\""),
            ("line-numbers", "foreground=\"\(mix(0.3, toward: foreground))\" background=\"\(hex(background))\""),
            ("current-line-number", "foreground=\"\(hex(foreground))\" background=\"\(mix(0.04, toward: foreground))\""),
            ("search-match", "background=\"\(mix(0.4, toward: ansi[3]))\""),
            ("bracket-match", "background=\"\(mix(0.25, toward: colors.cursor))\" bold=\"true\""),
            ("bracket-mismatch", "underline=\"error\" underline-color=\"\(hex(ansi[1]))\""),
            ("draw-spaces", "foreground=\"\(mix(0.25, toward: foreground))\""),
            ("right-margin", "foreground=\"\(mix(0.1, toward: foreground))\""),
            ("def:comment", "foreground=\"\(hex(ansi[8] == background ? ansi[7] : ansi[8]))\" italic=\"true\""),
            ("def:shebang", "foreground=\"\(hex(ansi[8]))\" bold=\"true\""),
            ("def:doc-comment-element", "italic=\"true\" bold=\"true\""),
            ("def:string", "foreground=\"\(hex(ansi[2]))\""),
            ("def:character", "foreground=\"\(hex(ansi[2]))\""),
            ("def:special-char", "foreground=\"\(hex(ansi[6]))\""),
            ("def:keyword", "foreground=\"\(hex(ansi[5]))\""),
            ("def:statement", "foreground=\"\(hex(ansi[5]))\""),
            ("def:type", "foreground=\"\(hex(ansi[3]))\""),
            ("def:builtin", "foreground=\"\(hex(ansi[3]))\""),
            ("def:function", "foreground=\"\(hex(ansi[4]))\""),
            ("def:constant", "foreground=\"\(hex(ansi[6]))\""),
            ("def:number", "foreground=\"\(hex(ansi[6]))\""),
            ("def:boolean", "foreground=\"\(hex(ansi[6]))\""),
            ("def:preprocessor", "foreground=\"\(hex(ansi[1]))\""),
            ("def:identifier", "foreground=\"\(hex(foreground))\""),
            ("def:heading", "foreground=\"\(hex(ansi[4]))\" bold=\"true\""),
            ("def:emphasis", "italic=\"true\""),
            ("def:strong-emphasis", "bold=\"true\""),
            ("def:link-text", "foreground=\"\(hex(ansi[4]))\""),
            ("def:link-destination", "foreground=\"\(hex(ansi[6]))\" underline=\"single\""),
            ("def:inline-code", "foreground=\"\(hex(ansi[2]))\""),
            ("def:insertion", "foreground=\"\(hex(ansi[2]))\""),
            ("def:deletion", "foreground=\"\(hex(ansi[1]))\""),
            ("def:error", "underline=\"error\" underline-color=\"\(hex(ansi[1]))\""),
            ("def:warning", "underline=\"error\" underline-color=\"\(hex(ansi[3]))\""),
            ("def:note", "foreground=\"\(hex(ansi[4]))\" bold=\"true\""),
            ("diff:added-line", "foreground=\"\(hex(ansi[2]))\""),
            ("diff:removed-line", "foreground=\"\(hex(ansi[1]))\""),
            ("diff:location", "foreground=\"\(hex(ansi[6]))\""),
        ]
        let body = styles.map { "  <style name=\"\($0.0)\" \($0.1)/>" }.joined(separator: "\n")
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <style-scheme id="@ID@" name="Terminal \(dark ? "Dark" : "Light")" version="1.0">
              <description>Generated from the terminal theme.</description>
            \(body)
            </style-scheme>

            """
    }

    /// FNV-1a: stable across runs, unlike `Hasher`, so a relaunch finds the
    /// scheme it wrote last time under the same ID.
    static func hash(_ text: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x100_0000_01b3
        }
        return String(value, radix: 16)
    }
}

/// `amount` of the way from `base` to `other`, per channel.
func blend(_ base: UInt32, _ other: UInt32, _ amount: Double) -> UInt32 {
    func channel(_ value: UInt32, _ shift: UInt32) -> Double { Double((value >> shift) & 0xff) }
    var result: UInt32 = 0
    for shift: UInt32 in [16, 8, 0] {
        let mixed = channel(base, shift) + (channel(other, shift) - channel(base, shift)) * amount
        result |= UInt32(max(0, min(255, mixed.rounded()))) << shift
    }
    return result
}

// MARK: - Font

/// The editor's font, as a CSS rule for the class every editor view
/// carries. GTK 4.6 has no per-widget font setter that survives its theme,
/// so the font goes through a display-wide provider above the theme's.
enum EditorFontStyle {
    static let viewClass = "terminal-editor"

    static func css(family: String, size: Double) -> String {
        // From the settings file, so quoted rather than trusted: a quote or a
        // brace in it must not end the rule.
        let cleaned = family.unicodeScalars.filter { $0.value >= 0x20 && $0 != "\"" && $0 != "\\" && $0 != "{" && $0 != "}" && $0 != ";" }
        let name = String(String.UnicodeScalarView(cleaned))
        let families = (name.isEmpty ? [] : ["\"\(name)\""]) + ["\"Symbols Nerd Font Mono\"", "monospace"]
        return """
            textview.\(viewClass) { font-family: \(families.joined(separator: ", ")); font-size: \(String(format: "%.2f", size))px; }
            """
    }
}
