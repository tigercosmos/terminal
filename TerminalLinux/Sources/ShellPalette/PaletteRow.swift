//
//  PaletteRow.swift
//  TerminalLinux
//
//  The rows of terminal/CommandPaletteView.swift (`results`, `sectionHeader`,
//  `row`, `attributedTitle`) at c8401e4.
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop

/// One row of the list: a section header or an entry. The list store's
/// element; a header is a row of its own because GTK 4.6's list view has no
/// section headers.
final class PaletteRow {
    enum Kind {
        case header(PaletteSection, isFirst: Bool)
        case entry(PaletteEntry)
    }

    let id: String
    let kind: Kind

    init(header section: PaletteSection, isFirst: Bool) {
        id = "header-\(section)"
        kind = .header(section, isFirst: isFirst)
    }

    init(entry: PaletteEntry) {
        id = entry.id
        kind = .entry(entry)
    }

    var entry: PaletteEntry? {
        if case .entry(let entry) = kind { return entry }
        return nil
    }

    /// Enabled entries only: headers and disabled commands are skipped by
    /// the keyboard and ignored by the pointer.
    var isSelectable: Bool { entry?.isEnabled ?? false }

    /// The rows for `entries`: a header wherever the section changes. A
    /// header shows even when its section is the only one, as on macOS, so
    /// the file index arriving later does not shift the rows by adding one.
    static func rows(for entries: [PaletteEntry]) -> [PaletteRow] {
        var rows: [PaletteRow] = []
        rows.reserveCapacity(entries.count + 3)
        var section: PaletteSection?
        for entry in entries {
            if entry.section != section {
                rows.append(PaletteRow(header: entry.section, isFirst: section == nil))
                section = entry.section
            }
            rows.append(PaletteRow(entry: entry))
        }
        return rows
    }

    /// Whether two rows with the same ID show the same thing, so the store
    /// keeps the row widget and only swaps the object (and its action) in.
    static func sameContent(_ lhs: PaletteRow, _ rhs: PaletteRow) -> Bool {
        switch (lhs.kind, rhs.kind) {
        case let (.header(a, firstA), .header(b, firstB)):
            return a == b && firstA == firstB
        case let (.entry(a), .entry(b)):
            return a.title == b.title && a.subtitle == b.subtitle && a.shortcut == b.shortcut
                && a.iconName == b.iconName && a.fileIconPath == b.fileIconPath && a.isEnabled == b.isEnabled
                && a.highlight == b.highlight
        default:
            return false
        }
    }

    /// An entry row's height in pixels, for paging.
    static let height = 30
}

/// The widgets of one recycled list row. Owned by its root widget.
final class PaletteRowView {
    let widget: UnsafeMutablePointer<GtkWidget>
    private let header: UnsafeMutablePointer<GtkWidget>
    private let content: UnsafeMutablePointer<GtkWidget>
    let icon: UnsafeMutablePointer<GtkWidget>
    private let title: UnsafeMutablePointer<GtkWidget>
    private let subtitle: UnsafeMutablePointer<GtkWidget>
    private let shortcut: UnsafeMutablePointer<GtkWidget>

