//
//  Appearance.swift
//  TerminalLinux
//
//  The behaviour of terminal/Theme.swift (`AppTheme.nsAppearance`, the
//  selected pair of themes, the window colours derived from them),
//  terminal/TerminalFont.swift and terminal/TerminalCursorSettings.swift at
//  c8401e4, as one source the Linux shell reads.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CTerminalAlacritty
import Foundation
import GtkInterop
import PaneGlyphs
import ShellInterfaces
import TerminalPane
import WorkspaceModel

/// How the app looks, derived from `AppSettings` and the system's light or
/// dark: the terminals' `TerminalAppearance` (font, both palettes, cursor,
/// paste protection), the shell's CSS colours, and libadwaita's colour
/// scheme.
///
/// On macOS the theme setting overrides `NSApp.appearance`, and everything
/// follows from that. Here it sets `AdwStyleManager`'s colour scheme —
/// system follows the desktop, light and dark force one — and everything
/// that switches with light and dark, the terminals included, follows the
/// style manager's `dark`. So this object never picks a terminal palette
/// itself: it hands both over and lets the sessions factory choose.
///
/// Changes are published once per burst: a setting change (or `Reset to
/// Defaults`, which changes many) is recomputed on one high-priority idle,
/// ahead of GTK's next frame, and each callback runs only when its own value
/// actually changed. The callbacks do not run for the initial values; read
/// `terminal`, `themeColors` and `replaysHistory` at setup.
///
/// Ownership: the app keeps one for its whole life. It holds `settings`
/// strongly and the style manager's handler weakly; `deinit` disconnects.
///
/// Threading: main actor.
public final class Appearance {
    public let settings: AppSettings

    /// What every terminal is drawn with; see `onChange`.
    public private(set) var terminal: TerminalAppearance
    /// The shell's named CSS colours for the current light or dark.
    public private(set) var themeColors: ThemeColors
    /// The style manager's answer: the system's preference folded with the
    /// theme setting. Without a style manager (no display), the setting
    /// alone, with "system" taken as dark, the pane's own default.
    public private(set) var isDark: Bool
    /// `AppSettings.restoreTerminalHistory`, for the sessions factory's
    /// `replaysHistory`.
    public private(set) var replaysHistory: Bool
    /// The theme `terminal +themes` is showing without having saved it, if
    /// any; see `beginPreview(theme:dark:)`.
    public private(set) var preview: ThemePreview?

    /// The terminals' appearance changed: hand it to the sessions factory
    /// (`factory.appearance = $0`), which re-applies it to every live
    /// terminal.
    public var onChange: (@MainActor (TerminalAppearance) -> Void)?
    /// The shell's colours changed, with the style manager's dark or the
    /// colour theme. Applied to `styleSheets` first when one is given.
    public var onThemeColorsChange: (@MainActor (ThemeColors) -> Void)?
    /// `replaysHistory` changed: forward it to the sessions factory.
    public var onReplaysHistoryChange: (@MainActor (Bool) -> Void)?

    /// Where the colours go, if anywhere: the app's style providers.
    public let styleSheets: StyleSheets?

    private let styleManager: OpaquePointer?
    /// The theme setting — or a preview's appearance — last handed to the
    /// style manager. The scheme is set only when that changes, so this
    /// object never undoes a scheme someone else set in between.
    private var appliedTheme: AppTheme
    private var styleHandler: gulong = 0
    private var subscription: AnyCancellable?
    /// At `G_PRIORITY_HIGH_IDLE`, ahead of GTK's layout and paint, so a
    /// change reaches the frame it was made for.
    private let idle = GLibIdle(priority: G_PRIORITY_HIGH_IDLE)
    private var colorValues: ThemeColorValues

