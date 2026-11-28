//
//  DiffColumn.swift
//  TerminalLinux
//
//  The GTK side of terminal/CompareDiffView.swift's `CompareColumn`,
//  `CompareTextView` and `CompareDocumentView` at c8401e4: one column of the
//  comparison, its gaps, tints, blame annotation and empty notice.
//

import CGtk
import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

/// One column: a `GtkSourceView` in a scrolled window, with a centred notice
/// over it for a side that is empty on purpose.
///
/// How the spike (`diff-spike.md`) settled each part on GTK 4.6:
/// - **Gaps** are `pixels-above-lines` text tags on the line after the gap,
///   whole rows of `rowHeight`; a gap after the last line is the view's
///   bottom margin. Spacing, not text: the buffer holds exactly the file,
///   so the gutter numbers its own lines and the editable side stays
///   byte-for-byte what will be saved.
/// - **Line numbers** are bottom-aligned (`yalign` 1): GtkSourceView centres
///   them in a line's whole height, which with a gap above puts the number
///   in the middle of the gap.
/// - **Tints** are `paragraph-background` tags, full width. They also cover a
///   line's spacing, which never matters: a gap never sits on a changed
///   line.
/// - **The blame annotation** and **the current row** are overlay children
///   of the text view in buffer coordinates, so they scroll with the text
///   and are not text: not selectable, not copied, never saved. GtkSourceView's
///   own current-line highlight is off because it fills the gap above a line
///   as well.
///
/// Rows are uniform (as on macOS): `rowHeight` is the primary font's line
/// height, and every vertical position the column computes is
/// `row × rowHeight` in buffer coordinates, which needs no layout
/// validation.
///
/// Ownership: the column belongs to its `DiffSurface`, which keeps `root`
/// in its widget tree. The column refers to its widgets without owning
/// them; the tags are owned by the buffer's tag table.
final class DiffColumn {
    /// Whether the column takes edits. The right column of a staged or
    /// commit diff, or of a file that cannot be written, is read-only too.
    private(set) var isEditable: Bool
    /// The overlay holding the scrolled window and the notice.
    let root: UnsafeMutablePointer<GtkWidget>
    let scrolled: UnsafeMutablePointer<GtkWidget>
    let view: UnsafeMutablePointer<GtkWidget>
    let buffer: UnsafeMutablePointer<GtkTextBuffer>
    private let notice: UnsafeMutablePointer<GtkWidget>
    private let annotationLabel: UnsafeMutablePointer<GtkWidget>
    private let currentRowBand: UnsafeMutablePointer<GtkWidget>

    /// Space above the first row and below the last, the same in both
    /// columns.
    static let margin: Int32 = 4

    private let tintTag: UnsafeMutablePointer<GtkTextTag>
    private let highlightTag: UnsafeMutablePointer<GtkTextTag>
    /// One `pixels-above-lines` tag per gap height in use; a file with a
    /// thousand one-row gaps shares one tag.
    private var gapTags: [Int32: UnsafeMutablePointer<GtkTextTag>] = [:]

    private(set) var layout: DiffColumnLayout?
    private(set) var rowHeight: Int32 = 0
    /// What `apply(_:path:)` last named the file, for its language.
    private var path = ""
    /// Lines too long to highlight: as in the editor, highlighting is off
    /// past `FileDocument.longLineThreshold` bytes in one line, which would
    /// stall the main thread for seconds on every load.
    private(set) var hasLongLines = false
    /// The line the annotation is on, while one is shown.
    private(set) var annotatedLine: Int?
    /// The lines an edit under way starts on and adds, read before the text
    /// moves and marked once the buffer says it changed.
    private var pendingEdit: (line: Int, addedLines: Int)?
    /// Set while `setText` replaces the whole text: a load, not an edit.
    private var isReplacingText = false

