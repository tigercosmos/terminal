//
//  FileDisplay.swift
//  TerminalLinux
//
//  The badge table of terminal/RightSidebarView.swift
//  (`GitStatusModel.FileDecoration.badge`, `.color`) at c8401e4.
//

import CGtk
import Foundation
import ShellPanels
import TerminalCore

/// How a file name is drawn. Names are untrusted: anyone who can write a
/// file — a cloned repository, an archive, a build — chooses them.
enum FileNameDisplay {
    /// `name` as the row shows it: every character as itself, except those
    /// that would not read as themselves — a newline as a visible ␊, a
    /// bidirectional override as U+FFFD, so `invoice\u{202E}fdp.exe` cannot
    /// show as `invoiceexe.pdf`. TerminalCore's `UntrustedText`, the rule
    /// every view of a name shares.
    ///
    /// Display only: every operation — open, rename, trash, drag, copy —
    /// uses the real name, and the rename field edits the real name.
    static func visible(_ name: String) -> String {
        UntrustedText.singleLine(name)
    }

    /// Whether macOS dims the name as a dotfile.
    static func isHidden(_ name: String) -> Bool {
        name.hasPrefix(".")
    }
}

/// The Git status badge of a row: a letter, so the state never rests on
/// colour alone, and a colour class shared by the badge and the name.
enum FileBadge {
    static func letter(_ decoration: GitStatusModel.FileDecoration) -> String {
        switch decoration {
        case .modified: "M"
        case .added: "A"
        case .untracked: "U"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .conflict: "!"
        case .ignored: "I"
        }
    }

    /// The CSS class colouring the badge and the name; see `FilesStyle`.
    static func styleClass(_ decoration: GitStatusModel.FileDecoration) -> String {
        switch decoration {
        case .modified: FilesStyle.modified
        case .added, .untracked: FilesStyle.added
        case .deleted: FilesStyle.deleted
        case .renamed, .copied: FilesStyle.renamed
        case .conflict: FilesStyle.conflict
        case .ignored: FilesStyle.ignored
        }
    }

    static let allStyleClasses = [
        FilesStyle.modified, FilesStyle.added, FilesStyle.deleted, FilesStyle.renamed,
        FilesStyle.conflict, FilesStyle.ignored,
    ]
}

/// The fallback icons for file rows: the theme's symbolic icon for the
/// file's content type, guessed from the name alone.
///
/// Rows draw macOS's coloured Material icons (`FileIconsGtk`). Where those
/// cannot be drawn — gdk-pixbuf without its SVG loader — they use what every
/// GNOME install has: shared-mime-info's glob table (`g_content_type_guess`
/// with no data — the file is never opened) and the icon theme's symbolic
/// icon for that type. One colour, like the rest of the sidebar's icons.
///
/// Threading: main actor; the cache is touched only from row binds.
enum FileIcons {
    private static var cache: [String: OpaquePointer] = [:]

    /// The icon for a file named `name`, owned by the cache for the life
    /// of the process — one per extension, a bounded set in practice, and
    /// capped below.
    static func icon(forFileNamed name: String) -> OpaquePointer? {
        let key = cacheKey(name)
        if let cached = cache[key] { return cached }
        var uncertain: gboolean = 0
        guard let type = g_content_type_guess(name, nil, 0, &uncertain) else { return nil }
        defer { g_free(type) }
        guard let icon = g_content_type_get_symbolic_icon(type) else { return nil }
        // Names are untrusted, so the key space is too: a directory of
        // random extensions must not grow the cache without bound.
        if cache.count >= 512 {
            for value in cache.values { g_object_unref(UnsafeMutableRawPointer(value)) }
            cache = [:]
        }
        cache[key] = icon
        return icon
    }

    /// The extension, lowercased, or the whole name for one without: the
    /// glob table matches some names whole (`Makefile`, `README`).
    private static func cacheKey(_ name: String) -> String {
        let pathExtension = (name as NSString).pathExtension
        return pathExtension.isEmpty ? "name:" + name : "ext:" + pathExtension.lowercased()
    }
}