    /// - Parameters:
    ///   - styleManager: libadwaita's default unless given; nil where there
    ///     is no display, so the derivation runs in a test without one.
    ///   - styleSheets: the app's providers, to keep `@term_bg` and the
    ///     rest in step; applied at once and on every colour change.
    public init(
        settings: AppSettings,
        styleManager: OpaquePointer? = Appearance.defaultStyleManager(),
        styleSheets: StyleSheets? = nil
    ) {
        self.settings = settings
        self.styleManager = styleManager
        self.styleSheets = styleSheets
        Self.applyColorScheme(settings.theme, to: styleManager)
        appliedTheme = settings.theme
        let dark = Self.readDark(styleManager, theme: settings.theme)
        isDark = dark
        terminal = Self.terminalAppearance(settings, preview: nil)
        colorValues = Self.colorValues(settings, dark: dark, preview: nil)
        themeColors = Self.cssColors(colorValues)
        replaysHistory = settings.restoreTerminalHistory
        styleSheets?.apply(themeColors)

        // `objectWillChange` fires before the property changes; the idle
        // runs after, and once for any number of changes.
        subscription = settings.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleUpdate() }
        }
        if let styleManager {
            styleHandler = GObjectSignal.onNotify(UnsafeMutableRawPointer(styleManager), property: "dark") {
                [weak self] in self?.scheduleUpdate()
            }
        }
    }

    deinit {
        // Main actor in practice: the app drops it on quit and a test on the
        // main actor.
        MainActor.assumeIsolated {
            idle.cancel()
            if let styleManager, styleHandler != 0 {
                g_signal_handler_disconnect(UnsafeMutableRawPointer(styleManager), styleHandler)
            }
        }
    }

    /// libadwaita's style manager, or nil when no display is open: asking
    /// for it then would log criticals.
    public static func defaultStyleManager() -> OpaquePointer? {
        guard gdk_display_get_default() != nil else { return nil }
        return adw_style_manager_get_default()
    }

    /// The palette Settings' choice draws for one appearance.
    public func palette(dark: Bool) -> AlacrittyPalette {
        dark ? terminal.darkPalette : terminal.lightPalette
    }

    /// Recomputes now rather than on the pending idle; what the idle runs.
    /// Public for a caller that must see a change take effect before
    /// returning to the main loop.
    public func update() {
        idle.cancel()
        let theme = effectiveTheme
        if theme != appliedTheme {
            appliedTheme = theme
            Self.applyColorScheme(theme, to: styleManager)
        }
        isDark = Self.readDark(styleManager, theme: theme)

        let newTerminal = Self.terminalAppearance(settings, preview: preview)
        if !Self.isSame(newTerminal, terminal) {
            terminal = newTerminal
            onChange?(newTerminal)
        }

        let newValues = Self.colorValues(settings, dark: isDark, preview: preview)
        if newValues != colorValues {
            colorValues = newValues
            themeColors = Self.cssColors(newValues)
            styleSheets?.apply(themeColors)
            onThemeColorsChange?(themeColors)
        }

        if settings.restoreTerminalHistory != replaysHistory {
            replaysHistory = settings.restoreTerminalHistory
            onReplaysHistoryChange?(replaysHistory)
        }
    }

    private func scheduleUpdate() {
        idle.schedule { [weak self] in self?.update() }
    }

    // MARK: - Previews

    /// Shows `name` for one appearance across the app — every terminal, the
    /// shell's colours — without saving it: `Theme.previewSelection` on
    /// macOS, for `terminal +themes`. The previewed appearance is forced for
    /// as long as the preview lasts, as macOS forces `NSApp.appearance`, so
    /// browsing light themes shows them even in a dark session.
    ///
    /// Nothing is written: a preview that is never ended — the app quits or
    /// crashes mid-preview — leaves the file as it was. Takes effect before
    /// returning. False, changing nothing, for a name that appearance does
    /// not offer.
    @discardableResult
    public func beginPreview(theme name: String, dark: Bool) -> Bool {
        guard ThemeCatalog.isDrawable(name, dark: dark) else { return false }
        preview = ThemePreview(name: name, dark: dark)
        update()
        return true
    }

    /// The saved themes and appearance again. Does nothing without a
    /// preview.
    public func endPreview() {
        guard preview != nil else { return }
        preview = nil
        update()
    }

    /// Saves `name` as the appearance's theme and ends any preview, in one
    /// update. False, changing nothing, for a name that appearance does not
    /// offer — the check macOS makes before saving.
    @discardableResult
    public func save(theme name: String, dark: Bool) -> Bool {
        guard ThemeCatalog.isDrawable(name, dark: dark) else { return false }
        if dark {
            if settings.themeDark != name { settings.themeDark = name }
        } else if settings.themeLight != name {
            settings.themeLight = name
        }
        preview = nil
        update()
        return true
    }

    /// What the style manager is set from: a preview's appearance while one
    /// lasts, the theme setting otherwise.
    private var effectiveTheme: AppTheme {
        preview.map { $0.dark ? .dark : .light } ?? settings.theme
    }

    // MARK: - Derivation

    /// The terminals' appearance for `settings`: the pane's font for the
    /// family, size and thickening; the selected theme per appearance, or the
    /// previewed one for its appearance; the default cursor in the bridge's
    /// encoding.
    static func terminalAppearance(_ settings: AppSettings, preview: ThemePreview?) -> TerminalAppearance {
        TerminalAppearance(
            font: PaneFont(
                family: settings.fontFamily, size: CGFloat(settings.fontSize), fontThicken: settings.fontThicken
            ),
            darkPalette: ThemeCatalog.palette(named: themeName(settings, dark: true, preview: preview), dark: true),
            lightPalette: ThemeCatalog.palette(named: themeName(settings, dark: false, preview: preview), dark: false),
            cursorShape: cursorShapeValue(settings.cursorShape),
            cursorBlinking: settings.cursorBlinking,
            pasteProtection: settings.pasteProtection
        )
    }

    /// `TerminalCursorShape.alacrittyValue` on macOS; it has to agree with
    /// `configured_cursor_style` in the bridge.
    static func cursorShapeValue(_ shape: TerminalCursorShape) -> UInt8 {
        switch shape {
        case .block: 0
        case .underline: 1
        case .bar: 2
        }
    }

    static func isSame(_ lhs: TerminalAppearance, _ rhs: TerminalAppearance) -> Bool {
        lhs.font == rhs.font && palettesEqual(lhs.darkPalette, rhs.darkPalette)
            && palettesEqual(lhs.lightPalette, rhs.lightPalette) && lhs.cursorShape == rhs.cursorShape
            && lhs.cursorBlinking == rhs.cursorBlinking && lhs.pasteProtection == rhs.pasteProtection
    }

    private static func colorValues(_ settings: AppSettings, dark: Bool, preview: ThemePreview?) -> ThemeColorValues {
        ThemeCatalog.themeColors(named: themeName(settings, dark: dark, preview: preview), dark: dark)
    }

    private static func themeName(_ settings: AppSettings, dark: Bool, preview: ThemePreview?) -> String {
        if let preview, preview.dark == dark { return preview.name }
        return dark ? settings.themeDark : settings.themeLight
    }

    private static func cssColors(_ values: ThemeColorValues) -> ThemeColors {
        func hex(_ value: UInt32) -> String { String(format: "#%06x", value & 0xff_ffff) }
        return ThemeColors(
            terminalBackground: hex(values.background), terminalForeground: hex(values.foreground),
            accent: hex(values.accent), added: hex(values.added), removed: hex(values.removed),
            sidebarBackground: hex(values.sidebar)
        )
    }

    // MARK: - Style manager

    /// `AppTheme.nsAppearance`: system hands the choice back to the desktop,
    /// light and dark force one. Skipped when the scheme already matches,
    /// since every set re-resolves libadwaita's stylesheet.
    private static func applyColorScheme(_ theme: AppTheme, to styleManager: OpaquePointer?) {
        guard let styleManager else { return }
        let scheme: AdwColorScheme = switch theme {
        case .system: ADW_COLOR_SCHEME_DEFAULT
        case .light: ADW_COLOR_SCHEME_FORCE_LIGHT
        case .dark: ADW_COLOR_SCHEME_FORCE_DARK
        }
        if adw_style_manager_get_color_scheme(styleManager) != scheme {
            adw_style_manager_set_color_scheme(styleManager, scheme)
        }
    }

    private static func readDark(_ styleManager: OpaquePointer?, theme: AppTheme) -> Bool {
        if let styleManager { return adw_style_manager_get_dark(styleManager) != 0 }
        return theme != .light
    }
}

/// A theme shown for one appearance without being saved.
public struct ThemePreview: Equatable {
    public var name: String
    public var dark: Bool

    public init(name: String, dark: Bool) {
        self.name = name
        self.dark = dark
    }
}