    init(isEditable: Bool, accessibleLabel: String) {
        self.isEditable = isEditable
        let sourceBuffer = gtk_source_buffer_new(nil)!
        buffer = UnsafeMutableRawPointer(sourceBuffer).assumingMemoryBound(to: GtkTextBuffer.self)
        view = gtk_source_view_new_with_buffer(sourceBuffer)!
        // The view holds the buffer from here on.
        g_object_unref(UnsafeMutableRawPointer(sourceBuffer))
        let sourceView = terminal_gtk_source_view(view)!
        let textView = terminal_gtk_text_view(view)!
        gtk_source_view_set_show_line_numbers(sourceView, 1)
        gtk_source_view_set_highlight_current_line(sourceView, 0)
        // Rows must stay one line tall: the columns are levelled in whole
        // rows, so a soft-wrapped line would put them out of step for good.
        // The diff scrolls sideways instead, whatever the editor's setting.
        gtk_text_view_set_wrap_mode(textView, GTK_WRAP_NONE)
        gtk_text_view_set_editable(textView, isEditable ? 1 : 0)
        gtk_text_view_set_monospace(textView, 1)
        gtk_text_view_set_top_margin(textView, Self.margin)
        gtk_text_view_set_bottom_margin(textView, Self.margin)
        gtk_text_view_set_left_margin(textView, 6)
        gtk_widget_add_css_class(view, DiffCSS.column)
        if !isEditable { gtk_widget_add_css_class(view, DiffCSS.readOnly) }
        Widgets.setAccessibleLabel(view, accessibleLabel)
        Self.bottomAlignLineNumbers(sourceView)

        tintTag = Self.makeTag(in: buffer)
        highlightTag = Self.makeTag(in: buffer)

        // Always, never automatic: an automatic scrollbar is shown or hidden
        // when the text turns out taller or wider than the page, and GTK
        // finds that out while it allocates the text view — the margin a
        // trailing gap adds, lines validated for the first time — whereupon
        // the scrolled window queues a resize in the middle of the layout,
        // which GTK 4.6 loses: the frame is painted with an ancestor still
        // waiting for its allocation ("Trying to snapshot AdwToastOverlay
        // without a current allocation", caught with a watchpoint on that
        // flag, every time a comparison first showed). Overlay scrollbars
        // take no room either way and show only while scrolling or hovered.
        scrolled = Widgets.scrolled(view, horizontal: GTK_POLICY_ALWAYS, vertical: GTK_POLICY_ALWAYS)
        // Overlay scrollbars, so a horizontal scrollbar on one side never
        // makes that side's page shorter than the other's: the two are held
        // at one vertical position (`DiffScroll`), which needs equal pages.
        gtk_scrolled_window_set_overlay_scrolling(terminal_gtk_scrolled_window(scrolled), 1)
        gtk_widget_set_hexpand(scrolled, 1)
        gtk_widget_set_vexpand(scrolled, 1)

        notice = Widgets.label("", classes: [CSSClass.dimLabel], xalign: 0.5, wraps: true)
        gtk_widget_set_halign(notice, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(notice, GTK_ALIGN_CENTER)
        gtk_widget_set_can_target(notice, 0)
        gtk_widget_set_visible(notice, 0)

        root = gtk_overlay_new()!
        gtk_overlay_set_child(terminal_gtk_overlay(root), scrolled)
        gtk_overlay_add_overlay(terminal_gtk_overlay(root), notice)

        currentRowBand = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        gtk_widget_add_css_class(currentRowBand, DiffCSS.currentRow)
        gtk_widget_set_can_target(currentRowBand, 0)
        gtk_widget_set_visible(currentRowBand, 0)
        gtk_text_view_add_overlay(textView, currentRowBand, 0, 0)

        annotationLabel = Widgets.label("", classes: [DiffCSS.annotation])
        gtk_label_set_ellipsize(terminal_gtk_label(annotationLabel), PANGO_ELLIPSIZE_NONE)
        gtk_widget_set_can_target(annotationLabel, 0)
        gtk_widget_set_visible(annotationLabel, 0)
        gtk_text_view_add_overlay(textView, annotationLabel, 0, 0)

        followEdits()
    }

    /// Every edit — typed, pasted, undone, or mirrored from the editor's
    /// buffer — is noted where it starts before the text moves, and marked
    /// (`markEdited`) once it is in.
    private func followEdits() {
        let instance = UnsafeMutableRawPointer(buffer)
        let inserting: InsertingHandler = { [weak self] line, text in
            guard let self else { return }
            // Into an empty buffer is a whole text replaced — a reload the
            // editor's buffer took and the mirror copied — not an edit to
            // mark line by line; the fresh alignment follows it.
            pendingEdit = characterCount == 0 ? nil : (line, text.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 })
        }
        GObjectSignal.connect(instance, "insert-text", thunk: unsafeBitCast(insertingThunk, to: GCallback.self), inserting)
        let deleting: DeletingHandler = { [weak self] line in self?.pendingEdit = (line, 0) }
        GObjectSignal.connect(instance, "delete-range", thunk: unsafeBitCast(deletingThunk, to: GCallback.self), deleting)
        GObjectSignal.connect(instance, "changed") { [weak self] in
            guard let self, let edit = pendingEdit else { return }
            pendingEdit = nil
            if !isReplacingText { markEdited(from: edit.line, adding: edit.addedLines) }
        }
    }

