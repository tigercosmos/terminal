//
//  ToolbarStyle.swift
//  TerminalLinux
//

import GtkInterop

/// The repository toolbar's CSS classes and stylesheet.
///
/// Measurements are macOS's `BottomToolbarView`, in pixels for its points:
/// 32 tall (`BottomToolbarLayout.idealHeight`; the libghostty cell-height
/// rounding has no counterpart here), 10 at the sides, 9 between items, each
/// item 24 tall with 6 inside and a 4 corner that a hover washes at 8%, the
/// text 11 points (0.85 of the interface's 13). The bar is the terminal's
/// background (`@term_bg`) with a hairline on top, so it reads as part of
/// the pane area rather than as window chrome. The line counts use macOS's
/// own green and red on both appearances.
///
/// A menu button's CSS node is `menubutton` with the clickable `button`
/// inside it, so each rule names both. The popovers are CSS children of
/// their buttons and inherit the bar's smaller text, which is macOS's size
/// for them too. The switcher is macOS's 260 by 250, rows 26 tall.
enum ToolbarStyle {
    static let bar = "terminal-toolbar"
    static let item = "terminal-toolbar-item"
    static let branchIcon = "terminal-toolbar-branch-icon"
    static let cleanDot = "terminal-toolbar-clean-dot"
    static let added = "terminal-toolbar-added"
    static let removed = "terminal-toolbar-removed"
    static let failure = "terminal-toolbar-failure"
    static let switcher = "terminal-toolbar-switcher"
    static let switcherList = "terminal-toolbar-branches"
    static let defaultBadge = "terminal-toolbar-default"
    static let note = "terminal-toolbar-note"
    static let output = "terminal-toolbar-output"

    static let styleSheet = """
    .\(bar) {
        min-height: 32px;
        padding: 0 10px;
        background-color: @term_bg;
        color: @term_fg;
        border-top: 1px solid alpha(currentColor, 0.12);
        font-size: 0.85em;
    }
    .\(bar) button.\(item),
    .\(bar) menubutton.\(item) > button {
        min-height: 24px;
        min-width: 0;
        padding: 0 6px;
        border-radius: 4px;
        font-weight: normal;
        background: none;
        box-shadow: none;
        color: inherit;
    }
    .\(bar) button.\(item):hover,
    .\(bar) menubutton.\(item) > button:hover { background-color: alpha(currentColor, 0.08); }
    .\(bar) menubutton.\(item) > button:checked { background-color: alpha(currentColor, 0.12); }
    .\(bar) button.\(item):disabled,
    .\(bar) menubutton.\(item) > button:disabled { opacity: 0.55; }
    .\(bar) image { -gtk-icon-size: 12px; }
    .\(branchIcon) { color: @accent; }
    .\(cleanDot) {
        min-width: 6px; min-height: 6px; border-radius: 999px;
        background-color: #40ba4f;
    }
    .\(added) { color: #40ba4f; }
    .\(removed) { color: #ff7a73; }
    .\(failure) { color: #e06b5c; }
    /* The popovers draw libadwaita's own surface, not the terminal's. */
    .\(bar) popover { color: @popover_fg_color; }
    .\(switcherList) { background: none; }
    .\(switcherList) row { min-height: 26px; padding: 0 9px; border-radius: 5px; }
    .\(defaultBadge) {
        font-size: 0.82em; font-weight: 500; padding: 1px 5px; border-radius: 999px;
        background-color: alpha(currentColor, 0.07);
    }
    .\(note) { opacity: 0.6; padding: 4px 8px; }
    .\(output) { font-family: monospace; font-size: 0.9em; }
    """

    /// `styleSheet` on the default display, as the panels put theirs.
    static let sheet = DisplayStyleSheet(styleSheet)
}
