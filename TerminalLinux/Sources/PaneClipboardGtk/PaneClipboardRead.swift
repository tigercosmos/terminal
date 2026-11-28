//
//  PaneClipboardRead.swift
//  TerminalLinux
//

import CGtk
import GtkInterop

/// One asynchronous read of a selection, finished exactly once: with what
/// the owner sent, or with nothing when it failed, timed out or was
/// cancelled.
///
/// Reading a selection another program owns is a round trip to that program
/// through the X server, and nothing obliges it to answer. GDK's callback
/// cannot be counted on to come promptly, even once its `GCancellable` is
/// cancelled, so the read finishes itself — on `cancel()` or when `timeout`
/// passes — and ignores GDK's callback if one arrives later. Only the small
/// callback box outlives it, until GDK calls back; an owner that never
/// answers costs that box.
///
/// Threading: main actor. GDK calls back on the main loop's thread.
final class PaneClipboardRead {
    enum Kind {
        /// `gdk_clipboard_read_text_async`: any text target, as UTF-8.
        case text
        /// `gdk_clipboard_read_value_async` for a `GdkFileList`, which GDK
        /// deserializes from `text/uri-list`.
        case files
    }

    enum Result: Equatable {
        case text(String)
        /// Local paths only; see `terminal_value_dup_file_paths`.
        case files([String])
        /// The owner answered with nothing usable, or there is no owner.
        case unavailable
        case timedOut
        case cancelled
    }

    private var completion: (@MainActor (Result) -> Void)?
    private let cancellable: GCancellableReference
    private var timeout: GLibTimeout?

    var isFinished: Bool { completion == nil }

    /// Starts the read. `completion` runs exactly once, never synchronously
    /// from here.
    init(
        clipboard: OpaquePointer, kind: Kind, timeout seconds: Double,
        completion: @escaping @MainActor (Result) -> Void
    ) {
        self.completion = completion
        cancellable = GCancellableReference()
        let box = Unmanaged.passRetained(ReadCallbackBox(read: self, kind: kind)).toOpaque()
        switch kind {
        case .text:
            gdk_clipboard_read_text_async(clipboard, cancellable.pointer, readCallback, box)
        case .files:
            gdk_clipboard_read_value_async(
                clipboard, terminal_type_file_list(), G_PRIORITY_DEFAULT, cancellable.pointer,
                readCallback, box
            )
        }
        timeout = GLibTimeout.once(after: UInt32(max(seconds, 0) * 1000)) { [weak self] in
            self?.finish(.timedOut)
        }
    }

    /// Finishes the read now with `.cancelled`. Idempotent.
    func cancel() {
        finish(.cancelled)
    }

    fileprivate func finish(_ result: Result) {
        guard let completion else { return }
        self.completion = nil
        timeout?.cancel()
        timeout = nil
        if result == .timedOut || result == .cancelled { g_cancellable_cancel(cancellable.pointer) }
        completion(result)
    }
}

/// The read's half of GDK's user data: retained for GDK until it calls back,
/// and pointing at the read only weakly, so a read that finished without GDK
/// does not wait for it.
private final class ReadCallbackBox {
    weak var read: PaneClipboardRead?
    let kind: PaneClipboardRead.Kind

    init(read: PaneClipboardRead, kind: PaneClipboardRead.Kind) {
        self.read = read
        self.kind = kind
    }
}

/// Owns one `GCancellable`. Nonisolated so its deinit — which runs wherever
/// the read's last reference goes, in practice the main thread — needs no
/// actor hop.
private nonisolated final class GCancellableReference: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<GCancellable>

    init() {
        pointer = g_cancellable_new()
    }

    deinit {
        g_object_unref(pointer)
    }
}

/// `GAsyncReadyCallback` for both kinds. Always finishes GDK's operation, so
/// its result and error are freed even when the read no longer wants them.
private nonisolated func readCallback(
    _ source: UnsafeMutablePointer<GObject>?, _ result: OpaquePointer?, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        // Non-nil by construction: every read passes its box as data.
        let box = Unmanaged<ReadCallbackBox>.fromOpaque(data!).takeRetainedValue()
        let clipboard = OpaquePointer(source)
        var error: UnsafeMutablePointer<GError>?
        let outcome: PaneClipboardRead.Result
        switch box.kind {
        case .text:
            let text = gdk_clipboard_read_text_finish(clipboard, result, &error)
            outcome = text.map { .text(String(cString: $0)) } ?? .unavailable
            g_free(text)
        case .files:
            // The value belongs to `result`, which lives until this returns.
            if let value = gdk_clipboard_read_value_finish(clipboard, result, &error),
               let paths = terminal_value_dup_file_paths(value, nil) {
                var list: [String] = []
                var index = 0
                while let path = paths[index] {
                    list.append(String(cString: path))
                    index += 1
                }
                g_strfreev(paths)
                outcome = .files(list)
            } else {
                outcome = .unavailable
            }
        }
        if let error { g_error_free(error) }
        box.read?.finish(outcome)
    }
}
