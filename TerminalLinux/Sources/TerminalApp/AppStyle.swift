//
//  AppStyle.swift
//  TerminalLinux
//

import Foundation
import GtkInterop

/// The window's own CSS: the app's static sheet in `StyleSheets`. The
/// terminal theme's colours (`@term_bg`, `@sidebar_bg`, …) are the colour
/// provider's, kept by `Appearance`; this sheet only refers to them, so a
/// theme switch never re-parses it.
enum AppStyle {
    /// The strip between the sidebar and the panes that resizes the sidebar.
    static let sidebarHandle = "terminal-sidebar-handle"
    /// The pane area beside the sidebar.
    static let content = "terminal-content"
    /// The right panel's slot, which holds the panel host.
    static let rightPanel = "terminal-right-panel"
    /// The debug FPS readout in the header (`FPSBadge`).
    static let fpsBadge = "terminal-fps-badge"

    /// Loads the sheet, with the sidebar's text at `sidebarFontSize` — the
    /// macOS "Sidebar font size", whose default (13 points there) is the
    /// interface's normal size, so it scales GTK's font rather than
    /// replacing it.
    static func install(on styleSheets: StyleSheets, sidebarFontSize: Double) {
        let scale = sidebarFontSize / 13
        let errors = styleSheets.loadStatic(sheet(sidebarScale: scale))
        for error in errors {
            FileHandle.standardError.write(Data("terminal: app stylesheet: \(error)\n".utf8))
        }
    }

    static func sheet(sidebarScale: Double) -> String {
        // libadwaita's `accent_color` is what every piece's own CSS tints
        // with — the focused pane's ring, folder icons, commit hashes — and
        // macOS tints those with the theme's accent (`Theme.accent`), so the
        // theme's replaces libadwaita's here, above it in priority. The
        // filled accent (`accent_bg_color`: switches, suggested buttons)
        // stays the desktop's, as macOS's controls keep the system accent.
        """
        @define-color accent_color @accent;
        .\(CSSClass.sidebar) { background-color: @sidebar_bg; }
        .\(CSSClass.sidebar) listview,
        .\(CSSClass.sidebar) .\(CSSClass.toolbar) { background-color: transparent; }
        .\(CSSClass.sidebar) listview { font-size: \(String(format: "%.4f", sidebarScale))em; }
        .\(sidebarHandle) {
            min-width: 4px;
            background-color: @sidebar_bg;
            border-right: 1px solid alpha(currentColor, 0.12);
        }
        .\(content) { background-color: @term_bg; }
        .\(fpsBadge) {
            font-size: 10px;
            font-weight: 500;
            font-feature-settings: "tnum";
            padding: 2px 6px;
            border-radius: 5px;
            color: alpha(currentColor, 0.6);
            background-color: alpha(@headerbar_fg_color, 0.07);
        }
        """
    }
}
