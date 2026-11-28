//
//  GitStyle.swift
//  TerminalLinux
//

import GtkInterop

/// The Git panel's CSS classes and stylesheet.
///
/// Sizes follow the macOS panel, in pixels for its points: rows 16 tall with
/// 3 above and below, 8 at the sides; section titles small and dimmed; the
/// status letter bold and monospaced in the colour macOS gives each letter
/// (`gitStatusColor`) — always beside the letter itself, never instead of it.
/// Banners are tinted boxes with a 6 corner, as macOS draws them; libadwaita
/// 1.1 has no `AdwBanner`. Their text is macOS's colour mixed a little
/// toward the theme's foreground, so the light purple and red macOS uses on
/// both appearances still read on a light sidebar.
enum GitStyle {
    static let panel = "terminal-git-panel"
    static let header = "terminal-git-header"
    static let headerButton = "terminal-git-header-button"
    static let branchTitle = "terminal-git-branch"
    static let subtitle = "terminal-git-subtitle"
    static let tracking = "terminal-git-tracking"
    static let badge = "terminal-git-badge"
    static let banner = "terminal-git-banner"
    static let bannerTitle = "terminal-git-banner-title"
    static let failure = "terminal-git-failure"
    static let mergeBanner = "terminal-git-merge"
    static let notice = "terminal-git-notice"
    static let output = "terminal-git-output"
    static let commitBox = "terminal-git-commit-box"
    static let message = "terminal-git-message"
    static let messagePlaceholder = "terminal-git-message-placeholder"
    static let list = "terminal-git-list"
    static let row = "terminal-git-row"
    static let rowAction = "terminal-git-row-action"
    static let sectionTitle = "terminal-git-section-title"
    static let count = "terminal-git-count"
    static let status = "terminal-git-status"
    static let fileName = "terminal-git-file"
    static let directory = "terminal-git-directory"
    static let deleted = "terminal-git-deleted"
    static let commitSubject = "terminal-git-commit-subject"
    static let commitMeta = "terminal-git-commit-meta"
    static let hash = "terminal-git-hash"
    static let reference = "terminal-git-ref"
    static let placeholder = "terminal-git-placeholder"
    static let empty = "terminal-git-empty"
    static let branchList = "terminal-git-branch-list"

    /// The class for a status letter's colour: `M`, `A`/`?`, `D`, `R`/`C`,
    /// `U`, or none.
    static func statusClass(_ status: Character) -> String? {
        switch status {
        case "M": "terminal-git-status-modified"
        case "A", "?": "terminal-git-status-added"
        case "D": "terminal-git-status-deleted"
        case "R", "C": "terminal-git-status-renamed"
        case "U": "terminal-git-status-conflict"
        default: nil
        }
    }

    static let statusClasses = [
        "terminal-git-status-modified", "terminal-git-status-added", "terminal-git-status-deleted",
        "terminal-git-status-renamed", "terminal-git-status-conflict",
    ]

    static let styleSheet = """
    .\(header) { padding: 8px 8px 8px 12px; }
    .\(headerButton) { min-width: 22px; min-height: 22px; padding: 0; }
    .\(headerButton) image { -gtk-icon-size: 12px; }
    .\(branchTitle) { font-weight: 600; font-size: 0.95em; }
    .\(subtitle) { font-size: 0.8em; opacity: 0.6; }
    .\(tracking) { padding: 0 12px 6px 12px; font-size: 0.8em; }
    .\(tracking) image { -gtk-icon-size: 10px; opacity: 0.6; }
    .\(badge) {
        font-size: 0.85em; padding: 1px 5px; border-radius: 999px;
        background-color: alpha(currentColor, 0.07);
    }
    .\(banner) { margin: 0 10px 7px 10px; padding: 6px 8px; border-radius: 6px; }
    .\(banner) button { min-width: 16px; min-height: 16px; padding: 0; }
    .\(banner) button image { -gtk-icon-size: 10px; }
    .\(bannerTitle) { font-weight: 600; font-size: 0.9em; }
    .\(failure) { color: mix(#e06b5c, @window_fg_color, 0.2); background-color: alpha(#e06b5c, 0.1); }
    .\(mergeBanner) { color: mix(#bd8cff, @window_fg_color, 0.35); background-color: alpha(#bd8cff, 0.1); }
    .\(notice) { background-color: alpha(currentColor, 0.05); font-size: 0.85em; }
    .\(output) { font-family: monospace; font-size: 0.75em; }
    .\(commitBox) { padding: 0 10px 8px 10px; }
    .\(message) { border-radius: 6px; background-color: alpha(currentColor, 0.05); }
    .\(message) textview, .\(message) textview text { background-color: transparent; }
    .\(messagePlaceholder) { opacity: 0.45; }
    .\(commitBox) .suggested-action label { font-weight: 500; }
    listview.\(list) { background-color: transparent; padding: 0 6px 8px 6px; }
    listview.\(list) > row { padding: 0; min-height: 0; border-radius: 4px; }
    listview.\(list):not(:focus-within) > row:selected { background-color: transparent; }
    .\(row) { padding: 3px 8px; min-height: 16px; }
    .\(row) button.\(rowAction) { min-width: 16px; min-height: 16px; padding: 0; opacity: 0.55; }
    .\(row) button.\(rowAction) image { -gtk-icon-size: 10px; }
    listview.\(list) > row:hover .\(rowAction),
    listview.\(list) > row:selected .\(rowAction),
    listview.\(list) > row:focus-within .\(rowAction) { opacity: 1; }
    .\(sectionTitle) { font-size: 0.78em; font-weight: 500; opacity: 0.6; }
    .\(sectionTitle) image { -gtk-icon-size: 8px; }
    .\(count) {
        font-size: 0.75em; font-weight: 500; opacity: 0.55; padding: 0 5px;
        border-radius: 999px; background-color: alpha(currentColor, 0.07);
    }
    .\(status) { font-family: monospace; font-weight: bold; font-size: 0.85em; min-width: 12px; }
    .terminal-git-status-modified { color: #d1991f; }
    .terminal-git-status-added { color: #40ba4f; }
    .terminal-git-status-deleted { color: #ff7a73; }
    .terminal-git-status-renamed { color: #59a6ff; }
    .terminal-git-status-conflict { color: #bd8cff; }
    .\(fileName) { opacity: 0.85; }
    .\(directory) { font-size: 0.85em; opacity: 0.45; }
    .\(deleted) { text-decoration-line: line-through; }
    .\(commitSubject) { opacity: 0.85; }
    .\(commitMeta) { font-size: 0.8em; opacity: 0.5; }
    .\(hash) { font-family: monospace; color: @accent_color; }
    .\(reference) {
        font-size: 0.72em; font-weight: 500; padding: 0 4px; border-radius: 999px;
        color: @accent_color; background-color: alpha(@accent_color, 0.14);
    }
    .\(placeholder) { padding: 18px 12px; opacity: 0.5; font-size: 0.85em; }
    .\(placeholder) image { -gtk-icon-size: 18px; }
    .\(empty) { padding: 18px; }
    .\(empty) image { -gtk-icon-size: 24px; opacity: 0.35; }
    .\(branchList) row { padding: 4px 8px; }
    """

    /// `styleSheet` on the default display, as the panel frame puts its own.
    static let sheet = DisplayStyleSheet(styleSheet)
}
