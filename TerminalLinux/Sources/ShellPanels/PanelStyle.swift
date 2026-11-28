//
//  PanelStyle.swift
//  TerminalLinux
//

import GtkInterop

/// The panel frame's CSS classes and stylesheet.
///
/// Measurements are the macOS tab bar's, in pixels for its points: 12 above
/// the switcher and 4 below, 8 at the sides, 4 between buttons, buttons 5
/// tall in padding with a 6 corner, the selected one on a 12% wash of the
/// text colour and the rest in the secondary colour.
enum PanelStyle {
    // The frame's own classes; `GtkInterop.CSSClass` is not this module's to
    // extend, so they are kept here, as the layout keeps its own.
    static let host = "terminal-panel-host"
    static let handle = "terminal-panel-handle"
    static let switcher = "terminal-panel-switcher"
    static let switcherButton = "terminal-panel-switch"
    static let empty = "terminal-panel-empty"

    /// The host also carries `CSSClass.sidebar`, whose background
    /// (`@sidebar_bg`) and font size the app's own sheet sets, so the right
    /// sidebar matches the left one. The strip mirrors the left sidebar's: a
    /// hairline on the side facing the panes.
    static let styleSheet = """
    .\(handle) {
        min-width: 4px;
        border-left: 1px solid alpha(currentColor, 0.12);
    }
    .\(handle):focus-visible {
        background-color: alpha(@accent_color, 0.5);
    }
    .\(switcher) { padding: 12px 8px 4px 8px; }
    .\(switcherButton) {
        padding: 5px 4px;
        min-height: 0;
        border-radius: 6px;
        font-size: 0.85em;
        font-weight: normal;
    }
    .\(switcherButton):not(:checked) { opacity: 0.6; }
    .\(switcherButton):not(:checked):hover { opacity: 0.85; }
    .\(switcherButton):checked {
        background-color: alpha(currentColor, 0.12);
        color: inherit;
    }
    .\(switcherButton) image { -gtk-icon-size: 12px; }
    """

    /// `styleSheet` on the default display, so the frame looks right
    /// however the app assembles its own sheet.
    static let sheet = DisplayStyleSheet(styleSheet)
}
