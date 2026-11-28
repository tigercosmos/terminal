//
//  ThemeCatalogTests.swift
//  TerminalLinux
//

import AlacrittyHost
import CTerminalAlacritty
import Foundation
import GhosttyTheme
import TerminalPane
import Testing
import WorkspaceModel

@testable import ShellSettings

/// `ThemeCatalog`: every theme Settings offers, name to palette, against the
/// catalog in `Vendor/libghostty-spm` and against macOS's rules for turning
/// one into the other. No display.
struct ThemeCatalogTests {
    private func entry(_ index: Int, _ palette: AlacrittyPalette) -> UInt32 {
        TerminalPalette.color(index, in: palette)
    }

    private func hex(_ text: String) -> UInt32 {
        UInt32(text, radix: 16)!
    }

    @Test func eachAppearanceOffersWhatMacOSOffersInItsOrder() {
        #expect(ThemeCatalog.names(dark: true) == ThemeNames.dark)
        #expect(ThemeCatalog.names(dark: false) == ThemeNames.light)
        #expect(ThemeCatalog.names(dark: true).count == 30)
        #expect(ThemeCatalog.names(dark: false).count == 30)
        // macOS's own derivation (`Theme.commonDarkThemes`): the catalog's
        // order, filtered by the background's luminance.
        let dark = GhosttyThemeCatalog.allThemes.filter { ThemeCatalog.isDark($0) && ThemeNames.dark.contains($0.name) }
        let light = GhosttyThemeCatalog.allThemes.filter { !ThemeCatalog.isDark($0) && ThemeNames.light.contains($0.name) }
        #expect([ThemeNames.defaultDark] + dark.map(\.name) == ThemeNames.dark)
        #expect([ThemeNames.defaultLight] + light.map(\.name) == ThemeNames.light)
        // `terminal +themes --list` prints these, dark first.
        let listing = ThemeCatalog.listing()
        #expect(listing.filter(\.isDark).map(\.name) == ThemeNames.dark)
        #expect(listing.filter { !$0.isDark }.map(\.name) == ThemeNames.light)
        #expect(listing.first { $0.name == "Dracula" }?.background == "282a36")
    }

    /// All 60: 0–15 from the theme, 16–255 xterm's, its foreground,
    /// background and cursor — and no two names drawing the same palette.
    @Test func everyNameDrawsItsOwnPalette() throws {
        let xterm = AlacrittyPalette.xtermDefault()
        var seen: [[UInt32]: String] = [:]
        for dark in [true, false] {
            for name in ThemeCatalog.names(dark: dark) {
                let catalogName = switch name {
                case ThemeNames.defaultDark: "GitHub Dark Default"
                case ThemeNames.defaultLight: "GitHub Light Default"
                default: name
                }
                let definition = try #require(GhosttyThemeCatalog.theme(named: catalogName), "\(name)")
                let palette = ThemeCatalog.palette(named: name, dark: dark)
                for index in 0..<16 {
                    #expect(entry(index, palette) == hex(try #require(definition.palette[index])), "\(name) \(index)")
                }
                for index in 16..<256 {
                    #expect(entry(index, palette) == entry(index, xterm), "\(name) \(index)")
                }
                #expect(palette.foreground == hex(definition.foreground), "\(name)")
                #expect(palette.background == hex(definition.background), "\(name)")
                #expect(palette.cursor == hex(try #require(definition.cursorColor)), "\(name)")
                #expect(ThemeCatalog.isDark(definition) == dark, "\(name) is in the \(dark ? "dark" : "light") list")

                let key = (0..<16).map { entry($0, palette) } + [palette.foreground, palette.background, palette.cursor]
                #expect(seen[key] == nil, "\(name) draws the same as \(seen[key] ?? "")")
                seen[key] = name
            }
        }
        #expect(seen.count == 60)
    }

