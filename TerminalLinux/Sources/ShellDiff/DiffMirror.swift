//
//  DiffMirror.swift
//  TerminalLinux
//
//  New on Linux: macOS gives a comparison's editable column a document of
//  its own, apart from any editor tab on the same file.
//

import CGtk
import Foundation
import GtkInterop

/// Keeps a diff column's buffer an exact copy of the document's shared
/// buffer — the editor's, which holds the text, the dirty tracking and the
/// one undo history — edit by edit, in both directions.
///
/// The column cannot simply show the shared buffer: its alignment is text
/// tags (gaps as `pixels-above-lines`, tints, highlights), and a tag belongs
/// to a buffer, so every editor view of the file would show the diff's gaps
/// too. So the column keeps a buffer of its own for the tags, and every
/// insertion and deletion in one is made at the same offset in the other.
/// The column records no undo history of its own: its undo and redo act on
/// the shared buffer (`undo()`, `redo()`), whose changes come back here.
///
/// Ownership: the surface owns this; this holds a reference on the shared
/// buffer and disconnects its handlers from both buffers in `stop()`, which
/// the surface calls when it closes. The handlers find this through an
/// unretained pointer, which `stop()` makes unreachable first.
///
/// Threading: main actor.
final class BufferMirror {
    let shared: UnsafeMutablePointer<GtkTextBuffer>
    let column: UnsafeMutablePointer<GtkTextBuffer>
    private var handlers: [(UnsafeMutableRawPointer, gulong)] = []
    /// Set while an edit is copied across, so the copy is not copied back.
    private var isMirroring = false
    private var isStopped = false

    /// Starts from the shared buffer's text, which replaces the column's.
    init(shared: UnsafeMutablePointer<GtkTextBuffer>, column: UnsafeMutablePointer<GtkTextBuffer>) {
        self.shared = shared
        self.column = column
        g_object_ref(UnsafeMutableRawPointer(shared))
        gtk_text_buffer_set_enable_undo(column, 0)
        for buffer in [shared, column] {
            let instance = UnsafeMutableRawPointer(buffer)
            let data = Unmanaged.passUnretained(self).toOpaque()
            // After the default handler, when the text is in and `location`
            // has moved past it; a deletion before it, while both ends
            // still point at the text going.
            handlers.append((instance, g_signal_connect_data(
                instance, "insert-text", unsafeBitCast(Self.inserted, to: GCallback.self), data, nil, G_CONNECT_AFTER
            )))
            handlers.append((instance, g_signal_connect_data(
                instance, "delete-range", unsafeBitCast(Self.deleting, to: GCallback.self), data, nil, GConnectFlags(0)
            )))
        }
        // A user action in the column — typing over a selection is a
        // deletion and an insertion — is one undo step in the shared buffer.
        let columnInstance = UnsafeMutableRawPointer(column)
        handlers.append((columnInstance, GObjectSignal.connect(columnInstance, "begin-user-action") { [weak self] in
            guard let self, !isStopped else { return }
            gtk_text_buffer_begin_user_action(self.shared)
        }))
        handlers.append((columnInstance, GObjectSignal.connect(columnInstance, "end-user-action") { [weak self] in
            guard let self, !isStopped else { return }
            gtk_text_buffer_end_user_action(self.shared)
        }))
    }

    deinit {
        MainActor.assumeIsolated { stop() }
        g_object_unref(UnsafeMutableRawPointer(shared))
    }

    /// Disconnects from both buffers; the column keeps the text it has.
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        for (instance, handler) in handlers { g_signal_handler_disconnect(instance, handler) }
        handlers = []
        gtk_text_buffer_set_enable_undo(column, 1)
    }

    /// The shared buffer's whole text, for the column's first fill.
    static func text(of buffer: UnsafeMutablePointer<GtkTextBuffer>) -> String {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_bounds(buffer, &start, &end)
        guard let raw = gtk_text_buffer_get_text(buffer, &start, &end, 1) else { return "" }
        defer { g_free(raw) }
        return String(cString: raw)
    }

    // MARK: - Undo

    func undo() {
        guard !isStopped, gtk_text_buffer_get_can_undo(shared) != 0 else { return }
        gtk_text_buffer_undo(shared)
    }

    func redo() {
        guard !isStopped, gtk_text_buffer_get_can_redo(shared) != 0 else { return }
        gtk_text_buffer_redo(shared)
    }

    // MARK: - Copying edits

    private func other(than buffer: UnsafeMutablePointer<GtkTextBuffer>) -> UnsafeMutablePointer<GtkTextBuffer> {
        buffer == shared ? column : shared
    }

    fileprivate func copyInsertion(
        in buffer: UnsafeMutablePointer<GtkTextBuffer>, endingAt end: Int, text: UnsafePointer<CChar>, length: Int32
    ) {
        guard !isMirroring, !isStopped else { return }
        isMirroring = true
        defer { isMirroring = false }
        let start = end - Int(g_utf8_strlen(text, gssize(length)))
        let target = other(than: buffer)
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(target, &iter, Int32(clamping: start))
        gtk_text_buffer_insert(target, &iter, text, length)
    }

    fileprivate func copyDeletion(in buffer: UnsafeMutablePointer<GtkTextBuffer>, from start: Int, to end: Int) {
        guard !isMirroring, !isStopped else { return }
        isMirroring = true
        defer { isMirroring = false }
        let target = other(than: buffer)
        var from = GtkTextIter()
        var to = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(target, &from, Int32(clamping: start))
        gtk_text_buffer_get_iter_at_offset(target, &to, Int32(clamping: end))
        gtk_text_buffer_delete(target, &from, &to)
    }

    private static let inserted: @convention(c) (
        UnsafeMutablePointer<GtkTextBuffer>?, UnsafeMutablePointer<GtkTextIter>?, UnsafePointer<CChar>?, Int32, gpointer?
    ) -> Void = { buffer, location, text, length, data in
        guard let buffer, let location, let text, let data else { return }
        let mirror = Unmanaged<BufferMirror>.fromOpaque(data).takeUnretainedValue()
        let end = Int(gtk_text_iter_get_offset(location))
        MainActor.assumeIsolated { mirror.copyInsertion(in: buffer, endingAt: end, text: text, length: length) }
    }

    private static let deleting: @convention(c) (
        UnsafeMutablePointer<GtkTextBuffer>?, UnsafeMutablePointer<GtkTextIter>?, UnsafeMutablePointer<GtkTextIter>?,
        gpointer?
    ) -> Void = { buffer, start, end, data in
        guard let buffer, let start, let end, let data else { return }
        let mirror = Unmanaged<BufferMirror>.fromOpaque(data).takeUnretainedValue()
        let from = Int(gtk_text_iter_get_offset(start))
        let to = Int(gtk_text_iter_get_offset(end))
        MainActor.assumeIsolated { mirror.copyDeletion(in: buffer, from: min(from, to), to: max(from, to)) }
    }
}