    /// GtkSourceView centres a line number in the line's whole height; with
    /// `pixels-above-lines` making a line taller, the number would float in
    /// the gap above its text. Bottom-aligned it sits on the text row.
    private static func bottomAlignLineNumbers(_ view: UnsafeMutablePointer<GtkSourceView>) {
        guard let gutter = gtk_source_view_get_gutter(view, GTK_TEXT_WINDOW_LEFT) else { return }
        var child = gtk_widget_get_first_child(UnsafeMutableRawPointer(gutter).assumingMemoryBound(to: GtkWidget.self))
        while let current = child {
            if terminal_is_source_gutter_renderer(current) != 0 {
                gtk_source_gutter_renderer_set_yalign(terminal_gtk_source_gutter_renderer(current), 1)
            }
            child = gtk_widget_get_next_sibling(current)
        }
    }

    private static func makeTag(in buffer: UnsafeMutablePointer<GtkTextBuffer>) -> UnsafeMutablePointer<GtkTextTag> {
        let tag = gtk_text_tag_new(nil)!
        // The table takes its own reference; the buffer keeps the tag alive.
        gtk_text_tag_table_add(gtk_text_buffer_get_tag_table(buffer), tag)
        g_object_unref(UnsafeMutableRawPointer(tag))
        return tag
    }

    // MARK: - Text

    /// The buffer's whole text.
    var text: String {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(buffer, &start, &end)
        guard let bytes = gtk_text_buffer_get_text(buffer, &start, &end, 0) else { return "" }
        defer { g_free(bytes) }
        return String(cString: bytes)
    }

    /// Characters in the buffer, as GTK counts them (Unicode scalars).
    var characterCount: Int { Int(gtk_text_buffer_get_char_count(buffer)) }

    /// The buffer as GtkSourceView knows it, for a find bar.
    var sourceBuffer: UnsafeMutablePointer<GtkSourceBuffer> { terminal_gtk_source_buffer(buffer) }

    /// Whether some line of `text` is longer than the editor highlights.
    nonisolated static func hasLongLines(_ text: String) -> Bool {
        var current = 0
        for byte in text.utf8 {
            if byte == 0x0A {
                current = 0
            } else {
                current += 1
                if current > FileDocument.longLineThreshold { return true }
            }
        }
        return false
    }

    /// Turns highlighting off for long lines, back on without them.
    func setHasLongLines(_ long: Bool) {
        guard long != hasLongLines else { return }
        hasLongLines = long
        applyLanguage()
    }

    /// Scrolls the caret into view, after Find selected a match.
    func revealCaret() {
        gtk_text_view_scroll_to_mark(
            terminal_gtk_text_view(view), gtk_text_buffer_get_insert(buffer), 0.1, 0, 0, 0
        )
    }

