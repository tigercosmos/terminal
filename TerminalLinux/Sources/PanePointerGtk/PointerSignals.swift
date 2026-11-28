//
//  PointerSignals.swift
//  TerminalLinux
//

import CGtk
import GtkInterop

// The signal shapes GTK's pointer controllers emit, beside the only code that
// connects them. Each thunk has exactly its signal's C signature with the
// user data last, and reads its closure back under the same handler type it
// was connected with — `GObjectSignal`'s contract for signal shapes of a
// module's own. Same threading rule too: GTK emits on the main thread, so the
// thunks assert main-actor isolation rather than hop.

enum PointerSignal {
    typealias PressHandler = @MainActor (_ clickCount: Int32, _ x: Double, _ y: Double) -> Void
    typealias UnpairedReleaseHandler = @MainActor (_ x: Double, _ y: Double, _ button: UInt32) -> Void
    /// Two doubles and nothing back: a point for `enter` and `motion`, a
    /// velocity for `decelerate`.
    typealias PairHandler = @MainActor (_ first: Double, _ second: Double) -> Void
    typealias ScrollHandler = @MainActor (_ dx: Double, _ dy: Double) -> Bool

    /// `GtkGestureClick::pressed` and `::released`: the click count and the
    /// point in the widget's coordinates.
    @discardableResult
    static func onPress(_ gesture: OpaquePointer, _ signal: String, _ handler: @escaping PressHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gint, gdouble, gdouble, gpointer?) -> Void = pressThunk
        return GObjectSignal.connect(
            UnsafeMutableRawPointer(gesture), signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }

    /// `GtkGestureClick::unpaired-release`: a release whose press the gesture
    /// never claimed — what GTK 4.6 sends for the first button's release once
    /// a second button pressed during the click cancelled it.
    @discardableResult
    static func onUnpairedRelease(_ gesture: OpaquePointer, _ handler: @escaping UnpairedReleaseHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gdouble, gdouble, guint, gpointer?, gpointer?) -> Void =
            unpairedReleaseThunk
        return GObjectSignal.connect(
            UnsafeMutableRawPointer(gesture), "unpaired-release",
            thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }

    /// `GtkEventControllerMotion::enter` and `::motion`, and
    /// `GtkEventControllerScroll::decelerate`.
    @discardableResult
    static func onPair(_ controller: OpaquePointer, _ signal: String, _ handler: @escaping PairHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gdouble, gdouble, gpointer?) -> Void = pairThunk
        return GObjectSignal.connect(
            UnsafeMutableRawPointer(controller), signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }

    /// `GtkEventControllerScroll::scroll`. Return true when the scroll was
    /// the pane's.
    @discardableResult
    static func onScroll(_ controller: OpaquePointer, _ handler: @escaping ScrollHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gdouble, gdouble, gpointer?) -> gboolean = scrollThunk
        return GObjectSignal.connect(
            UnsafeMutableRawPointer(controller), "scroll", thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }
}

private nonisolated func pressThunk(
    _ gesture: gpointer?, _ clickCount: gint, _ x: gdouble, _ y: gdouble, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: PointerSignal.PressHandler.self)(clickCount, x, y)
    }
}

private nonisolated func unpairedReleaseThunk(
    _ gesture: gpointer?, _ x: gdouble, _ y: gdouble, _ button: guint, _ sequence: gpointer?,
    _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: PointerSignal.UnpairedReleaseHandler.self)(x, y, button)
    }
}

private nonisolated func pairThunk(_ controller: gpointer?, _ first: gdouble, _ second: gdouble, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: PointerSignal.PairHandler.self)(first, second)
    }
}

private nonisolated func scrollThunk(
    _ controller: gpointer?, _ dx: gdouble, _ dy: gdouble, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: PointerSignal.ScrollHandler.self)(dx, dy) ? 1 : 0
    }
}

// MARK: - Frame ticks

/// A `gtk_widget_add_tick_callback` running a Swift closure once per frame
/// the widget's frame clock paints, with the frame time in seconds.
///
/// Ownership follows `GObjectSignal`: the closure is boxed and retained once
/// for GTK, which gives it back through the destroy notify when the callback
/// returns false or is removed. `remove()` is idempotent and safe from inside
/// the callback itself.
final class FrameTicks {
    typealias Handler = @MainActor (_ frameTime: Double) -> Bool

    fileprivate final class Box {
        let handler: Handler
        var isFinished = false

        init(handler: @escaping Handler) {
            self.handler = handler
        }
    }

    private let widget: UnsafeMutablePointer<GtkWidget>
    private let box: Box
    private let callbackID: guint

    /// Calls `handler` on every frame until it returns false or `remove()`.
    init(on widget: UnsafeMutablePointer<GtkWidget>, _ handler: @escaping Handler) {
        self.widget = widget
        let box = Box(handler: handler)
        self.box = box
        callbackID = gtk_widget_add_tick_callback(
            widget, tickThunk, Unmanaged.passRetained(box).toOpaque(), releaseTickBox
        )
    }

    var isActive: Bool { !box.isFinished }

    func remove() {
        guard !box.isFinished else { return }
        box.isFinished = true
        gtk_widget_remove_tick_callback(widget, callbackID)
    }
}

private nonisolated func tickThunk(
    _ widget: UnsafeMutablePointer<GtkWidget>?, _ clock: OpaquePointer?, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        let box = Unmanaged<FrameTicks.Box>.fromOpaque(data!).takeUnretainedValue()
        guard !box.isFinished, let clock else { return 0 }
        // Microseconds on the monotonic clock, the same one `decelerate`'s
        // start time is read from.
        let keepsTicking = box.handler(Double(gdk_frame_clock_get_frame_time(clock)) / 1_000_000)
        // The handler may have removed the callback itself; GTK has already
        // marked it, and a second removal would be an unknown ID.
        if !keepsTicking { box.isFinished = true }
        return keepsTicking && !box.isFinished ? 1 : 0
    }
}

private nonisolated func releaseTickBox(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}
