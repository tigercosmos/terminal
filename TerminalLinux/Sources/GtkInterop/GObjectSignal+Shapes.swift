//
//  GObjectSignal+Shapes.swift
//  TerminalLinux
//

import CGtk

// Signals by C shape, not by name. A thunk is needed per C signature, not per
// signal, so these few cover every signal the shell's panels connect: each
// helper names the signals it is for, and any other signal with the same C
// signature can use it too. Ownership and threading are `GObjectSignal`'s —
// the closure lives as long as the connection, and the thunks assert the main
// actor rather than hop, since GTK reads several of these return values.
//
// Instances are `gpointer`. A typed widget pointer converts on its own; an
// opaque controller or model (`OpaquePointer`) is passed as
// `UnsafeMutableRawPointer(controller)`.

extension GObjectSignal {
    public typealias ObjectHandler = @MainActor (_ object: gpointer?) -> Void
    public typealias ObjectReturningBoolHandler = @MainActor (_ object: gpointer?) -> Bool
    public typealias ObjectAndIndexHandler = @MainActor (_ object: gpointer?, _ index: UInt32) -> Void
    public typealias IndexHandler = @MainActor (_ index: UInt32) -> Void
    public typealias RangeHandler = @MainActor (_ position: UInt32, _ count: UInt32) -> Void
    public typealias ItemsChangedHandler =
        @MainActor (_ position: UInt32, _ removed: UInt32, _ added: UInt32) -> Void
    public typealias PressHandler = @MainActor (_ clickCount: Int32, _ x: Double, _ y: Double) -> Void
    public typealias PointHandler = @MainActor (_ x: Double, _ y: Double) -> Void
    public typealias DropHandler =
        @MainActor (_ value: UnsafePointer<GValue>?, _ x: Double, _ y: Double) -> Bool
    public typealias DropMotionHandler = @MainActor (_ x: Double, _ y: Double) -> GdkDragAction
    public typealias DragPrepareHandler =
        @MainActor (_ x: Double, _ y: Double) -> UnsafeMutablePointer<GdkContentProvider>?
    public typealias QueryTooltipHandler =
        @MainActor (_ x: Int32, _ y: Int32, _ keyboardMode: Bool, _ tooltip: OpaquePointer?) -> Bool
    public typealias ResponseHandler = @MainActor (_ response: Int32) -> Void
    public typealias ActionActivateHandler = @MainActor (_ parameter: OpaquePointer?) -> Void

    /// `(instance, object)`: `GtkSignalListItemFactory::setup`, `::bind`,
    /// `::unbind` and `::teardown` (the object is the `GtkListItem`),
    /// `GtkFlowBox::child-activated`, `GtkDragSource::drag-begin`,
    /// `AdwTabView::setup-menu`, and `GSimpleAction::activate` when the
    /// parameter is not needed.
    @discardableResult
    public static func onObject(
        _ instance: gpointer, _ signal: String, _ handler: @escaping ObjectHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?, gpointer?) -> Void = objectThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `(instance, object) -> gboolean`: `AdwTabView::close-page` (return
    /// true once the close is decided, then call `adw_tab_view_close_page_finish`).
    @discardableResult
    public static func onObjectReturningBool(
        _ instance: gpointer, _ signal: String, _ handler: @escaping ObjectReturningBoolHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?, gpointer?) -> gboolean = objectReturningBoolThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `(instance, object, guint)`: `AdwTabView::page-attached`,
    /// `::page-detached` and `::page-reordered` (page, position), and
    /// GtkSourceView's `GtkSourceGutterRenderer::query-data` (lines, line).
    @discardableResult
    public static func onObjectAndIndex(
        _ instance: gpointer, _ signal: String, _ handler: @escaping ObjectAndIndexHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?, guint, gpointer?) -> Void = objectAndIndexThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `(instance, guint)`: `GtkListView::activate` and
    /// `GtkColumnView::activate` (the position activated).
    @discardableResult
    public static func onIndex(
        _ instance: gpointer, _ signal: String, _ handler: @escaping IndexHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, guint, gpointer?) -> Void = indexThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `(instance, guint, guint)`: `GtkSelectionModel::selection-changed`
    /// (first position that may have changed, and how many).
    @discardableResult
    public static func onRange(
        _ instance: gpointer, _ signal: String, _ handler: @escaping RangeHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, guint, guint, gpointer?) -> Void = rangeThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GListModel::items-changed`: at `position`, `removed` items went and
    /// `added` came.
    @discardableResult
    public static func onItemsChanged(_ model: gpointer, _ handler: @escaping ItemsChangedHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, guint, guint, guint, gpointer?) -> Void = itemsChangedThunk
        return connect(model, "items-changed", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `(instance, gint, gdouble, gdouble)`: `GtkGestureClick::pressed` and
    /// `::released` — the click count and the point in widget coordinates.
    @discardableResult
    public static func onPress(
        _ gesture: gpointer, _ signal: String, _ handler: @escaping PressHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gint, gdouble, gdouble, gpointer?) -> Void = pressThunk
        return connect(gesture, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `(instance, gdouble, gdouble)`: `GtkGestureDrag::drag-begin` (start
    /// point), `::drag-update` and `::drag-end` (offset from the start),
    /// `GtkEventControllerMotion::enter` and `::motion`, and
    /// `GtkEventControllerScroll::decelerate` (a velocity).
    @discardableResult
    public static func onPoint(
        _ instance: gpointer, _ signal: String, _ handler: @escaping PointHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gdouble, gdouble, gpointer?) -> Void = pointThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkDropTarget::drop`. Return true when the drop was taken. The value
    /// is GTK's, valid only during the call.
    @discardableResult
    public static func onDrop(_ target: gpointer, _ handler: @escaping DropHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, UnsafePointer<GValue>?, gdouble, gdouble, gpointer?) -> gboolean =
            dropThunk
        return connect(target, "drop", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkDropTarget::enter` and `::motion`: the action a drop here would
    /// take, or no action to refuse it.
    @discardableResult
    public static func onDropMotion(
        _ target: gpointer, _ signal: String, _ handler: @escaping DropMotionHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gdouble, gdouble, gpointer?) -> GdkDragAction = dropMotionThunk
        return connect(target, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkDragSource::prepare`: the content to drag from this point, or nil
    /// to refuse the drag. GTK takes the returned reference (transfer full),
    /// so return a new provider — `gdk_content_provider_new_for_value` — and
    /// do not unref it.
    @discardableResult
    public static func onDragPrepare(_ source: gpointer, _ handler: @escaping DragPrepareHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gdouble, gdouble, gpointer?) -> UnsafeMutablePointer<GdkContentProvider>? =
            dragPrepareThunk
        return connect(source, "prepare", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkDragSource::drag-end`, emitted once a drag is over — dropped,
    /// refused or cancelled. The `GdkDrag` and `delete-data` are dropped:
    /// every drag here is a move the drop side performs itself.
    @discardableResult
    public static func onDragEnd(_ source: gpointer, _ handler: @escaping VoidHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?, gboolean, gpointer?) -> Void = dragEndThunk
        return connect(source, "drag-end", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkWidget::query-tooltip`. Fill `tooltip` (`gtk_tooltip_set_text`)
    /// and return true to show it. Needs `gtk_widget_set_has_tooltip`.
    @discardableResult
    public static func onQueryTooltip(_ widget: gpointer, _ handler: @escaping QueryTooltipHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gint, gint, gboolean, OpaquePointer?, gpointer?) -> gboolean =
            queryTooltipThunk
        return connect(widget, "query-tooltip", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkDialog::response`: a button's response ID, or a negative
    /// `GtkResponseType` — `GTK_RESPONSE_DELETE_EVENT` for Escape or the
    /// window's close button.
    @discardableResult
    public static func onResponse(_ dialog: gpointer, _ handler: @escaping ResponseHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gint, gpointer?) -> Void = responseThunk
        return connect(dialog, "response", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GSimpleAction::activate`, with the parameter `GVariant` (nil for a
    /// parameterless action), GLib's for the duration of the call.
    @discardableResult
    public static func onActionActivate(_ action: gpointer, _ handler: @escaping ActionActivateHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, OpaquePointer?, gpointer?) -> Void = actionActivateThunk
        return connect(action, "activate", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }
}

// MARK: - Thunks

private nonisolated func objectThunk(_ instance: gpointer?, _ object: gpointer?, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.ObjectHandler.self)(object)
    }
}

private nonisolated func objectReturningBoolThunk(
    _ instance: gpointer?, _ object: gpointer?, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.ObjectReturningBoolHandler.self)(object) ? 1 : 0
    }
}

private nonisolated func objectAndIndexThunk(
    _ instance: gpointer?, _ object: gpointer?, _ index: guint, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.ObjectAndIndexHandler.self)(object, index)
    }
}

