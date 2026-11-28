//
//  PaneLayoutStyle.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

/// The split layout's measurements, CSS classes and stylesheet.
///
/// Measurements are the macOS `PaneLayoutView`'s, in pixels for its points:
/// a 10-pixel gap that doubles as the divider's grab area and insets a split
/// grid from its parent, and a 30-pixel header on each pane of a split tab.
enum PaneLayoutStyle {
    /// Between tiles, around a split grid, and the width of a divider.
    static let gap: CGFloat = 10
    static let headerHeight: Int32 = 30

    // The app's own classes, as `GtkInterop.CSSClass` keeps them; that enum
    // is not this module's to extend, so the layout keeps its own here.
    static let grid = "terminal-pane-grid"
    static let pane = "terminal-pane"
    /// A pane in a split tab: the faint ring, and room for the header.
    static let splitPane = "terminal-pane-split"
    /// The split tab's focused pane: the accent ring.
    static let focusedPane = "terminal-pane-focused"
    static let header = "terminal-pane-header"
    static let headerTitle = "terminal-pane-header-title"
    static let headerFileIcon = "terminal-pane-header-file-icon"
    static let dirtyDot = "terminal-pane-dirty"
    static let divider = "terminal-pane-divider"
    static let placeholder = "terminal-pane-placeholder"
    static let dropHighlight = "terminal-pane-drop"

    /// What the classes above look like. `@accent_color` is the colour
    /// theme's accent: the app's sheet redefines libadwaita's name as the
    /// colour provider's `@accent` (`AppStyle.sheet`), as macOS tints the ring
    /// with `Theme.accent`; where that sheet is not loaded it is still
    /// libadwaita's (and GTK's default theme's). `@term_bg` is the terminal
    /// theme's, defined by the app's color provider (`StyleSheets.apply`) —
    /// undefined, a rule using it is skipped, so the layout still works
    /// before a theme loads.
    ///
    /// The ring is an `outline`, which GTK draws over the children and
    /// outside the layout: it takes no space from the terminal and needs no
    /// clip, which is also why the macOS view draws its ring as an overlay.
    static let styleSheet = """
    .\(grid) { background-color: @term_bg; }
    .\(pane) { background-color: @term_bg; }
    .\(splitPane) {
        border-radius: 6px;
        outline: 1px solid alpha(currentColor, 0.06);
        outline-offset: -1px;
    }
    .\(focusedPane) {
        outline: 2px solid alpha(@accent_color, 0.85);
        outline-offset: -2px;
    }
    .\(header) { min-height: \(headerHeight)px; padding: 0 5px 0 9px; }
    .\(header) button { min-height: 22px; min-width: 22px; padding: 0; }
    .\(headerTitle) { font-size: 0.85em; font-weight: 500; }
    .\(pane):not(.\(focusedPane)) .\(headerTitle) { opacity: 0.6; }
    .\(pane):not(.\(focusedPane)) .\(headerFileIcon) { opacity: 0.8; }
    .\(dirtyDot) {
        min-width: 5px; min-height: 5px; border-radius: 3px;
        background-color: alpha(currentColor, 0.55);
    }
    .\(placeholder) { opacity: 0.6; }
    .\(dropHighlight) {
        border-radius: 6px;
        background-color: alpha(@accent_color, 0.18);
        border: 2px solid @accent_color;
    }
    """

    /// `styleSheet` on the default display, so the layout looks right
    /// however the app assembles its own sheet. The app may also fold
    /// `styleSheet` into its static sheet; the rules are the same either way.
    static let sheet = DisplayStyleSheet(styleSheet)
}
