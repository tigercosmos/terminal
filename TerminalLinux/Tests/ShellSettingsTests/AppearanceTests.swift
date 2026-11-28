//
//  AppearanceTests.swift
//  TerminalLinux
//

import CGtk
import CTerminalAlacritty
import Foundation
import GtkInterop
import GtkTestSupport
import PaneGlyphs
import ShellInterfaces
import TerminalPane
import Testing
import WorkspaceModel

@testable import ShellSettings

/// `Appearance`: what terminals and the shell's CSS are drawn with, and how
/// it follows the settings and the style manager. The first group needs no
/// display — there is no style manager, so the theme setting alone decides
/// light or dark.
@Suite(.serialized)
struct AppearanceTests {
    @Test func theTerminalAppearanceFollowsTheSettings() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try temporary.settings()
        let appearance = Appearance(settings: settings, styleManager: nil)

        // macOS's defaults, which the shared type's own init also has.
        var terminal = appearance.terminal
        #expect(terminal.font?.size == 13)
        #expect(terminal.font?.fontThicken == false)
        #expect(terminal.cursorShape == 0)
        #expect(terminal.cursorBlinking)
        #expect(!terminal.pasteProtection)
        #expect(palettesEqual(terminal.darkPalette, TerminalPalette.dark))
        #expect(palettesEqual(terminal.lightPalette, TerminalPalette.light))
        #expect(appearance.isDark) // "system" with no style manager

