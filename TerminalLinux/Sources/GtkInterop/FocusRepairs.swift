//
//  FocusRepairs.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport

/// Two GTK 4.6 faults that leave the keyboard somewhere it cannot be used,
/// and the app-wide repairs for them. Neither has a macOS counterpart:
/// AppKit has no modal popover grab and no X timestamps.
///
/// Threading: main actor.
public enum FocusRepairs {
    /// Installs both repairs once for the whole process: every popover and
    /// every window the app opens, its own or libadwaita's. Idempotent.
    public static func install() {
        guard !isInstalled else { return }
        isInstalled = true
        if let closed = signal("closed", of: gtk_popover_get_type()) {
            g_signal_add_emission_hook(closed, 0, popoverClosedHook, nil, nil)
            installedHooks += 1
        }
        if let event = signal("event", of: gdk_surface_get_type()) {
            g_signal_add_emission_hook(event, 0, surfaceEventHook, nil, nil)
            installedHooks += 1
        }
    }

    private static var isInstalled = false
    /// How many of the two hooks are in place, for the tests.
    private(set) static var installedHooks = 0

    /// The id of `type`'s signal `name`, nil when it has none. A class's
    /// signals exist only once the class does, which is at its first
    /// instance: before any popover or surface is made — at launch, which is
    /// when the hooks go in — the lookup alone answers 0, and a hook added
    /// for 0 is a GLib critical. So the class is made here first, and kept.
    static func signal(_ name: String, of type: GType) -> guint? {
        _ = g_type_class_ref(type)
        let id = g_signal_lookup(name, type)
        return id > 0 ? id : nil
    }

    // MARK: - The keyboard a closed popover keeps

    /// Gives the keyboard back from a popover that has closed.
    ///
    /// Closed by a call — `gtk_popover_popdown`, `gtk_menu_button_popdown`
    /// — while the window's keyboard is inside it, a GTK 4.6 popover keeps
    /// it: the window's focus stays on a widget of the hidden popover, and
    /// every key goes to the popover alone (it reaches the popover's
    /// capture handlers, never the window's), so the window's shortcuts and
    /// the terminal get nothing. Closed by Escape, or with the keyboard
    /// taken out of it first, the keys arrive.
    ///
    /// So the keyboard is taken out — to the widget the popover hangs from,
    /// its menu button, where GTK itself moves it in the end — and the
    /// popover is made insensitive for a moment, the one public way to end
    /// a grab a widget holds (`gtk_widget_propagate_state`); as it closes
    /// and once more on the turn after, when the close has run its course.
    ///
    /// Only for a popover still in a window: one whose window has gone, or
    /// that was taken out of it, holds nothing — and the hook runs for every
    /// popover in the process, WebKit's and libadwaita's among them, so the
    /// turn after may find one in the middle of its window's teardown.
    static func releaseGrab(of popover: UnsafeMutablePointer<GtkWidget>) {
        guard gtk_widget_get_visible(popover) == 0, let root = gtk_widget_get_root(popover) else { return }
        if Widgets.containsFocus(popover, root: root) {
            let taken = gtk_widget_get_parent(popover).map { gtk_widget_grab_focus($0) != 0 } ?? false
            if !taken { gtk_root_set_focus(root, nil) }
        }
        guard gtk_widget_get_sensitive(popover) != 0 else { return }
        gtk_widget_set_sensitive(popover, 0)
        gtk_widget_set_sensitive(popover, 1)
    }

    // MARK: - The X user time a drop leaves wrong

