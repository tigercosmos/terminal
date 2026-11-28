//
//  CheckSupport.swift
//  TerminalLinux
//

import CGtk
import Foundation

// What only this check reads: GTK's settings, a widget's pointer shape, and
// bytes as it prints them. The waiter, the report and the input injector
// every check shares are in the `CheckSupport` module.

/// An `int` GtkSettings property, read through a GValue: `g_object_get` is
/// variadic, which Swift cannot call.
func gtkIntSetting(_ name: String) -> Int? {
    guard let settings = gtk_settings_get_default() else { return nil }
    var value = GValue()
    // G_TYPE_INT, which is a macro Swift does not import:
    // G_TYPE_MAKE_FUNDAMENTAL(6).
    g_value_init(&value, GType(6 << 2))
    defer { g_value_unset(&value) }
    g_object_get_property(UnsafeMutablePointer<GObject>(settings), name, &value)
    return Int(g_value_get_int(&value))
}

/// The name of the cursor set on a widget, or nil for none.
func cursorName(of widget: UnsafeMutablePointer<GtkWidget>) -> String? {
    guard let cursor = gtk_widget_get_cursor(widget), let name = gdk_cursor_get_name(cursor) else { return nil }
    return String(cString: name)
}

extension String {
    /// Bytes as the check prints them: printable ASCII as is, everything else
    /// as `\e` or `\xNN`.
    static func visible(_ bytes: [UInt8]) -> String {
        bytes.map { byte in
            switch byte {
            case 0x1b: "\\e"
            case 0x20..<0x7f: String(UnicodeScalar(byte))
            default: String(format: "\\x%02x", byte)
            }
        }.joined()
    }
}