    /// Replaces the text outside the undo history — a load is not an edit —
    /// and puts the caret at the start.
    func setText(_ text: String) {
        // Before the text goes in, so a long line is never highlighted.
        setHasLongLines(Self.hasLongLines(text))
        isReplacingText = true
        gtk_text_buffer_begin_irreversible_action(buffer)
        gtk_text_buffer_set_text(buffer, text, -1)
        gtk_text_buffer_end_irreversible_action(buffer)
        isReplacingText = false
        var start = GtkTextIter()
        gtk_text_buffer_get_start_iter(buffer, &start)
        gtk_text_buffer_place_cursor(buffer, &start)
        gtk_text_buffer_set_modified(buffer, 0)
        layout = nil
    }

    /// The caret's zero-based line.
    var caretLine: Int {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_mark(buffer, &iter, gtk_text_buffer_get_insert(buffer))
        return Int(gtk_text_iter_get_line(&iter))
    }

    /// Moves the caret to the start of `line` without scrolling.
    func placeCaret(atLine line: Int) {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(buffer, &iter, Int32(clamping: line))
        gtk_text_buffer_place_cursor(buffer, &iter)
    }

    func setEditable(_ editable: Bool) {
        guard editable != isEditable else { return }
        isEditable = editable
        gtk_text_view_set_editable(terminal_gtk_text_view(view), editable ? 1 : 0)
        Widgets.setClass(view, DiffCSS.readOnly, !editable)
        updateCurrentRow()
    }

    // MARK: - Appearance

    func apply(_ appearance: DiffAppearance, path: String) {
        let palette = appearance.palette
        Widgets.setProperty(tintTag, "paragraph-background", isEditable ? palette.addedRow : palette.removedRow)
        Widgets.setProperty(highlightTag, "background", isEditable ? palette.addedText : palette.removedText)
        let sourceBuffer = terminal_gtk_source_buffer(buffer)
        if let manager = gtk_source_style_scheme_manager_get_default(),
           let scheme = gtk_source_style_scheme_manager_get_scheme(manager, appearance.schemeID)
            ?? gtk_source_style_scheme_manager_get_scheme(manager, appearance.isDark ? "Adwaita-dark" : "Adwaita") {
            gtk_source_buffer_set_style_scheme(sourceBuffer, scheme)
        }
        self.path = path
        applyLanguage()
    }

    /// Follows a rename of the file (`CompareTab.updatePath`): the
    /// highlighting is the new name's. Nothing changes for the same name.
    func follow(path: String) {
        guard path != self.path else { return }
        self.path = path
        applyLanguage()
    }

    private func applyLanguage() {
        let sourceBuffer = terminal_gtk_source_buffer(buffer)
        // Guessed from the name alone: the content is untrusted and is never
        // sniffed for a type.
        let language = hasLongLines ? nil : gtk_source_language_manager_guess_language(
            gtk_source_language_manager_get_default(), (path as NSString).lastPathComponent, nil
        )
        gtk_source_buffer_set_language(sourceBuffer, language)
        gtk_source_buffer_set_highlight_syntax(sourceBuffer, language == nil ? 0 : 1)
    }

    /// The height of one row as the view itself lays text out: the height
    /// of the first character's cell, which excludes any gap above it.
    /// Measured from the view's layout, not from a Pango layout of the
    /// widget's font — the two differ by a pixel once the window is on a
    /// screen with its own font options (measured: 16 px from
    /// `gtk_widget_create_pango_layout`, 15 px rows in the text), and gaps
    /// must be whole rows of exactly what the text uses.
    func measureRowHeight() -> Int32 {
        var start = GtkTextIter()
        gtk_text_buffer_get_start_iter(buffer, &start)
        var location = GdkRectangle()
        gtk_text_view_get_iter_location(terminal_gtk_text_view(view), &start, &location)
        return location.height
    }

    // MARK: - Alignment