    /// Puts GDK's X user time back to the server's time when it has been
    /// set past it.
    ///
    /// GDK presents a window with the time of the last user event, and X
    /// ignores a focus request stamped later than the server's clock. GTK
    /// 4.6 stamps a drop between its own windows with a stray value: the
    /// `drop-performed` signal carries no time, but the X11 handler reads
    /// one (`gdk_x11_drag_drop_performed`) and sends it in `XdndDrop`, and
    /// the receiving window takes it as the user time (`xdnd_drop_filter`).
    /// When the stray value lands ahead of the clock — about every other
    /// drop, such as a tab dragged into a split — no later
    /// `gtk_window_present` can activate a window again: with no window
    /// manager nothing changes, and a window manager is handed a time it
    /// may refuse to activate for.
    ///
    /// `gdk_x11_surface_set_user_time` only moves the time forward, by
    /// the X clock's wrapping comparison, so it is walked forward round the
    /// 32-bit clock to the server's time in at most three steps. Does
    /// nothing off X11, or when the time is not ahead of the server's.
    public static func repairUserTime(of surface: OpaquePointer) {
        guard terminal_gdk_surface_is_x11(surface) != 0,
              terminal_object_is_a(UnsafeMutableRawPointer(surface), gdk_toplevel_get_type()) != 0,
              let display = gdk_surface_get_display(surface) else { return }
        var user = gdk_x11_display_get_user_time(display)
        guard user != 0 else { return }
        let server = gdk_x11_get_server_time(surface)
        guard server != 0, isLater(user, than: server) else { return }
        for _ in 0..<4 where user != server {
            let next = isLater(server, than: user) ? server : user &+ 0x4000_0000
            gdk_x11_surface_set_user_time(surface, next)
            user = gdk_x11_display_get_user_time(display)
        }
    }

    /// The window's own repair before it is presented, for a time put
    /// wrong by something other than a drop.
    public static func repairUserTime(ofWindow window: UnsafeMutablePointer<GtkWindow>) {
        guard let surface = gtk_native_get_surface(OpaquePointer(window)) else { return }
        repairUserTime(of: surface)
    }

    /// `XSERVER_TIME_IS_LATER` of GDK's X11 backend: the clock is 32 bits of
    /// milliseconds and wraps, so "later" is within half the range ahead.
    static func isLater(_ time: UInt32, than other: UInt32) -> Bool {
        (time > other && time - other < UInt32.max / 2) || (time < other && other - time > UInt32.max / 2)
    }
}

private func popoverClosedHook(
    _: UnsafeMutablePointer<GSignalInvocationHint>?, _ count: guint, _ values: UnsafePointer<GValue>?, _: gpointer?
) -> gboolean {
    guard count >= 1, let values, let instance = g_value_get_object(values) else { return 1 }
    let popover = terminal_gtk_widget(instance)!
    MainActor.assumeIsolated {
        FocusRepairs.releaseGrab(of: popover)
        // Once more after the close has run its course: the grab may come
        // back while the rest of the close unmaps the popover's contents.
        // Held weakly: a popover whose window is destroyed meanwhile — at
        // quit, a window closing — is let go rather than kept alive by this
        // for one more turn, and then skipped.
        let later = WeakObject(instance)
        GLibTimeout.once(after: 0) {
            guard let object = later.take() else { return }
            FocusRepairs.releaseGrab(of: terminal_gtk_widget(object))
            g_object_unref(object)
        }
    }
    return 1
}

/// A GObject held without keeping it alive (`GWeakRef`), for a deferred
/// call that must skip an object finalized meanwhile.
private final class WeakObject {
    private let reference = UnsafeMutablePointer<GWeakRef>.allocate(capacity: 1)

    init(_ object: gpointer) {
        reference.initialize(to: GWeakRef())
        g_weak_ref_init(reference, object)
    }

    /// The object with a reference the caller releases, or nil once it has
    /// been finalized.
    func take() -> gpointer? {
        g_weak_ref_get(reference)
    }

    deinit {
        g_weak_ref_clear(reference)
        reference.deinitialize(count: 1)
        reference.deallocate()
    }
}

private func surfaceEventHook(
    _: UnsafeMutablePointer<GSignalInvocationHint>?, _ count: guint, _ values: UnsafePointer<GValue>?, _: gpointer?
) -> gboolean {
    // The event is a fundamental GdkEvent, which a GValue holds by pointer;
    // `g_value_get_pointer` refuses that type, so it is read from the value.
    guard count >= 2, let values, let surface = g_value_get_object(values),
          let event = g_value_peek_pointer(values.advanced(by: 1)) else { return 1 }
    if gdk_event_get_event_type(OpaquePointer(event)) == GDK_DROP_START {
        MainActor.assumeIsolated { FocusRepairs.repairUserTime(of: OpaquePointer(surface)) }
    }
    return 1
}