        settings.fontSize = 17
        settings.fontThicken = true
        settings.cursorShape = .bar
        settings.cursorBlinking = false
        settings.pasteProtection = true
        appearance.update()
        terminal = appearance.terminal
        #expect(terminal.font?.size == 17)
        #expect(terminal.font?.fontThicken == true)
        // The bridge's encoding: 0 block, 1 underline, 2 beam.
        #expect(terminal.cursorShape == 2)
        #expect(!terminal.cursorBlinking)
        #expect(terminal.pasteProtection)
        settings.cursorShape = .underline
        appearance.update()
        #expect(appearance.terminal.cursorShape == 1)
    }

    @Test func aChangeIsPublishedOncePerBurst() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try temporary.settings()
        let appearance = Appearance(settings: settings, styleManager: nil)
        let published = Log<TerminalAppearance>()
        let history = Log<Bool>()
        appearance.onChange = { published.append($0) }
        appearance.onReplaysHistoryChange = { history.append($0) }

        settings.adjustFontSize(by: 1)
        drainMainLoop()
        #expect(published.entries.count == 1)
        #expect(published.entries.last?.font?.size == 14)

        // Several properties at once, as Reset to Defaults changes them:
        // still one value, after all of them.
        settings.cursorBlinking = false
        settings.pasteProtection = true
        settings.fontThicken = true
        drainMainLoop()
        #expect(published.entries.count == 2)
        #expect(published.entries.last?.pasteProtection == true)
        #expect(published.entries.last?.cursorBlinking == false)

        settings.resetToDefaults()
        drainMainLoop()
        #expect(published.entries.count == 3)
        #expect(published.entries.last?.font?.size == 13)

        // A setting terminals do not draw with publishes nothing.
        settings.wrapLines = true
        settings.sidebarFontSize = 15
        drainMainLoop()
        #expect(published.entries.count == 3)

        // Setting a value to what it already is publishes nothing either.
        settings.fontSize = 13
        drainMainLoop()
        #expect(published.entries.count == 3)

        #expect(history.entries.isEmpty)
        settings.restoreTerminalHistory = true
        drainMainLoop()
        #expect(history.entries == [true])
        #expect(appearance.replaysHistory)
        #expect(published.entries.count == 3)
    }

    @Test func theShellColoursComeFromTheDefaultThemes() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try temporary.settings()
        let appearance = Appearance(settings: settings, styleManager: nil)
        let colors = Log<ThemeColors>()
        appearance.onThemeColorsChange = { colors.append($0) }

        #expect(appearance.themeColors.terminalBackground == "#0d1117")
        #expect(appearance.themeColors.terminalForeground == "#e6edf3")
        #expect(appearance.themeColors.accent == "#58a6ff")
        #expect(appearance.themeColors.sidebarBackground == "#010409")

        settings.theme = .light
        drainMainLoop()
        #expect(!appearance.isDark)
        #expect(appearance.themeColors.terminalBackground == "#ffffff")
        #expect(appearance.themeColors.sidebarBackground == "#f6f8fa")
        #expect(colors.entries.count == 1)
        // Every value GDK parses, so `StyleSheets` defines all six.
        #expect(appearance.themeColors.defineColorRules().invalid.isEmpty)
    }

    @Test func aCatalogThemeIsDrawnAndKeptInTheFile() throws {
        let temporary = TemporaryPaths()
        // Left behind, as test directories are: nothing here deletes a tree.
        let settings = try temporary.settings(writing: "theme-dark = \"Dracula\"\nfont-size = 13\n")
        #expect(settings.themeDark == "Dracula")
        let appearance = Appearance(settings: settings, styleManager: nil)
        #expect(palettesEqual(appearance.terminal.darkPalette, ThemeCatalog.palette(named: "Dracula", dark: true)))
        #expect(appearance.terminal.darkPalette.background == 0x282a36)
        #expect(appearance.themeColors.terminalBackground == "#282a36")
        #expect(appearance.themeColors.sidebarBackground == "#282a36")
        #expect(palettesEqual(appearance.terminal.lightPalette, TerminalPalette.light))
        #expect(ThemeCatalog.pickerNames(selected: "Dracula", dark: true) == ThemeNames.dark)
        settings.fontSize = 14
        #expect(try temporary.fileText().contains("theme-dark = \"Dracula\""))
    }

    /// An unknown name in the file — a newer build's theme, a typo — draws
    /// the Default, and loading leaves the file alone, as on macOS.
    @Test func anUnknownNameDrawsTheDefaultWithoutRewritingTheFile() throws {
        let temporary = TemporaryPaths()
        // Left behind, as test directories are: nothing here deletes a tree.
        let text = "theme-dark = \"No Such Theme\"\ntheme-light = \"Dracula\"\nfont-size = 13\n"
        let settings = try temporary.settings(writing: text)
        let appearance = Appearance(settings: settings, styleManager: nil)
        appearance.update()
        drainMainLoop()
        #expect(palettesEqual(appearance.terminal.darkPalette, TerminalPalette.dark))
        #expect(palettesEqual(appearance.terminal.lightPalette, TerminalPalette.light))
        #expect(appearance.themeColors.terminalBackground == "#0d1117")
        #expect(try temporary.fileText() == text)
    }

    /// `theme`, `theme-dark` and `theme-light` through the file and back:
    /// a relaunch draws what was chosen.
    @Test func theThemeSettingsRoundTripThroughTheFile() throws {
        let temporary = TemporaryPaths()
        // Left behind, as test directories are: nothing here deletes a tree.
        let settings = try temporary.settings()
        settings.themeDark = "Nord"
        settings.themeLight = "GitHub"
        settings.theme = .light
        let file = try temporary.fileText()
        #expect(file.contains("theme = \"light\"\n"))
        #expect(file.contains("theme-dark = \"Nord\"\n"))
        #expect(file.contains("theme-light = \"GitHub\"\n"))

        let relaunched = AppSettings(paths: temporary.paths)
        #expect(relaunched.theme == .light)
        #expect(relaunched.themeDark == "Nord")
        #expect(relaunched.themeLight == "GitHub")
        let appearance = Appearance(settings: relaunched, styleManager: nil)
        #expect(!appearance.isDark)
        #expect(palettesEqual(appearance.terminal.darkPalette, ThemeCatalog.palette(named: "Nord", dark: true)))
        #expect(palettesEqual(appearance.terminal.lightPalette, ThemeCatalog.palette(named: "GitHub", dark: false)))
        #expect(appearance.themeColors.terminalBackground == "#f4f4f4")
    }

    /// `terminal +themes`'s preview: shown everywhere a theme shows, in its
    /// own appearance, never written; ended, everything is as saved.
    @Test func aPreviewShowsAThemeWithoutSavingIt() throws {
        let temporary = TemporaryPaths()
        // Left behind, as test directories are: nothing here deletes a tree.
        let settings = try temporary.settings(writing: "theme-dark = \"Nord\"\nfont-size = 13\n")
        let appearance = Appearance(settings: settings, styleManager: nil)
        let published = Log<TerminalAppearance>()
        let colors = Log<ThemeColors>()
        appearance.onChange = { published.append($0) }
        appearance.onThemeColorsChange = { colors.append($0) }
        let saved = appearance.terminal
        let file = try temporary.fileText()
        #expect(appearance.isDark)

        // A light theme, previewed from a dark session: the light
        // appearance for as long as it lasts.
        #expect(appearance.beginPreview(theme: "Catppuccin Latte", dark: false))
        #expect(appearance.preview == ThemePreview(name: "Catppuccin Latte", dark: false))
        #expect(!appearance.isDark)
        #expect(appearance.terminal.lightPalette.background == 0xeff1f5)
        #expect(palettesEqual(appearance.terminal.darkPalette, saved.darkPalette))
        #expect(appearance.themeColors.terminalBackground == "#eff1f5")
        #expect(published.entries.count == 1)
        #expect(colors.entries.count == 1)
        #expect(settings.themeLight == ThemeNames.defaultLight)

        // The next one replaces it; a name the appearance lacks changes
        // nothing.
        #expect(appearance.beginPreview(theme: "Dracula", dark: true))
        #expect(appearance.isDark)
        #expect(appearance.terminal.darkPalette.background == 0x282a36)
        #expect(palettesEqual(appearance.terminal.lightPalette, saved.lightPalette))
        #expect(!appearance.beginPreview(theme: "Dracula", dark: false))
        #expect(!appearance.beginPreview(theme: "No Such Theme", dark: true))
        #expect(appearance.preview?.name == "Dracula")

        appearance.endPreview()
        drainMainLoop()
        #expect(appearance.preview == nil)
        #expect(appearance.isDark)
        #expect(Appearance.isSame(appearance.terminal, saved))
        #expect(appearance.themeColors.terminalBackground == "#2e3440")
        #expect(try temporary.fileText() == file)
        #expect(settings.themeDark == "Nord")

        // Saving ends the preview and writes the one setting.
        #expect(appearance.beginPreview(theme: "Rose Pine Dawn", dark: false))
        #expect(appearance.save(theme: "Rose Pine Dawn", dark: false))
        drainMainLoop()
        #expect(appearance.preview == nil)
        #expect(settings.themeLight == "Rose Pine Dawn")
        #expect(try temporary.fileText().contains("theme-light = \"Rose Pine Dawn\""))
        #expect(appearance.isDark)
        #expect(!appearance.save(theme: "Rose Pine Dawn", dark: true))
        #expect(settings.themeDark == "Nord")
    }

    // MARK: - With libadwaita's style manager

    @Test(.enabled("needs a display") { await TestDisplay.check() })
    func thePaletteFollowsTheStyleManagerAndTheThemeChoice() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let manager = try #require(Appearance.defaultStyleManager())
        defer { adw_style_manager_set_color_scheme(manager, ADW_COLOR_SCHEME_DEFAULT) }
        let problemsBefore = LogWatch.problems.count
        let settings = try temporary.settings()
        let appearance = Appearance(settings: settings, styleManager: manager)
        let colors = Log<ThemeColors>()
        appearance.onThemeColorsChange = { colors.append($0) }
        #expect(adw_style_manager_get_color_scheme(manager) == ADW_COLOR_SCHEME_DEFAULT)

        // The system — here, someone else forcing the scheme — flips dark.
        adw_style_manager_set_color_scheme(manager, ADW_COLOR_SCHEME_FORCE_DARK)
        drainMainLoop()
        #expect(appearance.isDark)
        #expect(appearance.themeColors.terminalBackground == "#0d1117")
        adw_style_manager_set_color_scheme(manager, ADW_COLOR_SCHEME_FORCE_LIGHT)
        drainMainLoop()
        #expect(!appearance.isDark)
        #expect(appearance.themeColors.terminalBackground == "#ffffff")

        // The theme setting drives the scheme itself.
        settings.theme = .dark
        drainMainLoop()
        #expect(adw_style_manager_get_color_scheme(manager) == ADW_COLOR_SCHEME_FORCE_DARK)
        #expect(appearance.isDark)
        #expect(appearance.themeColors.terminalBackground == "#0d1117")
        settings.theme = .light
        drainMainLoop()
        #expect(adw_style_manager_get_color_scheme(manager) == ADW_COLOR_SCHEME_FORCE_LIGHT)
        #expect(!appearance.isDark)
        settings.theme = .system
        drainMainLoop()
        #expect(adw_style_manager_get_color_scheme(manager) == ADW_COLOR_SCHEME_DEFAULT)

        // Each flip was one colour change, never a repeat.
        for (previous, next) in zip(colors.entries, colors.entries.dropFirst()) {
            #expect(previous != next)
        }
        #expect(LogWatch.problems.count == problemsBefore)
    }

    /// A preview forces its appearance on the style manager, as macOS
    /// forces `NSApp.appearance`, and hands the scheme back after.
    @Test(.enabled("needs a display") { await TestDisplay.check() })
    func aPreviewForcesItsAppearanceUntilItEnds() throws {
        let temporary = TemporaryPaths()
        // Left behind, as test directories are: nothing here deletes a tree.
        let manager = try #require(Appearance.defaultStyleManager())
        defer { adw_style_manager_set_color_scheme(manager, ADW_COLOR_SCHEME_DEFAULT) }
        adw_style_manager_set_color_scheme(manager, ADW_COLOR_SCHEME_DEFAULT)
        let settings = try temporary.settings(writing: "theme = \"dark\"\nfont-size = 13\n")
        let appearance = Appearance(settings: settings, styleManager: manager)
        #expect(adw_style_manager_get_color_scheme(manager) == ADW_COLOR_SCHEME_FORCE_DARK)

        #expect(appearance.beginPreview(theme: "Gruvbox Light", dark: false))
        #expect(adw_style_manager_get_color_scheme(manager) == ADW_COLOR_SCHEME_FORCE_LIGHT)
        #expect(!appearance.isDark)
        #expect(appearance.themeColors.terminalBackground == "#fbf1c7")
        appearance.endPreview()
        #expect(adw_style_manager_get_color_scheme(manager) == ADW_COLOR_SCHEME_FORCE_DARK)
        #expect(appearance.isDark)
        #expect(appearance.themeColors.terminalBackground == "#0d1117")
        #expect(settings.theme == .dark)
    }

    @Test(.enabled("needs a display") { await TestDisplay.check() })
    func theColoursReachTheStyleSheets() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let manager = try #require(Appearance.defaultStyleManager())
        defer { adw_style_manager_set_color_scheme(manager, ADW_COLOR_SCHEME_DEFAULT) }
        let sheets = try #require(StyleSheets())
        let settings = try temporary.settings(writing: "theme = \"light\"\nfont-size = 13\n")
        let appearance = Appearance(settings: settings, styleManager: manager, styleSheets: sheets)
        #expect(appearance.themeColors.terminalBackground == "#ffffff")
        #expect(adw_style_manager_get_dark(manager) == 0)
        sheets.remove()
    }
}