private nonisolated func indexThunk(_ instance: gpointer?, _ index: guint, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.IndexHandler.self)(index)
    }
}

private nonisolated func rangeThunk(_ instance: gpointer?, _ position: guint, _ count: guint, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.RangeHandler.self)(position, count)
    }
}

private nonisolated func itemsChangedThunk(
    _ model: gpointer?, _ position: guint, _ removed: guint, _ added: guint, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.ItemsChangedHandler.self)(position, removed, added)
    }
}

private nonisolated func pressThunk(
    _ gesture: gpointer?, _ clickCount: gint, _ x: gdouble, _ y: gdouble, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.PressHandler.self)(clickCount, x, y)
    }
}

private nonisolated func pointThunk(_ instance: gpointer?, _ x: gdouble, _ y: gdouble, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.PointHandler.self)(x, y)
    }
}

private nonisolated func dropThunk(
    _ target: gpointer?, _ value: UnsafePointer<GValue>?, _ x: gdouble, _ y: gdouble, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.DropHandler.self)(value, x, y) ? 1 : 0
    }
}

private nonisolated func dropMotionThunk(
    _ target: gpointer?, _ x: gdouble, _ y: gdouble, _ data: gpointer?
) -> GdkDragAction {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.DropMotionHandler.self)(x, y)
    }
}

private nonisolated func dragPrepareThunk(
    _ source: gpointer?, _ x: gdouble, _ y: gdouble, _ data: gpointer?
) -> UnsafeMutablePointer<GdkContentProvider>? {
    // Out of the isolated closure as an address: a pointer is not Sendable,
    // though this one never leaves the main thread.
    let address = MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.DragPrepareHandler.self)(x, y)
            .map { UInt(bitPattern: $0) } ?? 0
    }
    return UnsafeMutablePointer(bitPattern: address)
}

private nonisolated func dragEndThunk(
    _ source: gpointer?, _ drag: gpointer?, _ deleteData: gboolean, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.VoidHandler.self)()
    }
}

private nonisolated func queryTooltipThunk(
    _ widget: gpointer?, _ x: gint, _ y: gint, _ keyboardMode: gboolean, _ tooltip: OpaquePointer?,
    _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.QueryTooltipHandler.self)(x, y, keyboardMode != 0, tooltip)
            ? 1 : 0
    }
}

private nonisolated func responseThunk(_ dialog: gpointer?, _ response: gint, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.ResponseHandler.self)(response)
    }
}

private nonisolated func actionActivateThunk(
    _ action: gpointer?, _ parameter: OpaquePointer?, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.ActionActivateHandler.self)(parameter)
    }
}
