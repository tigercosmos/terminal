//
//  GObjectSignal.swift
//  TerminalLinux
//

import CGtk

/// Connects Swift closures to GObject signals.
///
/// Ownership: the closure is boxed and retained once, and GLib owns that
/// retain from then on. It gives it back through the destroy notify when the
/// handler is disconnected or the instance is finalized, so the closure lives
/// exactly as long as the connection. A closure that refers back to the Swift
/// object owning the widget captures it `[weak self]`; otherwise the widget
/// keeps its owner alive through its own signal handler.
///
/// Threading: GTK emits signals on the thread running the GLib main loop —
/// the process's main thread — so the thunks assert main-actor isolation
/// rather than hop. A hop would let GTK read a return value (`render`,
/// `key-pressed`) before the handler had produced it.
///
/// Each signal signature needs its own `@convention(c)` thunk, because the C
/// marshaller calls it with that signal's exact parameters; the user data is
/// always last.
public enum GObjectSignal {
    public typealias VoidHandler = @MainActor () -> Void
    public typealias RenderHandler = @MainActor (_ context: OpaquePointer?) -> Bool
    public typealias ResizeHandler = @MainActor (_ width: Int32, _ height: Int32) -> Void
    public typealias KeyPressedHandler =
        @MainActor (_ keyval: UInt32, _ keycode: UInt32, _ state: GdkModifierType) -> Bool

    /// For signals shaped `void (*)(Instance *, gpointer)`: `activate`,
    /// `realize`, `unrealize`, `destroy`, and the like.
    @discardableResult
    public static func connect(
        _ instance: gpointer, _ signal: String, _ handler: @escaping VoidHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?) -> Void = voidThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkGLArea::render`. Return true when the frame is drawn.
    @discardableResult
    public static func onRender(
        _ area: UnsafeMutablePointer<GtkGLArea>, _ handler: @escaping RenderHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, OpaquePointer?, gpointer?) -> gboolean = renderThunk
        return connect(area, "render", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkGLArea::resize`, in device pixels.
    @discardableResult
    public static func onResize(
        _ area: UnsafeMutablePointer<GtkGLArea>, _ handler: @escaping ResizeHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gint, gint, gpointer?) -> Void = resizeThunk
        return connect(area, "resize", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkEventControllerKey::key-pressed`. Return true to stop the event.
    @discardableResult
    public static func onKeyPressed(
        _ controller: OpaquePointer, _ handler: @escaping KeyPressedHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, guint, guint, GdkModifierType, gpointer?) -> gboolean =
            keyPressedThunk
        return connect(
            UnsafeMutableRawPointer(controller), "key-pressed",
            thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }

    public typealias BoolHandler = @MainActor () -> Bool
    public typealias TextHandler = @MainActor (_ text: String) -> Void
    public typealias KeyReleasedHandler =
        @MainActor (_ keyval: UInt32, _ keycode: UInt32, _ state: GdkModifierType) -> Void

    /// For signals shaped `gboolean (*)(Instance *, gpointer)`:
    /// `GtkWindow::close-request`, `GtkIMContext::retrieve-surrounding`.
    @discardableResult
    public static func connectReturningBool(
        _ instance: gpointer, _ signal: String, _ handler: @escaping BoolHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?) -> gboolean = boolThunk
        return connect(instance, signal, thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `notify::<property>`: the property changed. The `GParamSpec` GObject
    /// passes is dropped; the handler reads the property it asked about.
    @discardableResult
    public static func onNotify(
        _ instance: gpointer, property: String, _ handler: @escaping VoidHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?, gpointer?) -> Void = notifyThunk
        return connect(
            instance, "notify::\(property)", thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }

    /// `GtkIMContext::commit`: the input method's finished text, UTF-8.
    @discardableResult
    public static func onCommit(
        _ context: UnsafeMutablePointer<GtkIMContext>, _ handler: @escaping TextHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, UnsafePointer<CChar>?, gpointer?) -> Void = commitThunk
        return connect(context, "commit", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }

    /// `GtkEventControllerKey::key-released`.
    @discardableResult
    public static func onKeyReleased(
        _ controller: OpaquePointer, _ handler: @escaping KeyReleasedHandler
    ) -> gulong {
        let thunk: @convention(c) (gpointer?, guint, guint, GdkModifierType, gpointer?) -> Void =
            keyReleasedThunk
        return connect(
            UnsafeMutableRawPointer(controller), "key-released",
            thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }

    /// The connection every typed helper above goes through, public so a
    /// module with a signal shape of its own — a gesture, a drop, a dialog
    /// response — can add its thunk beside the code that uses it instead of
    /// growing this file. `thunk` must have exactly the signal's C signature
    /// with the user data last, and must read its closure back with
    /// `handler(_:as:)` under the same `Handler` type passed here.
    @discardableResult
    public static func connect<Handler>(
        _ instance: gpointer, _ signal: String, thunk: GCallback, _ handler: Handler
    ) -> gulong {
        let box = Unmanaged.passRetained(SignalHandlerBox(handler)).toOpaque()
        return g_signal_connect_data(
            instance, signal, thunk, box, releaseSignalHandlerBox, GConnectFlags(rawValue: 0)
        )
    }

    /// Main actor: only called from the thunks, inside `assumeIsolated`.
    public static func handler<Handler>(_ data: gpointer?, as _: Handler.Type) -> Handler {
        // Non-nil by construction: every connection passes its box as data.
        Unmanaged<SignalHandlerBox<Handler>>.fromOpaque(data!).takeUnretainedValue().handler
    }
}

private final class SignalHandlerBox<Handler> {
    let handler: Handler

    init(_ handler: Handler) {
        self.handler = handler
    }
}

// MARK: - Thunks

// `MainActor.assumeIsolated` traps if GTK ever emits off the main thread, which
// would be a bug worth stopping on rather than a race worth surviving.

private nonisolated func voidThunk(_ instance: gpointer?, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.VoidHandler.self)()
    }
}

private nonisolated func renderThunk(
    _ area: gpointer?, _ context: OpaquePointer?, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.RenderHandler.self)(context) ? 1 : 0
    }
}

private nonisolated func resizeThunk(
    _ area: gpointer?, _ width: gint, _ height: gint, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.ResizeHandler.self)(width, height)
    }
}

private nonisolated func keyPressedThunk(
    _ controller: gpointer?, _ keyval: guint, _ keycode: guint, _ state: GdkModifierType,
    _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.KeyPressedHandler.self)(keyval, keycode, state)
            ? 1 : 0
    }
}

private nonisolated func boolThunk(_ instance: gpointer?, _ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.BoolHandler.self)() ? 1 : 0
    }
}

private nonisolated func notifyThunk(_ instance: gpointer?, _ pspec: gpointer?, _ data: gpointer?) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.VoidHandler.self)()
    }
}

private nonisolated func commitThunk(
    _ context: gpointer?, _ text: UnsafePointer<CChar>?, _ data: gpointer?
) {
    // Copied before the handler runs: the string is the input method's, valid
    // only for this emission.
    let committed = text.map { String(cString: $0) } ?? ""
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.TextHandler.self)(committed)
    }
}

private nonisolated func keyReleasedThunk(
    _ controller: gpointer?, _ keyval: guint, _ keycode: guint, _ state: GdkModifierType,
    _ data: gpointer?
) {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: GObjectSignal.KeyReleasedHandler.self)(keyval, keycode, state)
    }
}

/// GLib's destroy notify for every connection: gives back the box's retain.
private nonisolated func releaseSignalHandlerBox(
    _ data: gpointer?, _ closure: UnsafeMutablePointer<GClosure>?
) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}