    init() {
        header = Widgets.label("", classes: [PaletteStyle.header])
        icon = gtk_image_new()!
        gtk_image_set_pixel_size(terminal_gtk_image(icon), 16)
        Widgets.addClasses(icon, [PaletteStyle.icon])
        title = Widgets.label("", classes: [PaletteStyle.title])
        subtitle = Widgets.label("", classes: [CSSClass.dimLabel, PaletteStyle.subtitle])
        gtk_label_set_ellipsize(terminal_gtk_label(subtitle), PANGO_ELLIPSIZE_MIDDLE)
        shortcut = Widgets.label("", classes: [CSSClass.dimLabel, PaletteStyle.shortcut], xalign: 1)
        gtk_widget_set_halign(shortcut, GTK_ALIGN_END)
        for label in [header, title, subtitle, shortcut] {
            // A file name or a session title can hold a newline; one line
            // whatever it holds.
            gtk_label_set_single_line_mode(terminal_gtk_label(label), 1)
        }
        // The spacer takes what is left, so the shortcut sits at the right
        // edge whether or not there is a subtitle; a long subtitle shrinks
        // first, from the middle.
        let spacer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        gtk_widget_set_hexpand(spacer, 1)
        content = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 9, [icon, title, subtitle, spacer, shortcut], classes: [PaletteStyle.row]
        )
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [header, content])
    }

    func show(_ row: PaletteRow) {
        switch row.kind {
        case let .header(section, isFirst):
            gtk_widget_set_visible(header, 1)
            gtk_widget_set_visible(content, 0)
            // Upper case as macOS's `.textCase(.uppercase)`; GTK's CSS has no
            // text-transform.
            gtk_label_set_text(terminal_gtk_label(header), section.title.uppercased(with: .current))
            Widgets.setClass(header, PaletteStyle.firstHeader, isFirst)
            gtk_widget_set_sensitive(widget, 1)
            Widgets.setAccessibleLabel(widget, section.title)
        case let .entry(entry):
            gtk_widget_set_visible(header, 0)
            gtk_widget_set_visible(content, 1)
            // A file's own icon at 15 points, as macOS's; a command's symbol,
            // or a file's where file icons cannot be drawn, at 16.
            if !(entry.fileIconPath.map { FileTypeIconImage.show(path: $0, size: 15, in: icon) } ?? false) {
                gtk_image_set_from_icon_name(terminal_gtk_image(icon), entry.iconName)
                gtk_image_set_pixel_size(terminal_gtk_image(icon), 16)
            }
            // Plain text always: titles are what programs print and what
            // files are named.
            gtk_label_set_text(terminal_gtk_label(title), entry.title)
            let attributes = Self.highlightAttributes(entry.title, entry.highlight)
            gtk_label_set_attributes(terminal_gtk_label(title), attributes)
            if let attributes { pango_attr_list_unref(attributes) }
            gtk_label_set_text(terminal_gtk_label(subtitle), entry.subtitle ?? "")
            gtk_widget_set_visible(subtitle, entry.subtitle?.isEmpty == false ? 1 : 0)
            gtk_label_set_text(terminal_gtk_label(shortcut), entry.shortcut ?? "")
            gtk_widget_set_visible(shortcut, entry.shortcut == nil ? 0 : 1)
            gtk_widget_set_sensitive(widget, entry.isEnabled ? 1 : 0)
            let spoken = [entry.title, entry.subtitle, entry.shortcut].compactMap { $0 }.filter { !$0.isEmpty }
            Widgets.setAccessibleLabel(widget, spoken.joined(separator: ", "))
        }
    }

    /// Bold, accent-coloured matched characters, as Pango attributes over
    /// the plain text — never markup. Nil when nothing is highlighted; the
    /// caller owns the list returned.
    static func highlightAttributes(_ text: String, _ ranges: [Range<Int>]) -> OpaquePointer? {
        guard !ranges.isEmpty else { return nil }
        // Scalar offsets to UTF-8 byte offsets, which is what Pango counts.
        var byteOffsets: [Int] = [0]
        byteOffsets.reserveCapacity(text.unicodeScalars.count + 1)
        for scalar in text.unicodeScalars { byteOffsets.append(byteOffsets.last! + UTF8.width(scalar)) }
        let list = pango_attr_list_new()!
        let isDark = adw_style_manager_get_dark(adw_style_manager_get_default()) != 0
        // libadwaita 1.1's accent foreground for each scheme; a label's
        // attributes cannot name a CSS colour.
        let (red, green, blue): (UInt16, UInt16, UInt16) = isDark ? (0x78, 0xAE, 0xED) : (0x1C, 0x71, 0xD8)
        for range in ranges {
            guard range.lowerBound >= 0, range.upperBound < byteOffsets.count, !range.isEmpty else { continue }
            let start = guint(byteOffsets[range.lowerBound])
            let end = guint(byteOffsets[range.upperBound])
            for attribute in [
                pango_attr_weight_new(PANGO_WEIGHT_BOLD),
                pango_attr_foreground_new(red * 257, green * 257, blue * 257),
            ] {
                guard let attribute else { continue }
                attribute.pointee.start_index = start
                attribute.pointee.end_index = end
                pango_attr_list_insert(list, attribute)
            }
        }
        return list
    }
}

/// The palette's own CSS, installed once per process on the default display
/// at application priority, beside the app's sheet.
enum PaletteStyle {
    static let window = "terminal-palette"
    static let panel = "terminal-palette-panel"
    static let search = "terminal-palette-search"
    static let list = "terminal-palette-list"
    static let row = "terminal-palette-row"
    static let header = "terminal-palette-header"
    static let firstHeader = "terminal-palette-first-header"
    static let icon = "terminal-palette-icon"
    static let title = "terminal-palette-title"
    static let subtitle = "terminal-palette-subtitle"
    static let shortcut = "terminal-palette-shortcut"
    static let empty = "terminal-palette-empty"

    static let css = """
    window.terminal-palette { border: 1px solid alpha(currentColor, 0.15); }
    .terminal-palette-search { margin: 8px 10px; min-height: 32px; font-size: 15px; }
    .terminal-palette-list { padding: 6px; background: none; }
    .terminal-palette-list > row { padding: 0; min-height: 0; }
    .terminal-palette-row { min-height: 30px; padding: 0 9px; }
    .terminal-palette-title { font-size: 12.5px; }
    .terminal-palette-subtitle, .terminal-palette-shortcut { font-size: 11px; }
    .terminal-palette-icon { opacity: 0.8; min-width: 16px; }
    .terminal-palette-header { font-size: 10px; font-weight: 600; opacity: 0.55; padding: 10px 9px 3px 9px; }
    .terminal-palette-header.terminal-palette-first-header { padding-top: 4px; }
    .terminal-palette-empty { font-size: 12px; padding: 24px 0; }
    """

    static let sheet = DisplayStyleSheet(css)
}
