//
//  EditorBuffer.swift
//  TerminalLinux
//
//  The text-and-undo half of terminal/SourceTextEditor.swift at c8401e4: on
//  macOS the live `STTextView` is cached on the `FileTab` so its undo history
//  survives tab switches; here the buffer is what is cached, on the document.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import WorkspaceModel

/// The `GtkSourceBuffer` holding one document's text, its undo history, its
/// highlighting and its search.
///
/// Any number of views show one buffer — a file pane, the same document's
/// column in a comparison, a view rebuilt after the pane moved — and every
/// one sees the same text, cursor and undo stack. That is the point of
/// keeping it here rather than in a view: GTK's undo history belongs to the
/// buffer, so it survives whatever happens to the views.
///
/// What it keeps in step with the document:
/// - The document reads the buffer's text on demand (`FileDocument.liveText`).
///   It is marked dirty at every change (`FileDocument.noteEdited`), so a
///   close or a reload never acts on a stale mark, and told once per burst
///   of edits to recompute `isDirty` exactly — with the buffer's length, so
///   a length change needs no copy of the text.
/// - When the document's text is replaced from disk (`reloadRevision`), the
///   buffer takes it as one undoable step, so an outside change can be
///   undone like an edit.
///
/// Ownership: the document owns this (`FileDocument.editorBuffer`), this owns
/// a reference on the buffer and on its search context. Views take their own
/// reference through `gtk_source_view_new_with_buffer`.
///
/// Threading: main actor.
public final class EditorBuffer {
    public let buffer: UnsafeMutablePointer<GtkSourceBuffer>
    public private(set) weak var document: FileDocument?
    /// The language highlighting the text; nil for plain text, and for a
    /// file with lines too long to highlight.
    public private(set) var language: OpaquePointer?

    private let bufferReference: GObjectReference
    /// What a find bar searches; its context is made on first use.
    let findTarget: FindTarget
    private var appliedRevision: UInt
    private var dirtyRefresh: GLibTimeout?
    /// Set while the buffer is written from the document, so that write is
    /// not taken for an edit.
    private var isApplyingDocument = false
    /// Whether the buffer holds text the document read. The document reads
    /// off the main actor, so a buffer made first holds nothing, and the
    /// text that lands is no step to undo back out of.
    private var holdsDocumentText: Bool
    /// Follows a rename of the document (`FileDocument.updatePath`), so the
    /// highlighting is the new name's. Here rather than in a view: every
    /// view of the document shows this one buffer.
    private var pathObservation: AnyCancellable?

    /// The buffer of `document`, made on first use and kept on the document.
    static func of(_ document: FileDocument) -> EditorBuffer {
        if let existing = document.editorBuffer as? EditorBuffer { return existing }
        let made = EditorBuffer(document: document)
        document.editorBuffer = made
        return made
    }

    private init(document: FileDocument) {
        self.document = document
        buffer = gtk_source_buffer_new(nil)
        bufferReference = GObjectReference(adopting: UnsafeMutableRawPointer(buffer))
        findTarget = FindTarget(buffer: buffer)
        appliedRevision = document.reloadRevision
        holdsDocumentText = document.content == .text
        // GtkSourceBuffer can hide a final newline and add it back on save;
        // the document writes exactly the text, so nothing may be hidden.
        gtk_source_buffer_set_implicit_trailing_newline(buffer, 0)
        gtk_source_buffer_set_highlight_matching_brackets(buffer, 1)
        // Shows what the document has now — empty until a first read lands
        // through `onTextReplaced`, set below before it can.
        fill(from: document.text, undoable: false)
        chooseLanguage()

        GObjectSignal.connect(UnsafeMutableRawPointer(buffer), "changed") { [weak self] in self?.bufferChanged() }
        document.liveText = { [weak self] in self?.text ?? "" }
        document.onTextReplaced = { [weak self] in self?.documentReloaded() }
        // `@Published` sends before it stores, so the new path is the value
        // sent, not `document.path`.
        pathObservation = document.$path.dropFirst().removeDuplicates().sink { [weak self] path in
            self?.chooseLanguage(for: path)
        }
        document.loadIfNeeded()
    }

    deinit {
        dirtyRefresh?.cancel()
    }

    public var textBuffer: UnsafeMutablePointer<GtkTextBuffer> { terminal_gtk_text_buffer(buffer) }

    /// The whole text, copied out of the buffer.
    public var text: String {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(textBuffer, &start, &end)
        guard let raw = gtk_text_buffer_get_text(textBuffer, &start, &end, 1) else { return "" }
        defer { g_free(raw) }
        return String(cString: raw)
    }

    public var characterCount: Int { Int(gtk_text_buffer_get_char_count(textBuffer)) }

    // MARK: - Following edits

    /// Marked dirty at every change, checked exactly once per burst of
    /// edits: the exact check may copy a 5 MiB text out of the buffer when
    /// the length did not change, but a close, a quit or a reload landing
    /// within the burst must already see the edit (`FileDocument.noteEdited`).
    private func bufferChanged() {
        guard !isApplyingDocument else { return }
        document?.noteEdited()
        guard dirtyRefresh == nil else { return }
        dirtyRefresh = GLibTimeout.once(after: 40) { [weak self] in
            self?.dirtyRefresh = nil
            self?.refreshDirtyState()
        }
    }

    /// Brings the document's dirty mark up to date now — before a save, a
    /// close prompt, or a test's assertion.
    public func refreshDirtyState() {
        dirtyRefresh?.cancel()
        dirtyRefresh = nil
        document?.refreshDirtyState(characterCount: characterCount)
    }

    // MARK: - Following the document

