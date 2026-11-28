//
//  DialogAndMenuTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import GtkTestSupport
import Testing

@testable import GtkInterop

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct DialogTests {
    private let buttons = [
        DialogButton("Cancel", role: .cancel),
        DialogButton("Discard", role: .destructive, isDefault: true),
    ]

    @Test func aResponseAnswersTheButtonsIndexAndDestroysTheDialog() {
        let answers = Log<Int?>()
        let dialog = Dialogs.makeConfirm(
            parent: nil, title: "Discard changes?", body: "Two files.", buttons: buttons,
            type: GTK_MESSAGE_WARNING
        ) { answers.append($0) }
        let watch = FinalizationWatch(dialog)
        #expect(gtk_widget_get_visible(dialog) == 0, "never shown")

        let discard = gtk_dialog_get_widget_for_response(terminal_gtk_dialog(dialog), 1)!
        #expect(gtk_widget_has_css_class(discard, CSSClass.destructiveAction) != 0)
        #expect(gtk_widget_has_css_class(discard, CSSClass.suggestedAction) == 0)

        gtk_dialog_response(terminal_gtk_dialog(dialog), 1)
        #expect(answers.entries == [1])
        #expect(watch.isFinalized)
    }

    @Test func escapeAnswersTheCancelButton() {
        let answers = Log<Int?>()
        let dialog = Dialogs.makeConfirm(
            parent: nil, title: "Discard?", body: "", buttons: buttons, type: GTK_MESSAGE_QUESTION
        ) { answers.append($0) }
        // What GtkDialog's Escape binding and the close button send.
        gtk_dialog_response(terminal_gtk_dialog(dialog), GTK_RESPONSE_DELETE_EVENT.rawValue)
        #expect(answers.entries == [0])
    }

    @Test func dismissingWithoutACancelButtonAnswersNil() {
        let answers = Log<Int?>()
        let dialog = Dialogs.makeConfirm(
            parent: nil, title: "Done", body: "", buttons: [DialogButton("OK", role: .suggested)],
            type: GTK_MESSAGE_INFO
        ) { answers.append($0) }
        gtk_dialog_response(terminal_gtk_dialog(dialog), GTK_RESPONSE_DELETE_EVENT.rawValue)
        #expect(answers.entries == [nil])
    }

    /// Closing the parent destroys the dialog with no response; the caller
    /// still gets exactly one answer.
    @Test func aDestroyedParentStillAnswersOnce() {
        let parent = gtk_window_new()!
        let answers = Log<Int?>()
        let dialog = Dialogs.makeConfirm(
            parent: terminal_gtk_window(parent), title: "Discard?", body: "", buttons: buttons,
            type: GTK_MESSAGE_QUESTION
        ) { answers.append($0) }
        let watch = FinalizationWatch(dialog)

        gtk_window_destroy(terminal_gtk_window(parent))
        #expect(answers.entries == [0])
        #expect(watch.isFinalized)
    }

    /// A button's label is drawn as written: GTK reads it for a mnemonic,
    /// and the underscore is doubled before it does.
    @Test func aButtonLabelMarksNoMnemonic() {
        let dialog = Dialogs.makeConfirm(
            parent: nil, title: "Delete?", body: "", buttons: [DialogButton("Delete my_file", role: .destructive)],
            type: GTK_MESSAGE_QUESTION
        ) { _ in }
        let button = gtk_dialog_get_widget_for_response(terminal_gtk_dialog(dialog), 0)!
        #expect(gtk_button_get_use_underline(terminal_gtk_button(button)) != 0, "GTK reads this label for a mnemonic")
        #expect(gtk_button_get_label(terminal_gtk_button(button)).map { String(cString: $0) } == "Delete my__file")
        // What it draws: the name, underscore and all.
        let drawn = gtk_button_get_child(terminal_gtk_button(button))!
        #expect(gtk_label_get_text(terminal_gtk_label(drawn)).map { String(cString: $0) } == "Delete my_file")
        gtk_window_destroy(terminal_gtk_window(dialog))
    }

    @Test func confirmAwaitsTheAnswer() async {
        let answer = await Dialogs.confirm(
            parent: nil, title: "Discard?", body: "", buttons: buttons, type: GTK_MESSAGE_QUESTION
        ) { dialog in
            gtk_dialog_response(terminal_gtk_dialog(dialog), 1)
        }
        #expect(answer == 1)
    }
}

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct MenuTests {
    @Test func menusFollowTheirDescription() {
        let menu = Menus.make([
            .action("New Session", "app.new-session"),
            .section([.action("Rename", "row.rename", target: "project-1")]),
            .submenu("Move To", [.action("Left", "row.move-left"), .action("Right", "row.move-right")]),
        ])
        defer { g_object_unref(UnsafeMutableRawPointer(menu)) }
        let model = terminal_g_menu_model(UnsafeMutableRawPointer(menu))!
        #expect(g_menu_model_get_n_items(model) == 3)
        #expect(string(model, 0, "label") == "New Session")
        #expect(string(model, 0, "action") == "app.new-session")
        #expect(string(model, 0, "target") == nil)

        let section = g_menu_model_get_item_link(model, 1, "section")!
        #expect(string(section, 0, "action") == "row.rename")
        #expect(string(section, 0, "target") == "project-1")
        g_object_unref(section)

        #expect(string(model, 2, "label") == "Move To")
        let submenu = g_menu_model_get_item_link(model, 2, "submenu")!
        #expect(g_menu_model_get_n_items(submenu) == 2)
        g_object_unref(submenu)
    }

    /// An entry bound to what it names by a target shows the key it is
    /// given, there only: the item's `accel`, which the popover draws
    /// beside the label. Without it GTK draws a key only for an action
    /// without a target, so a tab entry run by the tab's ID showed none.
    @Test func anEntryShowsTheKeyItIsGivenAndOnlyThat() {
        let menu = Menus.make([
            .action("New Session", "app.new-session"),
            .section([
                .action("alpha", "app.pick", target: "id-1"),
                .action("beta", "app.pick", target: "id-2"),
            ]),
            .submenu("More", [.action("gamma", "app.pick", target: "id-3")]),
        ], shownAccelerators: [
            MenuItem.Entry("app.pick", target: "id-1"): "<Alt>1",
            MenuItem.Entry("app.pick", target: "id-3"): "<Control><Alt>3",
            MenuItem.Entry("app.pick", target: "elsewhere"): "<Alt>9",
        ])
        defer { g_object_unref(UnsafeMutableRawPointer(menu)) }
        let model = terminal_g_menu_model(UnsafeMutableRawPointer(menu))!
        #expect(string(model, 0, "accel") == nil)
        let section = g_menu_model_get_item_link(model, 1, "section")!
        #expect(string(section, 0, "accel") == "<Alt>1")
        #expect(string(section, 1, "accel") == nil, "another target of the same action shows nothing")
        g_object_unref(section)
        let submenu = g_menu_model_get_item_link(model, 2, "submenu")!
        #expect(string(submenu, 0, "accel") == "<Control><Alt>3", "into submenus too")
        g_object_unref(submenu)

        // What the popover draws: each entry's text and the key beside it.
        let popover = gtk_popover_menu_new_from_model(model)!
        g_object_ref_sink(UnsafeMutableRawPointer(popover))
        defer { g_object_unref(UnsafeMutableRawPointer(popover)) }
        let drawn = labelsOfEachEntry(in: popover)
        #expect(drawn["alpha"] == [ActionTable.label(forAccel: "<Alt>1") ?? "?"])
        #expect(drawn["beta"] == [])
        #expect(drawn["gamma"] == [ActionTable.label(forAccel: "<Control><Alt>3") ?? "?"])
    }

    /// Labels are drawn as written, underscores and all: an entry's and a
    /// submenu's are escaped on the way into the `GMenu`. A section's
    /// heading is passed on as it is; GTK 4.6's popover draws none.
    @Test func labelsMarkNoMnemonic() {
        let menu = Menus.make([
            .action("my_app", "app.pick", target: "id-1"),
            .section([.action("chrome_crashpad", "app.kill")], label: "head_ing"),
            .submenu("sub_menu", [.action("my_fork", "app.publish")]),
        ])
        defer { g_object_unref(UnsafeMutableRawPointer(menu)) }
        let model = terminal_g_menu_model(UnsafeMutableRawPointer(menu))!
        #expect(string(model, 0, "label") == "my__app")
        #expect(string(model, 1, "label") == "head_ing")
        #expect(string(model, 2, "label") == "sub__menu")

        let popover = gtk_popover_menu_new_from_model(model)!
        g_object_ref_sink(UnsafeMutableRawPointer(popover))
        defer { g_object_unref(UnsafeMutableRawPointer(popover)) }
        let entries = labelsOfEachEntry(in: popover).keys
        for shown in ["my_app", "chrome_crashpad", "sub_menu", "my_fork"] {
            #expect(entries.contains(shown), "\(shown) among \(Array(entries))")
        }
    }

    /// Every `GtkModelButton` under `root` by its first label, with the
    /// labels after it — the key, when one is drawn.
    private func labelsOfEachEntry(in root: UnsafeMutablePointer<GtkWidget>) -> [String: [String]] {
        let buttonType = g_type_from_name("GtkModelButton")
        var entries: [String: [String]] = [:]
        func labels(_ widget: UnsafeMutablePointer<GtkWidget>) -> [String] {
            var found: [String] = []
            if terminal_object_is_a(UnsafeMutableRawPointer(widget), gtk_label_get_type()) != 0 {
                found.append(gtk_label_get_text(terminal_gtk_label(widget)).map { String(cString: $0) } ?? "")
            }
            var child = gtk_widget_get_first_child(widget)
            while let current = child {
                found += labels(current)
                child = gtk_widget_get_next_sibling(current)
            }
            return found
        }
        func visit(_ widget: UnsafeMutablePointer<GtkWidget>) {
            if buttonType != 0, terminal_object_is_a(UnsafeMutableRawPointer(widget), buttonType) != 0 {
                let texts = labels(widget)
                if let text = texts.first { entries[text] = Array(texts.dropFirst()) }
                return
            }
            var child = gtk_widget_get_first_child(widget)
            while let current = child {
                visit(current)
                child = gtk_widget_get_next_sibling(current)
            }
        }
        visit(root)
        return entries
    }

    private func string(_ model: UnsafeMutablePointer<GMenuModel>, _ index: Int32, _ attribute: String) -> String? {
        guard let value = terminal_menu_item_dup_string(model, index, attribute) else { return nil }
        defer { g_free(value) }
        return String(cString: value)
    }
}

/// Needs no display: escaping and Pango's parser are plain GLib and Pango.
struct MarkupEscapingTests {
    /// Untrusted text escaped for a markup property parses back to itself:
    /// tags show as text, and broken markup no longer fails to parse.
    @Test func escapedTextParsesBackToTheLiteralText() {
        for text in ["<b>x</b>", "<foo", "a & b", "it's \"quoted\"", "plain", ""] {
            let markup = Widgets.markupEscaped(text)
            var parsed: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<GError>?
            #expect(pango_parse_markup(markup, -1, 0, nil, &parsed, nil, &error) != 0, "\(markup)")
            if let error { g_error_free(error) }
            #expect(parsed.map { String(cString: $0) } == text)
            g_free(parsed)
        }
        // The control: unescaped, the same text is taken as markup.
        var error: UnsafeMutablePointer<GError>?
        #expect(pango_parse_markup("<foo", -1, 0, nil, nil, nil, &error) == 0)
        if let error { g_error_free(error) }
    }
}
