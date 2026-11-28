//
//  ThemeCatalog.swift
//  TerminalLinux
//
//  The catalog half of terminal/Theme.swift (`Theme.commonDarkThemes`,
//  `definition(named:)`, the `GhosttyThemeDefinition` colour accessors) and
//  `AlacrittyTheme.current()` in terminal/Alacritty/AlacrittyTerminalView.swift
//  at c8401e4.
//

import AlacrittyHost
import CTerminalAlacritty
import Foundation
import GhosttyTheme
import TerminalPane
import WorkspaceModel

/// The colour themes the Linux app draws, and their palettes.
///
/// Each appearance offers what macOS offers: Terminal's default, then the 29
/// catalog themes `ThemeNames` lists, in the macOS picker's order. The
/// colours are Ghostty's catalog in `Vendor/libghostty-spm` — the data macOS
/// draws from, compiled here as the `GhosttyTheme` target — and the two
/// Defaults are its GitHub Dark Default and GitHub Light Default under
/// Terminal's own names (`Theme.defaultDarkDefinition`). A name an
/// appearance does not offer is drawn as that appearance's Default, as
/// macOS does with a name it cannot resolve (`Theme.reloadSelection`); the
/// setting itself is left alone.
public enum ThemeCatalog {
    /// `Theme.defaultDarkDefinition`: the catalog palette under Terminal's
    /// name, so `isTerminalDefault` can tell it from the catalog original.
    static let defaultDark = terminalDefault(named: ThemeNames.defaultDark, from: "GitHub Dark Default", dark: true)
    static let defaultLight = terminalDefault(named: ThemeNames.defaultLight, from: "GitHub Light Default", dark: false)

    /// The names each appearance offers, resolved once. A name `ThemeNames`
    /// lists that the catalog no longer has (a submodule update renamed it)
    /// is left out rather than drawn wrong; `isDrawable` reports it.
    private static let darkDefinitions = resolve(ThemeNames.dark, default: defaultDark)
    private static let lightDefinitions = resolve(ThemeNames.light, default: defaultLight)

    /// The names Settings and `terminal +themes` offer for one appearance,
    /// in picker order.
    public static func names(dark: Bool) -> [String] {
        (dark ? darkDefinitions : lightDefinitions).map(\.name)
    }

    /// The definition `name` draws for one appearance; nil for a name that
    /// appearance does not offer — `Theme.isCommonTheme` on macOS.
    static func definition(named name: String, dark: Bool) -> GhosttyThemeDefinition? {
        (dark ? darkDefinitions : lightDefinitions).first { $0.name == name }
    }

    static func isDrawable(_ name: String, dark: Bool) -> Bool {
        definition(named: name, dark: dark) != nil
    }

    /// The picker's entries: what can be drawn, then the saved name if it
    /// cannot, so the picker always shows the file's choice.
    static func pickerNames(selected: String, dark: Bool) -> [String] {
        let names = names(dark: dark)
        return names.contains(selected) ? names : names + [selected]
    }

    /// The palette for a theme name, the appearance's Default for any name
    /// it does not offer.
    public static func palette(named name: String, dark: Bool) -> AlacrittyPalette {
        palette(for: resolved(name, dark: dark))
    }

    /// `AlacrittyTheme.current()`: entries the theme defines, xterm's for the
    /// rest (every catalog theme defines 0–15 and nothing above), and its
    /// foreground, background and cursor. The theme's selection and
    /// cursor-text colours are not used, on macOS either: selection inverts
    /// the cell (`CellColors`), and the cursor's text is drawn in the
    /// background.
    static func palette(for definition: GhosttyThemeDefinition) -> AlacrittyPalette {
        var palette = AlacrittyPalette.xtermDefault(
            foreground: color(definition.foreground), background: color(definition.background),
            cursor: cursor(of: definition)
        )
        withUnsafeMutableBytes(of: &palette.palette) { raw in
            let entries = raw.bindMemory(to: UInt32.self)
            for (index, hex) in definition.palette where (0..<256).contains(index) {
                if let value = packed(hex: hex) { entries[index] = value }
            }
        }
        return palette
    }

    /// The window's own colours for a theme: the CSS named colours the
    /// shell's stylesheet uses. The accent is ANSI blue, then the cursor —
    /// `GhosttyThemeDefinition.accentNSColor` on macOS — made legible
    /// (`legible`), and the sidebar is the theme's background, except that
    /// the two Defaults keep the GitHub canvas-inset shades the app shipped
    /// with (`sidebarNSColor`).
    static func themeColors(named name: String, dark: Bool) -> ThemeColorValues {
        let definition = resolved(name, dark: dark)
        let palette = palette(for: definition)
        let sidebar: UInt32 = switch definition.name {
        case ThemeNames.defaultDark: 0x010409
        case ThemeNames.defaultLight: 0xf6f8fa
        default: palette.background
        }
        let accent = legible(accent(of: definition), toward: palette.foreground, on: [palette.background, sidebar])
        return ThemeColorValues(
            background: palette.background, foreground: palette.foreground, accent: accent,
            added: TerminalPalette.color(2, in: palette), removed: TerminalPalette.color(1, in: palette),
            sidebar: sidebar
        )
    }

    /// Every theme offered, dark ones first, with the colours
    /// `terminal +themes` draws its swatches in — the catalog's own hex
    /// strings, as macOS writes them to its `themes.json`.
    public static func listing() -> [ThemeListing] {
        darkDefinitions.map { ThemeListing($0, isDark: true) } + lightDefinitions.map { ThemeListing($0, isDark: false) }
    }

    // MARK: - Resolution

    private static func resolved(_ name: String, dark: Bool) -> GhosttyThemeDefinition {
        definition(named: name, dark: dark) ?? (dark ? defaultDark : defaultLight)
    }

