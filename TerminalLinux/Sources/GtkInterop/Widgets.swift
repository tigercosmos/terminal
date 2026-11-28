//
//  Widgets.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport

/// Small builders for the widgets every panel makes, so panel code reads as
/// what it shows rather than as casts and `GValue`s.
///
/// Every builder returns a new *floating* widget, as `gtk_*_new` does: the
/// first container it is added to takes it over, and nothing needs
/// unreffing. A closure a builder connects (`button`'s action) is owned by
/// the widget's signal connection; capture a controller `[weak self]`.
///
/// Threading: main actor.
public enum Widgets {
    /// A label showing `text` as plain text — never markup, since much of
    /// what panels show (paths, branch names, commit subjects) is untrusted.
    /// One line ellipsized at the end, as a sidebar row wants, unless
    /// `wraps`.
    ///
    /// One line means one line whatever `text` holds, there and in any text
    /// set later: a terminal title is untrusted, and fifty lines of one —
    /// split by `\n`, U+2028, any separator — would otherwise grow a pane
    /// header until the terminal under it is squeezed away. Single-line
    /// mode draws separators as glyphs and fixes the height to one line of
    /// the font; ellipsizing alone leaves the line count unlimited. The
    /// macOS labels are `.lineLimit(1)`.
    public static func label(
        _ text: String, classes: [String] = [], xalign: Float = 0, wraps: Bool = false
    ) -> UnsafeMutablePointer<GtkWidget> {
        let widget = gtk_label_new(text)!
        let label = terminal_gtk_label(widget)
        gtk_label_set_xalign(label, xalign)
        if wraps {
            gtk_label_set_wrap(label, 1)
            gtk_label_set_wrap_mode(label, PANGO_WRAP_WORD_CHAR)
        } else {
            gtk_label_set_ellipsize(label, PANGO_ELLIPSIZE_END)
            gtk_label_set_single_line_mode(label, 1)
        }
        addClasses(widget, classes)
        return widget
    }

    /// A text button.
    public static func button(
        label: String, classes: [String] = [], action: @escaping @MainActor () -> Void
    ) -> UnsafeMutablePointer<GtkWidget> {
        let widget = gtk_button_new_with_label(label)!
        addClasses(widget, classes)
        GObjectSignal.connect(widget, "clicked", action)
        return widget
    }

    /// An icon-only button. `accessibleLabel` is required, not optional: an
    /// icon is invisible to a screen reader, and the tooltip is not read as
    /// the button's name.
    public static func button(
        icon: String, tooltip: String, accessibleLabel: String, classes: [String] = ["flat"],
        action: @escaping @MainActor () -> Void
    ) -> UnsafeMutablePointer<GtkWidget> {
        let widget = gtk_button_new_from_icon_name(icon)!
        gtk_widget_set_tooltip_text(widget, tooltip)
        setAccessibleLabel(widget, accessibleLabel)
        addClasses(widget, classes)
        GObjectSignal.connect(widget, "clicked", action)
        return widget
    }

    /// A box holding `children` in order.
    public static func box(
        _ orientation: GtkOrientation, spacing: Int32 = 0, _ children: [UnsafeMutablePointer<GtkWidget>] = [],
        classes: [String] = []
    ) -> UnsafeMutablePointer<GtkWidget> {
        let widget = gtk_box_new(orientation, spacing)!
        let box = terminal_gtk_box(widget)
        for child in children { gtk_box_append(box, child) }
        addClasses(widget, classes)
        return widget
    }

    /// A scrolled window around `child`; by default it scrolls vertically and
    /// never sideways, which is what a list or a panel wants.
    public static func scrolled(
        _ child: UnsafeMutablePointer<GtkWidget>,
        horizontal: GtkPolicyType = GTK_POLICY_NEVER, vertical: GtkPolicyType = GTK_POLICY_AUTOMATIC
    ) -> UnsafeMutablePointer<GtkWidget> {
        let widget = gtk_scrolled_window_new()!
        let scrolled = terminal_gtk_scrolled_window(widget)
        gtk_scrolled_window_set_policy(scrolled, horizontal, vertical)
        gtk_scrolled_window_set_child(scrolled, child)
        return widget
    }

