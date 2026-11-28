//
//  CompareStyle.swift
//  TerminalLinux
//

import GtkInterop

/// The Compare panel's CSS classes and stylesheet.
///
/// Measurements follow the macOS panel, in pixels for its points: the header
/// 12 at the sides and 8 above and below; rows 8 at the sides and 3 above
/// and below on a 4 corner; the filter fields on a 4.5% wash of the text
/// colour with a 6 corner. Sizes are relative (`em`), so the sidebar font
/// size the app's own sheet sets on `CSSClass.sidebar` scales the panel.
///
/// The status colours are libadwaita's named ones, which follow the light
/// and dark styles: macOS's amber for modified, green for added, red for
/// deleted, blue for renamed and copied. Every row also carries its status
/// letter, and the counts their `+` and `−`, so nothing is told by colour
/// alone.
enum CompareStyle {
    static let panel = "terminal-compare"
    static let header = "terminal-compare-header"
    static let titleButton = "terminal-compare-title-button"
    static let title = "terminal-compare-title"
    static let subtitle = "terminal-compare-subtitle"
    static let headerButton = "terminal-compare-header-button"
    static let banner = "terminal-compare-banner"
    static let note = "terminal-compare-note"
    static let field = "terminal-compare-field"
    static let fieldToggle = "terminal-compare-toggle"
    static let globs = "terminal-compare-globs"
    static let fieldError = "terminal-compare-field-error"
    static let prompt = "terminal-compare-prompt"
    static let promptButton = "terminal-compare-prompt-button"
    static let inline = "terminal-compare-inline"
    static let section = "terminal-compare-section"
    static let list = "terminal-compare-list"
    static let row = "terminal-compare-row"
    static let status = "terminal-compare-status"
    static let name = "terminal-compare-name"
    static let directory = "terminal-compare-directory"
    static let added = "terminal-compare-added"
    static let removed = "terminal-compare-removed"
    static let rowButton = "terminal-compare-row-button"
    static let choice = "terminal-compare-choice"
    static let choiceCurrent = "terminal-compare-choice-current"

    /// The class giving a status letter its colour.
    static func statusClass(_ status: Character) -> String {
        switch status {
        case "M": "terminal-compare-modified"
        case "A", "?": "terminal-compare-addition"
        case "D": "terminal-compare-deletion"
        case "R", "C": "terminal-compare-rename"
        default: "terminal-compare-other"
        }
    }

    static let statusClasses = [
        "terminal-compare-modified", "terminal-compare-addition", "terminal-compare-deletion",
        "terminal-compare-rename", "terminal-compare-other",
    ]

    static let styleSheet = """
    .\(header) { padding: 8px 12px 8px 12px; }
    .\(titleButton) { padding: 0; min-height: 0; background: none; box-shadow: none; }
    .\(titleButton):hover .\(title) { text-decoration-line: underline; }
    .\(title) { font-weight: 600; font-size: 0.95em; }
    .\(subtitle) { font-size: 0.8em; }
    .\(headerButton) { padding: 2px; min-width: 20px; min-height: 20px; }
    .\(headerButton) image { -gtk-icon-size: 12px; }
    .\(banner) {
        padding: 6px 12px;
        background-color: alpha(currentColor, 0.045);
        color: @warning_color;
        font-size: 0.9em;
    }
    .\(banner) button { padding: 0; min-width: 16px; min-height: 16px; }
    .\(banner) image { -gtk-icon-size: 12px; }
    .\(note) { padding: 0 12px 6px 12px; font-size: 0.8em; }
    .\(field) {
        margin: 0 10px 4px 10px;
        padding: 0 4px;
        min-height: 26px;
        border-radius: 6px;
        background-color: alpha(currentColor, 0.045);
        box-shadow: none;
        font-size: 0.92em;
    }
    .\(fieldToggle) {
        padding: 0 3px;
        min-width: 18px;
        min-height: 18px;
        border-radius: 4px;
        font-size: 0.8em;
        font-weight: 600;
    }
    .\(fieldToggle):checked { background-color: alpha(currentColor, 0.1); color: @accent_color; }
    .\(globs) entry {
        min-height: 22px;
        padding: 0 8px;
        border-radius: 5px;
        background-color: alpha(currentColor, 0.03);
        box-shadow: none;
        font-size: 0.88em;
    }
    .\(fieldError) { margin: 0 12px 4px 12px; font-size: 0.85em; color: @warning_color; }
    .\(prompt) { padding: 2px 12px; }
    .\(prompt) label { font-size: 0.92em; }
    .\(promptButton) {
        padding: 5px 9px;
        min-height: 0;
        border-radius: 6px;
        color: @accent_color;
        background-color: alpha(@accent_color, 0.14);
        font-weight: 500;
    }
    .\(inline) { padding: 10px 14px; font-size: 0.88em; }
    .\(inline) image { -gtk-icon-size: 10px; }
    .\(section) {
        margin: 0 6px;
        padding: 4px 8px;
        min-height: 0;
        border-radius: 4px;
        font-size: 0.75em;
        font-weight: 700;
    }
    .\(section) image { -gtk-icon-size: 10px; }
    .\(list) { background: none; padding: 0 6px 8px 6px; }
    .\(list) > row { padding: 0; border-radius: 4px; min-height: 0; }
    .\(row) { padding: 3px 8px; min-height: 16px; }
    .\(status) { font-family: monospace; font-weight: 700; font-size: 0.85em; min-width: 12px; }
    .\(name) { font-size: 0.96em; }
    .\(directory) { font-size: 0.83em; }
    .\(added) { color: @success_color; font-size: 0.8em; }
    .\(removed) { color: @error_color; font-size: 0.8em; }
    .\(rowButton) { padding: 0; min-width: 16px; min-height: 16px; opacity: 0.55; }
    .\(rowButton):hover, .\(rowButton):focus-visible { opacity: 1; }
    .\(rowButton) image { -gtk-icon-size: 10px; }
    .\(choice) { padding: 4px 8px; }
    .\(choice) image { -gtk-icon-size: 10px; opacity: 0.5; }
    .\(choiceCurrent) image { color: @accent_color; opacity: 1; }
    .terminal-compare-modified { color: @warning_color; }
    .terminal-compare-addition { color: @success_color; }
    .terminal-compare-deletion { color: @error_color; }
    .terminal-compare-rename { color: @accent_color; }
    .terminal-compare-other { opacity: 0.6; }
    """

    /// `styleSheet` on the default display, as the panel frame puts its own.
    static let sheet = DisplayStyleSheet(styleSheet)
}
