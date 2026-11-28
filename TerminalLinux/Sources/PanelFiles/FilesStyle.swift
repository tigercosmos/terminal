//
//  FilesStyle.swift
//  TerminalLinux
//

import GtkInterop

/// The Files panel's CSS classes and stylesheet.
///
/// Measurements are the macOS panel's, in pixels for its points: the header
/// 12 at the sides and 8 above and below; rows 6 in from the panel's edges,
/// 1 apart, 3 tall in padding with a 4 corner, indented 12 a level; a 10-wide
/// disclosure, a 14-wide icon, 5 between. Names are the secondary colour, a
/// dotfile's at 55% of that, a changed file's in its status colour; the file
/// open in the focused pane sits on a 9% wash of the text colour.
enum FilesStyle {
    static let panel = "terminal-files"
    static let header = "terminal-files-header"
    static let title = "terminal-files-title"
    static let subtitle = "terminal-files-subtitle"
    static let rootBadge = "terminal-files-root-badge"
    static let headerButton = "terminal-files-header-button"
    static let list = "terminal-files-list"
    static let row = "terminal-files-row"
    static let current = "terminal-files-current"
    static let draft = "terminal-files-draft"
    static let disclosure = "terminal-files-disclosure"
    static let folder = "terminal-files-folder"
    static let fileIcon = "terminal-files-icon"
    static let materialIcon = "terminal-files-material-icon"
    static let name = "terminal-files-name"
    static let hidden = "terminal-files-hidden"
    static let badge = "terminal-files-badge"
    static let entry = "terminal-files-entry"
    static let message = "terminal-files-message"
    static let reason = "terminal-files-reason"

    // Status colours, macOS's `FileDecoration.color`.
    static let modified = "terminal-files-modified"
    static let added = "terminal-files-added"
    static let deleted = "terminal-files-deleted"
    static let renamed = "terminal-files-renamed"
    static let conflict = "terminal-files-conflict"
    static let ignored = "terminal-files-ignored"

    static let styleSheet = """
    .\(header) { padding: 8px 12px; }
    .\(title) { font-weight: 600; }
    .\(subtitle) { font-size: 0.85em; opacity: 0.6; }
    .\(rootBadge) {
        font-size: 0.75em;
        font-weight: 500;
        padding: 2px 5px;
        border-radius: 4px;
        background-color: alpha(currentColor, 0.09);
        opacity: 0.75;
    }
    .\(headerButton) { min-height: 0; min-width: 0; padding: 4px; opacity: 0.6; }
    .\(headerButton):hover { opacity: 0.9; }
    .\(headerButton) image { -gtk-icon-size: 14px; }
    listview.\(list), .\(list) {
        background: none;
        padding: 0 6px 8px 6px;
    }
    .\(list) > row {
        padding: 0;
        min-height: 0;
        margin-bottom: 1px;
        border-radius: 4px;
        background: none;
    }
    .\(list) > row:hover { background-color: alpha(currentColor, 0.05); }
    .\(row) { padding: 3px 6px; border-radius: 4px; }
    .\(row).\(current) { background-color: alpha(currentColor, 0.09); }
    .\(row).\(draft) { background-color: alpha(currentColor, 0.05); }
    .\(disclosure) { opacity: 0.45; -gtk-icon-size: 10px; min-width: 10px; }
    .\(folder) { color: alpha(@accent_color, 0.8); -gtk-icon-size: 12px; min-width: 14px; }
    .\(fileIcon) { opacity: 0.7; -gtk-icon-size: 12px; min-width: 14px; }
    .\(materialIcon) { min-width: 14px; }
    .\(name) { opacity: 0.8; }
    .\(row).\(current) .\(name) { opacity: 1; }
    .\(name).\(hidden) { opacity: 0.45; }
    .\(badge) {
        font-family: monospace;
        font-weight: 600;
        font-size: 0.78em;
    }
    entry.\(entry) {
        min-height: 0;
        padding: 0 4px;
        border-radius: 3px;
    }
    .\(message) { padding: 0 12px; opacity: 0.6; }
    .\(reason) { font-family: monospace; font-size: 0.85em; }
    .\(modified) { color: #d1991f; }
    .\(added) { color: #40ba4f; }
    .\(deleted) { color: #ff7a73; }
    .\(renamed) { color: #59a6ff; }
    .\(conflict) { color: #bd8cff; }
    .\(name).\(modified), .\(name).\(added), .\(name).\(deleted),
    .\(name).\(renamed), .\(name).\(conflict) { opacity: 1; }
    .\(ignored) { opacity: 0.45; }
    """

    /// `styleSheet` on the default display, as the panel frame puts its own.
    static let sheet = DisplayStyleSheet(styleSheet)
}