    private func documentReloaded() {
        guard let document, document.reloadRevision != appliedRevision else { return }
        appliedRevision = document.reloadRevision
        fill(from: document.savedText, undoable: holdsDocumentText)
        holdsDocumentText = document.content == .text
        // The new text may have long lines, or a shebang, the old had not.
        chooseLanguage()
        refreshDirtyState()
        onReload?()
    }

    /// Told after the buffer took new text from disk, so views can re-check
    /// what they show.
    var onReload: (@MainActor () -> Void)?

    /// Replaces the text, keeping the cursor's offset where it still fits.
    private func fill(from text: String, undoable: Bool) {
        isApplyingDocument = true
        defer { isApplyingDocument = false }
        let cursor = insertOffset
        if undoable {
            // Not `set_text`, which GTK 4 always records as irreversible:
            // a delete and an insert in one user action undo as one step.
            var start = GtkTextIter()
            var end = GtkTextIter()
            gtk_text_buffer_begin_user_action(textBuffer)
            gtk_text_buffer_get_bounds(textBuffer, &start, &end)
            gtk_text_buffer_delete(textBuffer, &start, &end)
            gtk_text_buffer_get_start_iter(textBuffer, &start)
            gtk_text_buffer_insert(textBuffer, &start, text, -1)
            gtk_text_buffer_end_user_action(textBuffer)
        } else {
            // The initial text is not something to undo back out of.
            gtk_text_buffer_set_text(textBuffer, text, -1)
        }
        gtk_text_buffer_set_modified(textBuffer, 0)
        placeCursor(at: undoable ? cursor : 0)
    }

    /// Highlighting by name and content — none for long lines, which would
    /// stall GtkSourceView for seconds (`FileDocument.longLineThreshold`).
    /// `path` is the document's unless given: a rename's new one.
    private func chooseLanguage(for path: String? = nil) {
        guard let document else { return }
        // The head in scalars, not characters: one character can be a
        // letter and a megabyte of combining marks.
        language = document.hasLongLines ? nil : EditorLanguages.language(
            for: path ?? document.path, head: String(document.savedText.unicodeScalars.prefix(4096))
        )
        gtk_source_buffer_set_language(buffer, language)
        gtk_source_buffer_set_highlight_syntax(buffer, language == nil ? 0 : 1)
    }

    func apply(scheme: OpaquePointer?) {
        guard let scheme else { return }
        gtk_source_buffer_set_style_scheme(buffer, scheme)
    }

    // MARK: - Cursor and selection

    var insertOffset: Int {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_mark(textBuffer, &iter, gtk_text_buffer_get_insert(textBuffer))
        return Int(gtk_text_iter_get_offset(&iter))
    }

    func placeCursor(at offset: Int) {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(textBuffer, &iter, Int32(clamping: min(offset, characterCount)))
        gtk_text_buffer_place_cursor(textBuffer, &iter)
    }

    /// The selection as character offsets, start first.
    var selection: (start: Int, end: Int) {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_selection_bounds(textBuffer, &start, &end)
        return (Int(gtk_text_iter_get_offset(&start)), Int(gtk_text_iter_get_offset(&end)))
    }

    func select(from start: Int, to end: Int) {
        var startIter = GtkTextIter()
        var endIter = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(textBuffer, &startIter, Int32(clamping: start))
        gtk_text_buffer_get_iter_at_offset(textBuffer, &endIter, Int32(clamping: end))
        // The insert mark at the start, as AppKit restores a selection.
        gtk_text_buffer_select_range(textBuffer, &startIter, &endIter)
    }

    /// The text between two character offsets.
    func text(from start: Int, to end: Int) -> String {
        var startIter = GtkTextIter()
        var endIter = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(textBuffer, &startIter, Int32(clamping: start))
        gtk_text_buffer_get_iter_at_offset(textBuffer, &endIter, Int32(clamping: end))
        guard let raw = gtk_text_buffer_get_text(textBuffer, &startIter, &endIter, 1) else { return "" }
        defer { g_free(raw) }
        return String(cString: raw)
    }

    /// The selection as macOS saves it: UTF-16 offsets into the file as
    /// read, CRLFs included.
    var savedSelection: (location: Int, length: Int)? {
        guard let document else { return nil }
        let (start, end) = selection
        let location = document.utf16Offset(ofPrefix: text(from: 0, to: start))
        let length = document.utf16Offset(ofPrefix: text(from: start, to: end))
        return (location, length)
    }

    /// Restores a selection saved as UTF-16 offsets, clamped to the text.
    func restoreSelection(location: Int, length: Int) {
        guard let document else { return }
        let text = self.text
        let usesCRLF = document.format.usesCRLF
        let start = FileDocument.characterOffset(forUTF16Offset: max(0, location), in: text, usesCRLF: usesCRLF)
        let end = FileDocument.characterOffset(
            forUTF16Offset: max(0, location) + max(0, length), in: text, usesCRLF: usesCRLF
        )
        select(from: start, to: end)
    }

    // MARK: - Search

    /// The buffer's search, made when first asked for. One per buffer, so
    /// every view on it shows the same matches.
    var search: OpaquePointer { findTarget.search }

    var hasSearch: Bool { findTarget.hasSearch }
}

/// Owns one reference on a GObject and gives it back when it goes.
/// Nonisolated so its deinit needs no actor hop.
nonisolated final class GObjectReference: @unchecked Sendable {
    let object: UnsafeMutableRawPointer

    /// Takes over a full reference the caller already holds.
    init(adopting object: UnsafeMutableRawPointer) {
        self.object = object
    }

    /// Takes the floating reference a new widget starts with, or a new one.
    init(sinking object: UnsafeMutableRawPointer) {
        self.object = object
        g_object_ref_sink(object)
    }

    deinit {
        g_object_unref(object)
    }
}