    /// Applies `layout` — gaps, tints, intra-line highlights — replacing
    /// whatever the last one applied.
    func apply(_ layout: DiffColumnLayout, rowHeight: Int32) {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(buffer, &start, &end)
        gtk_text_buffer_remove_tag(buffer, tintTag, &start, &end)
        gtk_text_buffer_remove_tag(buffer, highlightTag, &start, &end)
        for tag in gapTags.values { gtk_text_buffer_remove_tag(buffer, tag, &start, &end) }

        self.layout = layout
        self.rowHeight = rowHeight
        let lineCount = Int(gtk_text_buffer_get_line_count(buffer))
        if rowHeight > 0 {
            for (line, rows) in layout.gapsBefore where rows > 0 && line < lineCount {
                applyLineTag(gapTag(pixels: Int32(clamping: rows) * rowHeight), line: line)
            }
        }
        for line in layout.changedLines where line < lineCount {
            applyLineTag(tintTag, line: line)
        }
        for (line, range) in layout.highlights where line < lineCount && !range.isEmpty {
            var from = GtkTextIter()
            var to = GtkTextIter()
            gtk_text_buffer_get_iter_at_line_offset(buffer, &from, Int32(line), Int32(clamping: range.lowerBound))
            gtk_text_buffer_get_iter_at_line_offset(buffer, &to, Int32(line), Int32(clamping: range.upperBound))
            gtk_text_buffer_apply_tag(buffer, highlightTag, &from, &to)
        }
        let trailing = Int32(clamping: layout.trailingRows) * rowHeight
        gtk_text_view_set_bottom_margin(terminal_gtk_text_view(view), Self.margin + trailing)
        updateCurrentRow()
        repositionAnnotation()
    }

    /// What an edit does to the alignment on screen until the fresh one
    /// lands, 200 ms after the typing stops: every line it touched reads as
    /// changed at once, loses the intra-line highlights that described its
    /// old text, and a line it broke off another does not keep the gap that
    /// one had above it — tags stay with their characters, so the second
    /// half of a split line would otherwise open a second gap.
    func markEdited(from line: Int, adding addedLines: Int) {
        guard layout != nil else { return }
        let last = min(line + addedLines, Int(gtk_text_buffer_get_line_count(buffer)) - 1)
        guard line <= last else { return }
        for current in line...last {
            removeLineTags([highlightTag], line: current)
            if current > line { removeLineTags(Array(gapTags.values), line: current) }
            applyLineTag(tintTag, line: current)
        }
    }

    private func removeLineTags(_ tags: [UnsafeMutablePointer<GtkTextTag>], line: Int) {
        var from = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(buffer, &from, Int32(line))
        var to = from
        if gtk_text_iter_ends_line(&to) == 0 { gtk_text_iter_forward_to_line_end(&to) }
        gtk_text_iter_forward_char(&to)
        for tag in tags { gtk_text_buffer_remove_tag(buffer, tag, &from, &to) }
    }

    /// Tags the whole of `line` with its newline: a paragraph attribute is
    /// read from the start of the line, and an empty line has only its
    /// newline to carry it.
    private func applyLineTag(_ tag: UnsafeMutablePointer<GtkTextTag>, line: Int) {
        var from = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(buffer, &from, Int32(line))
        var to = from
        if gtk_text_iter_ends_line(&to) == 0 { gtk_text_iter_forward_to_line_end(&to) }
        gtk_text_iter_forward_char(&to)
        gtk_text_buffer_apply_tag(buffer, tag, &from, &to)
    }

    private func gapTag(pixels: Int32) -> UnsafeMutablePointer<GtkTextTag> {
        if let tag = gapTags[pixels] { return tag }
        let tag = Self.makeTag(in: buffer)
        Widgets.setProperty(tag, "pixels-above-lines", pixels)
        gapTags[pixels] = tag
        return tag
    }

    // MARK: - Rows

    /// The top of `row`, in buffer coordinates — which start below the top
    /// margin, so the margin is not part of it (measured: line 0's text is
    /// at buffer y 0 with a 4 px top margin).
    func rowTop(_ row: Int) -> Int32 { Int32(clamping: row) * rowHeight }

