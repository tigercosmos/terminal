//
//  SettingsCommands.swift
//  TerminalLinux
//
//  `ZoomCommand` in terminal/TerminalApp.swift at c8401e4.
//

import CGtk
import WorkspaceModel

/// What a zoom keystroke resizes: the terminal font, both sidebars' font
/// after a click in the shell's own interface — macOS's
/// `PointerRegionTracker`, which the app keeps — or, with a browser pane
/// focused, its page, as every browser zooms (macOS's `ZoomCommand`).
public enum ZoomTarget {
    case terminalFont
    case interface
    case page(BrowserTab)
}

/// The settings piece's commands: Settings… and the three zoom commands.
public enum SettingsCommands {
    /// Installs the hooks for `settings`, `zoom-in`, `zoom-out` and
    /// `zoom-reset` on `workspace`. Zoom changes the setting itself, as on
    /// macOS, so the size is remembered and every terminal follows it.
    ///
    /// - Parameters:
    ///   - parent: the window Settings opens over, asked each time.
    ///   - zoomTarget: where the last click was, asked on each zoom; the
    ///     terminal font unless the app says otherwise.
    ///
    /// The hooks hold `settings` strongly and the rest as the caller's
    /// closures do; `workspace` keeps them until replaced.
    public static func install(
        on workspace: Workspace,
        settings: AppSettings,
        parent: @escaping @MainActor () -> UnsafeMutablePointer<GtkWindow>?,
        zoomTarget: @escaping @MainActor () -> ZoomTarget = { .terminalFont }
    ) {
        workspace.setHook({ _ in SettingsWindow.present(settings: settings, parent: parent()) }, for: .settings)
        // Each zoom command is enabled only while it can change the size. At
        // a limit the command is disabled and its key goes to the terminal
        // instead — Alt+minus is readline's negative argument, and
        // swallowing it for a zoom that cannot happen would cost the shell a
        // key for nothing.
        workspace.setHook(
            { _ in zoom(settings, zoomTarget(), by: 1) },
            isEnabled: { _ in canZoom(settings, zoomTarget(), by: 1) }, for: .zoomIn
        )
        workspace.setHook(
            { _ in zoom(settings, zoomTarget(), by: -1) },
            isEnabled: { _ in canZoom(settings, zoomTarget(), by: -1) }, for: .zoomOut
        )
        workspace.setHook({ _ in
            switch zoomTarget() {
            case .terminalFont: settings.resetFontSize()
            case .interface: settings.resetSidebarFontSize()
            case .page(let browser): browser.resetZoom()
            }
        }, isEnabled: { _ in
            switch zoomTarget() {
            case .terminalFont: settings.canResetFontSize
            case .interface: settings.canResetSidebarFontSize
            case .page(let browser): browser.canResetZoom
            }
        }, for: .zoomReset)
    }

    private static func canZoom(_ settings: AppSettings, _ target: ZoomTarget, by points: Double) -> Bool {
        switch target {
        case .terminalFont: settings.canAdjustFontSize(by: points)
        case .interface: settings.canAdjustSidebarFontSize(by: points)
        case .page(let browser): browser.canZoom(by: points > 0 ? 1 : -1)
        }
    }

    private static func zoom(_ settings: AppSettings, _ target: ZoomTarget, by points: Double) {
        switch target {
        case .terminalFont: settings.adjustFontSize(by: points)
        case .interface: settings.adjustSidebarFontSize(by: points)
        case .page(let browser): browser.zoom(by: points > 0 ? 1 : -1)
        }
    }
}
