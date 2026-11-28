//
//  WidgetsTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import GtkTestSupport
import Testing

@testable import GtkInterop

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct WidgetsTests {
    /// Every character Pango or Unicode takes for the end of a line or a
    /// paragraph. A terminal title, a branch name or a file name can hold
    /// any of them.
    static let lineBreaks = ["\n", "\r", "\r\n", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}"]

    /// A one-line label is one line tall whatever its text holds: a program
    /// that sets its title to fifty lines must not be able to grow a pane
    /// header, a sidebar row or a tab switcher row and squeeze the terminal
    /// away.
    @Test func aOneLineLabelStaysOneLineTall() {
        let oneLine = owned(Widgets.label("title"))
        defer { g_object_unref(oneLine) }
        let expected = naturalHeight(oneLine)
        #expect(expected > 0)

        for separator in Self.lineBreaks {
            let text = (1...50).map { "line \($0)" }.joined(separator: separator)
            let label = owned(Widgets.label(text))
            defer { g_object_unref(label) }
            #expect(naturalHeight(label) == expected, "separated by \(separator.unicodeScalars.map { $0.value })")

            // Set again later, as a title that changes is.
            gtk_label_set_text(terminal_gtk_label(oneLine), text)
            #expect(naturalHeight(oneLine) == expected, "set later, separated by \(separator.unicodeScalars.map { $0.value })")
            gtk_label_set_text(terminal_gtk_label(oneLine), "title")
        }
    }

    /// The control: a wrapping label does grow with its lines, so the check
    /// above measures something.
    @Test func aWrappingLabelGrows() {
        let oneLine = owned(Widgets.label("title", wraps: true))
        defer { g_object_unref(oneLine) }
        let tall = owned(Widgets.label((1...50).map { "line \($0)" }.joined(separator: "\n"), wraps: true))
        defer { g_object_unref(tall) }
        #expect(naturalHeight(tall) > naturalHeight(oneLine) * 10)
    }

    /// The focus widget counts as in itself and in each of its ancestors,
    /// and in nothing beside it; a widget in no window holds no focus.
    @Test func focusIsInTheFocusedWidgetAndItsAncestors() {
        let window = gtk_window_new()!
        let outer = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        let inner = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        // A button, not an entry: an entry hands its focus to its text child.
        let focused = gtk_button_new_with_label("focused")!
        let beside = gtk_button_new_with_label("beside")!
        gtk_window_set_child(terminal_gtk_window(window), outer)
        gtk_box_append(terminal_gtk_box(outer), inner)
        gtk_box_append(terminal_gtk_box(inner), focused)
        gtk_box_append(terminal_gtk_box(outer), beside)
        let root = terminal_gtk_root(window)
        gtk_root_set_focus(root, focused)
        #expect(gtk_root_get_focus(root) == focused, "the fixture needs a focus widget")

        #expect(Widgets.containsFocus(focused))
        #expect(Widgets.containsFocus(inner))
        #expect(Widgets.containsFocus(outer, root: root))
        #expect(!Widgets.containsFocus(beside))
        gtk_root_set_focus(root, nil)
        #expect(!Widgets.containsFocus(outer))

        let loose = owned(gtk_button_new_with_label("loose")!)
        defer { g_object_unref(loose) }
        #expect(!Widgets.containsFocus(loose))
        // Another window's focus, asked about explicitly.
        gtk_root_set_focus(root, focused)
        #expect(!Widgets.containsFocus(loose, root: root))

        gtk_window_destroy(terminal_gtk_window(window))
        drainMainLoop()
    }

    private func naturalHeight(_ widget: UnsafeMutablePointer<GtkWidget>) -> Int32 {
        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(widget, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
        return natural
    }
}
