//
//  InfoStyle.swift
//  TerminalLinux
//

import GtkInterop

/// The Info panel's CSS classes and stylesheet.
///
/// Sizes follow the macOS panel, in pixels for its points: the header 12 at
/// the sides and 8 above and below, sections 6 from the sidebar's edges,
/// rows 16 tall with 3 above and below and 8 at the sides, the process dot 5
/// across in macOS's green, the port icon in its blue. Directory buttons are
/// 5 tall in padding on a 5% wash with a 6 corner, as macOS draws them.
enum InfoStyle {
    static let panel = "terminal-info-panel"
    static let header = "terminal-info-header"
    static let headerIcon = "terminal-info-header-icon"
    static let headerButton = "terminal-info-header-button"
    static let title = "terminal-info-title"
    static let subtitle = "terminal-info-subtitle"
    static let note = "terminal-info-note"
    static let content = "terminal-info-content"
    static let sectionHeader = "terminal-info-section"
    static let sectionTitle = "terminal-info-section-title"
    static let count = "terminal-info-count"
    static let path = "terminal-info-path"
    static let directoryActions = "terminal-info-directory-actions"
    static let directoryButton = "terminal-info-directory-button"
    static let list = "terminal-info-list"
    static let row = "terminal-info-row"
    static let dot = "terminal-info-dot"
    static let name = "terminal-info-name"
    static let pid = "terminal-info-pid"
    static let usage = "terminal-info-usage"
    static let rowAction = "terminal-info-row-action"
    static let portIcon = "terminal-info-port-icon"
    static let port = "terminal-info-port"
    static let empty = "terminal-info-empty"

    static let styleSheet = """
    .\(header) { padding: 8px 12px; }
    .\(headerIcon) { color: @accent_color; -gtk-icon-size: 12px; }
    .\(headerButton) { min-width: 18px; min-height: 18px; padding: 0; }
    .\(headerButton) image { -gtk-icon-size: 11px; opacity: 0.6; }
    .\(title) { font-weight: 600; font-size: 0.95em; }
    .\(subtitle) { font-size: 0.8em; opacity: 0.6; }
    .\(note) {
        margin: 0 10px 6px 10px; padding: 6px 8px; border-radius: 6px; font-size: 0.82em;
        background-color: alpha(currentColor, 0.05);
    }
    .\(content) { padding: 0 6px 8px 6px; }
    button.\(sectionHeader) { padding: 5px 8px 3px 8px; min-height: 0; border-radius: 4px; }
    .\(sectionTitle) { font-size: 0.78em; font-weight: 500; opacity: 0.6; }
    .\(sectionHeader) image { -gtk-icon-size: 8px; opacity: 0.6; }
    .\(count) {
        font-size: 0.75em; font-weight: 500; opacity: 0.55; padding: 0 5px;
        border-radius: 999px; background-color: alpha(currentColor, 0.07);
    }
    .\(path) { padding: 2px 6px 0 6px; font-size: 0.9em; opacity: 0.6; }
    .\(directoryActions) { padding: 8px 6px 4px 6px; }
    button.\(directoryButton) {
        padding: 5px 4px; min-height: 0; border-radius: 6px;
        background-color: alpha(currentColor, 0.05); font-size: 0.82em; font-weight: 500;
    }
    button.\(directoryButton):hover { background-color: alpha(currentColor, 0.1); }
    button.\(directoryButton) > box > label { opacity: 0.7; }
    button.\(directoryButton) image { -gtk-icon-size: 10px; opacity: 0.7; }
    list.\(list) { background-color: transparent; }
    list.\(list) > row { padding: 0; min-height: 0; border-radius: 4px; }
    list.\(list) > row:hover { background-color: alpha(currentColor, 0.05); }
    .\(row) { padding: 3px 8px; min-height: 16px; }
    .\(dot) { min-width: 5px; min-height: 5px; border-radius: 999px; background-color: #40ba4f; }
    .\(name) { opacity: 0.75; }
    .\(pid) { font-family: monospace; font-size: 0.82em; opacity: 0.45; }
    .\(usage) { font-size: 0.82em; opacity: 0.45; }
    .\(row) button.\(rowAction) { min-width: 16px; min-height: 16px; padding: 0; opacity: 0.75; }
    .\(row) button.\(rowAction) image { -gtk-icon-size: 9px; }
    .\(portIcon) { color: #59a6ff; -gtk-icon-size: 10px; }
    .\(port) { font-family: monospace; font-weight: 500; opacity: 0.75; }
    .\(row) image.\(rowAction) { -gtk-icon-size: 9px; opacity: 0; }
    list.\(list) > row:hover image.\(rowAction) { opacity: 0.45; }
    .\(empty) { padding: 4px 8px; font-size: 0.9em; opacity: 0.55; }
    """

    /// `styleSheet` on the default display, as the other panels put theirs.
    static let sheet = DisplayStyleSheet(styleSheet)
}
