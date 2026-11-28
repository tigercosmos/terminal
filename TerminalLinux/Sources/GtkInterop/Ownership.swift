//
//  Ownership.swift
//  TerminalLinux
//

import CGtk

/// The one ownership rule every panel follows: **the widget owns its
/// controller**.
///
/// A Swift controller is handed to its widget with `attach(_:to:)`. The widget
/// keeps it in its qdata and releases it when the widget is finalized — so a
/// panel lives exactly as long as GTK keeps its widget, and closing a tab or
/// collapsing a sidebar frees its Swift side without anyone tracking it.
///
/// The other directions are non-owning, which is what keeps this free of
/// cycles:
/// - A controller keeps plain `UnsafeMutablePointer<GtkWidget>`s to its
///   widgets, never a `g_object_ref`, and every signal closure it connects
///   captures it `[weak self]`. A closure is owned by its connection, so a
///   strong capture in one connected to anything that outlives the widget —
///   the application, a shared action, a style manager — keeps the
///   controller alive after its widget is gone.
/// - A widget that must survive being unparented and parented again — the
///   terminal pane moving between splits, an editor cached across tab
///   switches — is `g_object_ref`'d by the *model* object that caches it and
///   `g_object_unref`'d in that object's `deinit`.
///
/// Lookups are by the controller's exact class, so a widget carries at most
/// one controller of each class; attaching another of the same class
/// replaces, and releases, the first. That is what lets a callback that gets
/// only the widget — a list row's bind, a layout's allocate — find its Swift
/// object again.
///
/// Threading: main actor. qdata is GLib's and the release runs wherever the
/// last reference goes, which for a widget is the main thread.
public enum Ownership {
    /// Hands `object` to `owner`, any GObject: retained once now, released
    /// when `owner` is finalized, when another object of the same class is
    /// attached, or on `detach`.
    public static func attach(_ object: AnyObject, to owner: gpointer) {
        let key = quark(for: type(of: object))
        g_object_set_qdata_full(
            terminal_gtk_object(owner), key, Unmanaged.passRetained(object).toOpaque(),
            releaseAttachedObject
        )
    }

    /// The object of class `T` attached to `owner`, still owned by it; nil
    /// when none is.
    public static func controller<T: AnyObject>(of owner: gpointer, as _: T.Type) -> T? {
        guard let data = g_object_get_qdata(terminal_gtk_object(owner), quark(for: T.self)) else {
            return nil
        }
        return Unmanaged<AnyObject>.fromOpaque(data).takeUnretainedValue() as? T
    }

    /// Releases the object of class `T` attached to `owner`, if there is one.
    public static func detach<T: AnyObject>(_: T.Type, from owner: gpointer) {
        g_object_set_qdata(terminal_gtk_object(owner), quark(for: T.self), nil)
    }

    /// One quark per class, interned by GLib for the life of the process —
    /// a bounded set, since it grows only with the number of controller
    /// classes.
    private static func quark(for type: AnyObject.Type) -> GQuark {
        g_quark_from_string("terminal-swift-owned:\(String(reflecting: type))")
    }
}

/// qdata's destroy notify: gives back the retain `attach` took.
private nonisolated func releaseAttachedObject(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}