    @Test func spotChecksAgainstTheCatalogsOwnValues() {
        let dracula = ThemeCatalog.palette(named: "Dracula", dark: true)
        #expect(dracula.background == 0x282a36)
        #expect(dracula.foreground == 0xf8f8f2)
        #expect(dracula.cursor == 0xf8f8f2)
        #expect(entry(1, dracula) == 0xff5555)
        #expect(entry(4, dracula) == 0xbd93f9)
        #expect(entry(16, dracula) == 0x000000)
        #expect(entry(231, dracula) == 0xffffff)
        #expect(entry(232, dracula) == 0x080808)
        let latte = ThemeCatalog.palette(named: "Catppuccin Latte", dark: false)
        #expect(latte.background == 0xeff1f5)
        #expect(latte.cursor == 0xdc8a78)
        #expect(entry(2, latte) == 0x40a02b)
    }

    /// The Defaults are the catalog's GitHub Default palettes, which the
    /// pane's own `TerminalPalette` writes out for before settings exist.
    @Test func theDefaultsAreTheCatalogsGitHubDefaults() {
        #expect(palettesEqual(ThemeCatalog.palette(named: ThemeNames.defaultDark, dark: true), TerminalPalette.dark))
        #expect(palettesEqual(ThemeCatalog.palette(named: ThemeNames.defaultLight, dark: false), TerminalPalette.light))
        #expect(ThemeCatalog.defaultDark.name == ThemeNames.defaultDark)
        #expect(ThemeCatalog.defaultDark.background == GhosttyThemeCatalog.theme(named: "GitHub Dark Default")?.background)
    }