    /// `text` escaped for a property GTK parses as Pango markup — an
    /// `AdwTabPage` tooltip, `gtk_widget_set_tooltip_markup` — so that it
    /// shows literally. A terminal title or a path is untrusted: as markup,
    /// `<span size="…">` would restyle the tooltip, and a stray `<` would
    /// fail to parse and blank it.
    public static func markupEscaped(_ text: String) -> String {
        guard let escaped = g_markup_escape_text(text, -1) else { return "" }
        defer { g_free(escaped) }
        return String(cString: escaped)
    }

    // MARK: - Styling

    /// Replaces the widget's CSS classes with exactly `classes`.
    public static func setClasses(_ widget: UnsafeMutablePointer<GtkWidget>, _ classes: [String]) {
        withCStringArray(classes) { gtk_widget_set_css_classes(widget, $0) }
    }

    /// Adds each of `classes`, keeping the widget's own.
    public static func addClasses(_ widget: UnsafeMutablePointer<GtkWidget>, _ classes: [String]) {
        for name in classes { gtk_widget_add_css_class(widget, name) }
    }

    /// Adds or removes one class.
    public static func setClass(_ widget: UnsafeMutablePointer<GtkWidget>, _ name: String, _ isOn: Bool) {
        if isOn {
            gtk_widget_add_css_class(widget, name)
        } else {
            gtk_widget_remove_css_class(widget, name)
        }
    }

    // MARK: - Properties

    // One property of any GObject by name, for the properties GTK has no
    // setter for (or has one only in a later version). A wrong name or type
    // logs a GLib critical and changes nothing.

    public static func setProperty(_ object: gpointer, _ name: String, _ value: Bool) {
        terminal_object_set_bool(object, name, value ? 1 : 0)
    }

    public static func setProperty(_ object: gpointer, _ name: String, _ value: Int32) {
        terminal_object_set_int(object, name, value)
    }

    public static func setProperty(_ object: gpointer, _ name: String, _ value: UInt32) {
        terminal_object_set_uint(object, name, value)
    }

    public static func setProperty(_ object: gpointer, _ name: String, _ value: Double) {
        terminal_object_set_double(object, name, value)
    }

    public static func setProperty(_ object: gpointer, _ name: String, _ value: String?) {
        terminal_object_set_string(object, name, value)
    }

    public static func intProperty(_ object: gpointer, _ name: String) -> Int32 {
        terminal_object_get_int(object, name)
    }

    public static func stringProperty(_ object: gpointer, _ name: String) -> String? {
        guard let value = terminal_object_dup_string(object, name) else { return nil }
        defer { g_free(value) }
        return String(cString: value)
    }

    // MARK: - Focus

    /// Whether the keyboard focus of `root` — `widget`'s own window unless
    /// given — is `widget` or a widget inside it, whether or not that window
    /// is the active one. False for a widget in no window.
    public static func containsFocus(
        _ widget: UnsafeMutablePointer<GtkWidget>, root: OpaquePointer? = nil
    ) -> Bool {
        guard let root = root ?? gtk_widget_get_root(widget), let focus = gtk_root_get_focus(root) else {
            return false
        }
        return focus == widget || gtk_widget_is_ancestor(focus, widget) != 0
    }

    // MARK: - Accessibility and actions

    /// The name a screen reader announces for `widget`.
    public static func setAccessibleLabel(_ widget: UnsafeMutablePointer<GtkWidget>, _ label: String) {
        terminal_accessible_set_label(terminal_gtk_accessible(widget), label)
    }

    /// Extra text a screen reader offers after the name.
    public static func setAccessibleDescription(_ widget: UnsafeMutablePointer<GtkWidget>, _ description: String) {
        terminal_accessible_set_description(terminal_gtk_accessible(widget), description)
    }

    /// Activates the action `name` (`app.new-session`, `editor.save`) as
    /// seen from `widget`, so it resolves through the widget's ancestors the
    /// way a shortcut or a menu item would. `parameter`, a floating
    /// `GVariant`, is consumed. Returns false when no such action is in
    /// reach.
    @discardableResult
    public static func activateAction(
        _ widget: UnsafeMutablePointer<GtkWidget>, _ name: String, parameter: OpaquePointer? = nil
    ) -> Bool {
        gtk_widget_activate_action_variant(widget, name, parameter) != 0
    }
}

/// A NULL-terminated array of C strings, valid during `body`.
public func withCStringArray<Result>(
    _ strings: [String], _ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> Result
) -> Result {
    let copies = strings.map { strdup($0) }
    defer { copies.forEach { free($0) } }
    var array: [UnsafePointer<CChar>?] = copies.map { UnsafePointer($0) } + [nil]
    return array.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