    /// The row `line` sits on, from the layout; past the layout's end —
    /// lines typed since the last alignment — counted on from its last row.
    func row(ofLine line: Int) -> Int {
        guard let layout, !layout.rowOffsets.isEmpty else { return line }
        if line < layout.rowOffsets.count { return layout.rowOffsets[line] }
        return layout.rowOffsets[layout.rowOffsets.count - 1] + (line - layout.rowOffsets.count + 1)
    }

    /// The line under a buffer y, or nil for a blank row or past the end.
    func line(atBufferY y: Int32) -> Int? {
        guard rowHeight > 0, let layout, y >= 0 else { return nil }
        return layout.line(atRow: Int(y / rowHeight))
    }

    /// Converts a point in the view's own coordinates to buffer coordinates.
    func bufferY(fromWidgetX x: Int32, y: Int32) -> Int32 {
        var bufferX: Int32 = 0
        var bufferY: Int32 = 0
        gtk_text_view_window_to_buffer_coords(terminal_gtk_text_view(view), GTK_TEXT_WINDOW_WIDGET, x, y, &bufferX, &bufferY)
        return bufferY
    }

    /// The band behind the caret's row, on the editable side only, as
    /// macOS highlights the selected line there.
    func updateCurrentRow() {
        guard isEditable, rowHeight > 0 else {
            gtk_widget_set_visible(currentRowBand, 0)
            return
        }
        let line = caretLine
        // Wide enough for any line; an overlay child does not widen the
        // text's own scroll range.
        gtk_widget_set_size_request(currentRowBand, 1 << 15, rowHeight)
        gtk_text_view_move_overlay(terminal_gtk_text_view(view), currentRowBand, 0, rowTop(row(ofLine: line)))
        gtk_widget_set_visible(currentRowBand, 1)
    }

    // MARK: - Annotation and notice

    /// Shows `text` two columns past the end of `line`, or hides the
    /// annotation for nil.
    func showAnnotation(_ text: String?, line: Int) {
        guard let text, rowHeight > 0 else {
            annotatedLine = nil
            gtk_widget_set_visible(annotationLabel, 0)
            return
        }
        annotatedLine = line
        // An author and a subject are anyone's commit, and a person's
        // writing: shown safe, with their emoji whole (`UntrustedText`).
        let shown = UntrustedText.singleLineProse(text)
        gtk_label_set_text(terminal_gtk_label(annotationLabel), shown)
        Widgets.setAccessibleDescription(annotationLabel, shown)
        repositionAnnotation()
        gtk_widget_set_visible(annotationLabel, 1)
    }

    var annotationText: String? {
        guard annotatedLine != nil, gtk_widget_get_visible(annotationLabel) != 0 else { return nil }
        return String(cString: gtk_label_get_text(terminal_gtk_label(annotationLabel)))
    }

    /// The annotation's position in buffer coordinates, for tests.
    var annotationPosition: (x: Int32, y: Int32)? {
        guard let line = annotatedLine else { return nil }
        return annotationOrigin(line: line)
    }

    private func repositionAnnotation() {
        guard let line = annotatedLine, let origin = annotationOrigin(line: line) else { return }
        gtk_text_view_move_overlay(terminal_gtk_text_view(view), annotationLabel, origin.x, origin.y)
    }

    /// Where a line's text ends, from the layout rather than a character
    /// count — a tab does not advance one column — plus a gap of two
    /// characters so the annotation never reads as more code. The row's top
    /// comes from the row model, which needs no validated layout.
    private func annotationOrigin(line: Int) -> (x: Int32, y: Int32)? {
        guard line < Int(gtk_text_buffer_get_line_count(buffer)) else { return nil }
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(buffer, &iter, Int32(line))
        if gtk_text_iter_ends_line(&iter) == 0 { gtk_text_iter_forward_to_line_end(&iter) }
        var location = GdkRectangle()
        gtk_text_view_get_iter_location(terminal_gtk_text_view(view), &iter, &location)
        let gap = max(8, rowHeight)
        return (location.x + gap, rowTop(row(ofLine: line)))
    }