    private static func resolve(_ names: [String], default: GhosttyThemeDefinition) -> [GhosttyThemeDefinition] {
        names.compactMap { name in
            name == `default`.name ? `default` : GhosttyThemeCatalog.theme(named: name)
        }
    }

    /// `Theme.terminalDefault`: a copy of a catalog theme under a
    /// Terminal-owned name. Should the catalog lose the original, the
    /// palette the pane ships with stands in, as `Theme.fallback` does.
    private static func terminalDefault(named name: String, from catalogName: String, dark: Bool) -> GhosttyThemeDefinition {
        guard let base = GhosttyThemeCatalog.theme(named: catalogName) else {
            let palette = TerminalPalette.palette(dark: dark)
            return GhosttyThemeDefinition(
                name: name, background: hex(palette.background), foreground: hex(palette.foreground),
                cursorColor: hex(palette.cursor),
                palette: Dictionary(uniqueKeysWithValues: (0..<16).map { ($0, hex(TerminalPalette.color($0, in: palette))) })
            )
        }
        return GhosttyThemeDefinition(
            name: name, background: base.background, foreground: base.foreground, cursorColor: base.cursorColor,
            cursorText: base.cursorText, selectionBackground: base.selectionBackground,
            selectionForeground: base.selectionForeground, palette: base.palette
        )
    }

    // MARK: - Colours

    /// `accentNSColor`: ANSI blue, then the cursor colour, then the
    /// foreground for a palette that defines neither.
    static func accent(of definition: GhosttyThemeDefinition) -> UInt32 {
        (definition.palette[4] ?? definition.cursorColor).map(color) ?? color(definition.foreground)
    }

    /// The shell draws the accent as text and outlines — a commit hash, a
    /// folder icon, the focused pane's ring — on the background and the
    /// sidebar. A theme whose blue reads under 3:1 there (Material Dark,
    /// Ayu Light, Everforest Light Med, Nord Light) has it mixed toward its
    /// foreground just far enough to reach 3:1, which every theme's
    /// foreground does on its own background. macOS draws such an accent
    /// unchanged; every other theme's is exactly macOS's.
    static func legible(_ color: UInt32, toward foreground: UInt32, on backgrounds: [UInt32]) -> UInt32 {
        var candidate = color
        var amount = 0.0
        while amount < 1, backgrounds.contains(where: { contrast(candidate, $0) < minimumContrast }) {
            amount += 0.05
            candidate = mix(color, foreground, amount)
        }
        return candidate
    }

    /// WCAG's threshold for large text and interface graphics.
    static let minimumContrast = 3.0

    /// WCAG 2's contrast ratio of two opaque colours, 1 to 21.
    static func contrast(_ lhs: UInt32, _ rhs: UInt32) -> Double {
        func luminance(_ value: UInt32) -> Double {
            func channel(_ shift: UInt32) -> Double {
                let c = Double((value >> shift) & 0xff) / 255
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }
        let (a, b) = (luminance(lhs), luminance(rhs))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// `base` moved `amount` of the way to `other`, per channel.
    static func mix(_ base: UInt32, _ other: UInt32, _ amount: Double) -> UInt32 {
        func channel(_ shift: UInt32) -> UInt32 {
            let from = Double((base >> shift) & 0xff), to = Double((other >> shift) & 0xff)
            return UInt32((from + (to - from) * amount).rounded()) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }

    /// `cursorNSColor`: the theme's cursor colour, else the accent.
    static func cursor(of definition: GhosttyThemeDefinition) -> UInt32 {
        definition.cursorColor.map(color) ?? accent(of: definition)
    }

    /// `GhosttyThemeDefinition.isDark`, whose file this build leaves out:
    /// whether the background's perceived luminance is under half. The
    /// catalog sorts its themes into the two appearances by it.
    static func isDark(_ definition: GhosttyThemeDefinition) -> Bool {
        guard let value = packed(hex: definition.background) else { return true }
        let luminance = 0.299 * Double((value >> 16) & 0xff) + 0.587 * Double((value >> 8) & 0xff)
            + 0.114 * Double(value & 0xff)
        return luminance < 128
    }

    /// `GhosttyThemeDefinition.nsColor`: magenta flags a malformed catalog
    /// entry unmistakably, as on macOS.
    private static func color(_ hex: String) -> UInt32 {
        packed(hex: hex) ?? 0xff00ff
    }

    /// `AlacrittyTheme.packed(hex:)`: six hex digits, with or without `#`.
    static func packed(hex: String) -> UInt32? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return value
    }

    private static func hex(_ value: UInt32) -> String {
        String(format: "%06x", value & 0xff_ffff)
    }
}

/// One theme as `terminal +themes` lists it.
public struct ThemeListing: Equatable, Sendable {
    public var name: String
    public var isDark: Bool
    /// The catalog's hex, without `#`, as macOS writes it.
    public var background: String
    public var foreground: String

    init(_ definition: GhosttyThemeDefinition, isDark: Bool) {
        name = definition.name
        self.isDark = isDark
        background = definition.background
        foreground = definition.foreground
    }
}

/// `ThemeColors` as RGB values, before they become CSS strings.
struct ThemeColorValues: Equatable {
    var background: UInt32
    var foreground: UInt32
    var accent: UInt32
    var added: UInt32
    var removed: UInt32
    var sidebar: UInt32
}

/// Byte-wise equality for the bridge's palette, a C struct Swift does not
/// compare.
func palettesEqual(_ lhs: AlacrittyPalette, _ rhs: AlacrittyPalette) -> Bool {
    withUnsafeBytes(of: lhs) { left in
        withUnsafeBytes(of: rhs) { right in left.elementsEqual(right) }
    }
}