    /// A name the appearance does not offer — unknown, or the other
    /// appearance's — draws that appearance's Default.
    @Test func anUnofferedNameDrawsTheDefault() {
        for name in ["No Such Theme", "", "Nord Light", "GitHub Dark Default"] {
            #expect(palettesEqual(ThemeCatalog.palette(named: name, dark: true), TerminalPalette.dark), "\(name)")
            #expect(!ThemeCatalog.isDrawable(name, dark: true))
        }
        #expect(palettesEqual(ThemeCatalog.palette(named: "Dracula", dark: false), TerminalPalette.light))
        #expect(ThemeCatalog.themeColors(named: "Dracula", dark: false) == ThemeCatalog.themeColors(
            named: ThemeNames.defaultLight, dark: false
        ))
    }

    /// `AlacrittyTheme.current()` and the colour accessors' fallbacks, on
    /// definitions the 58 do not exercise: entries the theme leaves out or
    /// spells wrong are xterm's, a missing cursor is the accent, a missing
    /// blue is the cursor, then the foreground, and a malformed foreground
    /// or background is magenta.
    @Test func undefinedAndMalformedColoursFallBackAsOnMacOS() {
        let sparse = GhosttyThemeDefinition(
            name: "Sparse", background: "#101010", foreground: "e0e0e0",
            palette: [1: "#aa0000", 2: "nonsense", 300: "ffffff", 17: "123456"]
        )
        let palette = ThemeCatalog.palette(for: sparse)
        #expect(palette.background == 0x101010)
        #expect(entry(1, palette) == 0xaa0000)
        #expect(entry(2, palette) == 0x00cd00)
        #expect(entry(4, palette) == 0x0000ee)
        #expect(entry(17, palette) == 0x123456)
        // No blue and no cursor: the foreground is both.
        #expect(palette.cursor == 0xe0e0e0)
        #expect(ThemeCatalog.accent(of: sparse) == 0xe0e0e0)

        let cursorOnly = GhosttyThemeDefinition(name: "C", background: "000000", foreground: "ffffff", cursorColor: "00ff00")
        #expect(ThemeCatalog.accent(of: cursorOnly) == 0x00ff00)
        let blueOnly = GhosttyThemeDefinition(name: "B", background: "000000", foreground: "ffffff", palette: [4: "3333ff"])
        #expect(ThemeCatalog.palette(for: blueOnly).cursor == 0x3333ff)

        let broken = GhosttyThemeDefinition(name: "X", background: "12345", foreground: "zzzzzz")
        #expect(ThemeCatalog.palette(for: broken).background == 0xff00ff)
        #expect(ThemeCatalog.palette(for: broken).foreground == 0xff00ff)
    }

    @Test func theChromeColoursFollowMacOS() {
        // The Defaults keep the canvas-inset sidebar; every other theme's
        // sidebar is its background.
        let defaultDark = ThemeCatalog.themeColors(named: ThemeNames.defaultDark, dark: true)
        #expect(defaultDark.sidebar == 0x010409)
        #expect(defaultDark.accent == 0x58a6ff)
        #expect(ThemeCatalog.themeColors(named: ThemeNames.defaultLight, dark: false).sidebar == 0xf6f8fa)
        let original = ThemeCatalog.themeColors(named: "GitHub Dark", dark: true)
        #expect(original.sidebar == original.background)
        let dracula = ThemeCatalog.themeColors(named: "Dracula", dark: true)
        #expect(dracula == ThemeColorValues(
            background: 0x282a36, foreground: 0xf8f8f2, accent: 0xbd93f9, added: 0x50fa7b, removed: 0xff5555,
            sidebar: 0x282a36
        ))
    }

    /// The text every theme draws in the shell — terminal and editor text,
    /// diff rows, the sidebar's labels, the accent — reads at 3:1 or better
    /// on what it is drawn over, all 60.
    ///
    /// The accent is the one adjusted to get there: Material Dark, Ayu
    /// Light, Everforest Light Med and Nord Light have a blue under 3:1 on
    /// their own background, macOS's accent as it is; everywhere else it is
    /// exactly macOS's. The themes' own ANSI colours, which shell output
    /// and the editor's syntax use, are the theme author's and are not
    /// checked: many themes have a bright black under 3:1 by design.
    @Test func everyThemesInterfaceTextIsLegible() {
        // libadwaita's window text: white in dark, 80% black in light.
        func sidebarText(_ background: UInt32, dark: Bool) -> UInt32 {
            dark ? 0xffffff : over(0x000000, 0.8, background)
        }
        var adjusted: [String] = []
        for dark in [true, false] {
            for name in ThemeCatalog.names(dark: dark) {
                let colors = ThemeCatalog.themeColors(named: name, dark: dark)
                let checks: [(String, UInt32, UInt32)] = [
                    ("text", colors.foreground, colors.background),
                    ("sidebar text", sidebarText(colors.sidebar, dark: dark), colors.sidebar),
                    ("diff text on an added row", colors.foreground, over(colors.added, 0.16, colors.background)),
                    ("diff text on a removed row", colors.foreground, over(colors.removed, 0.16, colors.background)),
                    ("accent on the background", colors.accent, colors.background),
                    ("accent on the sidebar", colors.accent, colors.sidebar),
                ]
                for (role, text, background) in checks {
                    let ratio = contrast(text, background)
                    #expect(ratio >= 3, "\(name): \(role) is \(String(format: "%.2f", ratio)):1")
                }
                let definition = ThemeCatalog.definition(named: name, dark: dark)!
                if colors.accent != ThemeCatalog.accent(of: definition) { adjusted.append(name) }
            }
        }
        #expect(adjusted == ["Material Dark", "Ayu Light", "Everforest Light Med", "Nord Light"])
    }

    // MARK: - An independent contrast

    /// WCAG 2.x relative luminance and contrast, written out here rather
    /// than taken from the code under test.
    private func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func linear(_ c: UInt32) -> Double {
            let v = Double(c) / 255
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        func luminance(_ c: UInt32) -> Double {
            0.2126 * linear((c >> 16) & 0xff) + 0.7152 * linear((c >> 8) & 0xff) + 0.0722 * linear(c & 0xff)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func over(_ top: UInt32, _ alpha: Double, _ bottom: UInt32) -> UInt32 {
        func channel(_ shift: UInt32) -> UInt32 {
            let t = Double((top >> shift) & 0xff), b = Double((bottom >> shift) & 0xff)
            return UInt32((t * alpha + b * (1 - alpha)).rounded()) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }
}
