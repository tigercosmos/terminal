//
//  PaneClipboardSignals.swift
//  TerminalLinux
//

import CGtk
import GtkInterop

// The signal shapes only the clipboard code connects, through
// `GObjectSignal.connect(_:_:thunk:_:)`. Each thunk has exactly its signal's
// C signature with the user data last, and reads its closure back under the
// same type it was connected with. Ownership and threading are
// `GObjectSignal`'s: the closure lives as long as the connection, and the
// thunks assert the main actor rather than hop.

enum PaneClipboardSignal {
    typealias ResponseHandler = @MainActor (_ response: Int32) -> Void
    typealias ActivateHandler = @MainActor () -> Void
    typealias DropHandler = @MainActor (_ value: UnsafePointer<GValue>?, _ x: Double, _ y: Double) -> Bool

    /// `GtkDialog::response`.
    @discardableResult
    static func onResponse(_ dialog: gpointer, _ handler: @escaping ResponseHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gint, gpointer?) -> Void = responseThunk
        return GObjectSignal.connect(dialog, "response", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GSimpleAction::activate`. The parameter is dropped: every action
    /// here is parameterless.
    @discardableResult
    static func onActivate(_ action: gpointer, _ handler: @escaping ActivateHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?, gpointer?) -> Void = activateThunk
        return GObjectSignal.connect(action, "activate", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkDropTarget::drop`. Return true when the drop was taken.
    @discardableResult
    static func onDrop(_ target: gpointer, _ handler: @escaping DropHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, UnsafePointer<GValue>?, gdouble, gdouble, gpointer?) -> gboolean =
            dropThunk
        return GObjectSignal.connect(target, "drop", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }
}

private nonisolated func responseThunk(_ dialog: gpointer?, _ response: gint, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: PaneClipboardSignal.ResponseHandler.self)(response)
    }
}

private nonisolated func activateThunk(_ action: gpointer?, _ parameter: gpointer?, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: PaneClipboardSignal.ActivateHandler.self)()
    }
}

private nonisolated func dropThunk(
    _ target: gpointer?, _ value: UnsafePointer<GValue>?, _ x: gdouble, _ y: gdouble, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: PaneClipboardSignal.DropHandler.self)(value, x, y) ? 1 : 0
    }
}