    /// Names why a column is blank on purpose — an added or deleted file —
    /// instead of leaving half the comparison an empty pane.
    func showNotice(_ text: String?) {
        gtk_label_set_text(terminal_gtk_label(notice), text ?? "")
        gtk_widget_set_visible(notice, text == nil ? 0 : 1)
    }

    var noticeText: String? {
        gtk_widget_get_visible(notice) != 0 ? String(cString: gtk_label_get_text(terminal_gtk_label(notice))) : nil
    }

    // MARK: - Measuring, for tests and navigation

    /// The height of everything the column lays out, margins included —
    /// what its vertical adjustment's `upper` should be.
    var contentHeight: Int32 {
        var end = GtkTextIter()
        gtk_text_buffer_get_end_iter(buffer, &end)
        var y: Int32 = 0
        var height: Int32 = 0
        gtk_text_view_get_line_yrange(terminal_gtk_text_view(view), &end, &y, &height)
        let textView = terminal_gtk_text_view(view)!
        return y + height + gtk_text_view_get_top_margin(textView) + gtk_text_view_get_bottom_margin(textView)
    }

    /// The top of `line`'s text row as the layout has it, for tests.
    func laidOutRowTop(ofLine line: Int) -> Int32 {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(buffer, &iter, Int32(line))
        var location = GdkRectangle()
        gtk_text_view_get_iter_location(terminal_gtk_text_view(view), &iter, &location)
        return location.y
    }

    /// Whether `line` carries the change tint, for tests.
    func isTinted(line: Int) -> Bool { lineHasTag(tintTag, line: line) }

    /// Whether `line` has a gap above it, for tests.
    func hasGap(line: Int) -> Bool { gapTags.values.contains { lineHasTag($0, line: line) } }

    /// The highlighted characters of `line`, for tests.
    func highlightedRange(line: Int) -> Range<Int>? {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(buffer, &iter, Int32(line))
        var start: Int?
        var end: Int?
        while gtk_text_iter_get_line(&iter) == Int32(line), gtk_text_iter_is_end(&iter) == 0 {
            let offset = Int(gtk_text_iter_get_line_offset(&iter))
            if gtk_text_iter_has_tag(&iter, highlightTag) != 0 {
                if start == nil { start = offset }
                end = offset + 1
            }
            if gtk_text_iter_ends_line(&iter) != 0 { break }
            gtk_text_iter_forward_char(&iter)
        }
        guard let start, let end else { return nil }
        return start..<end
    }

    private func lineHasTag(_ tag: UnsafeMutablePointer<GtkTextTag>, line: Int) -> Bool {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_line(buffer, &iter, Int32(line))
        return gtk_text_iter_has_tag(&iter, tag) != 0
    }
}

// MARK: - Edit signals

/// `insert-text` before the text goes in: the line it goes in at, and its
/// bytes.
private typealias InsertingHandler = @MainActor (Int, UnsafeBufferPointer<UInt8>) -> Void
/// `delete-range` before the text goes: the line it starts on.
private typealias DeletingHandler = @MainActor (Int) -> Void

private let insertingThunk: @convention(c) (
    gpointer?, UnsafeMutablePointer<GtkTextIter>?, UnsafePointer<CChar>?, gint, gpointer?
) -> Void = { _, location, text, length, data in
    guard let location, let text else { return }
    let line = Int(gtk_text_iter_get_line(location))
    let count = length >= 0 ? Int(length) : strlen(text)
    text.withMemoryRebound(to: UInt8.self, capacity: count) { bytes in
        let view = UnsafeBufferPointer(start: bytes, count: count)
        MainActor.assumeIsolated { GObjectSignal.handler(data, as: InsertingHandler.self)(line, view) }
    }
}

private let deletingThunk: @convention(c) (
    gpointer?, UnsafeMutablePointer<GtkTextIter>?, UnsafeMutablePointer<GtkTextIter>?, gpointer?
) -> Void = { _, start, end, data in
    guard let start, let end else { return }
    let line = Int(min(gtk_text_iter_get_line(start), gtk_text_iter_get_line(end)))
    MainActor.assumeIsolated { GObjectSignal.handler(data, as: DeletingHandler.self)(line) }
}
