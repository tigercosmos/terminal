//
//  NestedDisplay+Widgets.swift
//  TerminalLinux
//

import CGtk
import Foundation

/// What a check reads back from the windows on its display: the selection
/// it owns, the dialog a window raised, and the text a window shows.
extension NestedDisplay {
    /// The text this process itself put on `clipboard`, read from its own
    /// content provider; nil when another program owns the selection.
    package static func ownedText(_ clipboard: OpaquePointer?) -> String? {
        guard let clipboard, gdk_clipboard_is_local(clipboard) != 0,
              let provider = gdk_clipboard_get_content(clipboard)
        else { return nil }
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        defer { g_value_unset(&value) }
        guard gdk_content_provider_get_value(provider, &value, nil) != 0,
              let text = g_value_get_string(&value)
        else { return nil }
        return String(cString: text)
    }

    /// The dialog on screen that is transient for `window`, if any.
    package static func dialog(over window: UnsafeMutablePointer<GtkWindow>) -> UnsafeMutablePointer<GtkWindow>? {
        let toplevels = gtk_window_list_toplevels()
        defer { g_list_free(toplevels) }
        var node = toplevels
        while let current = node {
            if let candidate = current.pointee.data.flatMap({ terminal_gtk_window($0) }),
               gtk_window_get_transient_for(candidate) == window,
               gtk_widget_get_visible(terminal_gtk_widget(candidate)) != 0 {
                return candidate
            }
            node = current.pointee.next
        }
        return nil
    }

    /// The text of every label under `root`.
    package static func labels(in root: UnsafeMutablePointer<GtkWindow>) -> [String] {
        var found: [String] = []
        func visit(_ widget: UnsafeMutablePointer<GtkWidget>) {
            if g_type_check_instance_is_a(
                UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GTypeInstance.self), gtk_label_get_type()
            ) != 0, let text = gtk_label_get_text(terminal_gtk_label(widget)) {
                found.append(String(cString: text))
            }
            var child = gtk_widget_get_first_child(widget)
            while let current = child {
                visit(current)
                child = gtk_widget_get_next_sibling(current)
            }
        }
        visit(terminal_gtk_widget(root))
        return found
    }
}
