//
//  LayoutSignal.swift
//  TerminalLinux
//

import CGtk
import GtkInterop

/// Signal shapes only the split layout uses, connected through
/// `GObjectSignal`'s generic entry so their closures are owned the same way.
enum LayoutSignal {
    typealias VoidHandler = @MainActor () -> Void

    /// `GtkDragSource::drag-end` — `(source, GdkDrag *, gboolean delete_data)`
    /// — emitted once a drag is over, dropped or cancelled.
    @discardableResult
    static func onDragEnd(_ source: gpointer, _ handler: @escaping VoidHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?, gboolean, gpointer?) -> Void = dragEndThunk
        return GObjectSignal.connect(source, "drag-end", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }
}

private nonisolated func dragEndThunk(_ source: gpointer?, _ drag: gpointer?, _ deleteData: gboolean, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: LayoutSignal.VoidHandler.self)()
    }
}
