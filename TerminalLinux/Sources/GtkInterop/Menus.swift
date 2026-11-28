//
//  Menus.swift
//  TerminalLinux
//

import CGtk
import Foundation

/// One entry of a menu described in Swift, turned into a `GMenu` by
/// `Menus.make`. Items name actions (`app.close-pane`, `row.rename`), so a
/// menu greys out an entry by itself when its action is disabled — the same
/// state `ActionTable.refresh()` keeps for the shortcuts.
///
/// An entry's or a submenu's label is shown letter for letter: `Menus.make`
/// escapes it (`Menus.label`), so a label holding text the app did not
/// write — a project's or tab's name, a process's, a Git remote's — marks no
/// mnemonic. A section's heading is passed on as it is: GTK 4.6's popover
/// menus draw no heading at all.
public indirect enum MenuItem {
    /// An entry running `action`. With `target`, the action must take a
    /// string parameter (`s`) and receives it.
    case action(_ label: String, _ action: String, target: String? = nil)
    /// A group of entries set off by separators, with an optional heading.
    case section(_ items: [MenuItem], label: String? = nil)
    case submenu(_ label: String, _ items: [MenuItem])

    /// What an entry runs: its action and target together. The key of an
    /// accelerator a menu shows beside the entry (`Menus.make`).
    public struct Entry: Hashable, Sendable {
        public let action: String
        public let target: String?

        public init(_ action: String, target: String? = nil) {
            self.action = action
            self.target = target
        }
    }
}

/// Menus from Swift descriptions, and popovers showing them.
///
/// Threading: main actor.
public enum Menus {
    /// `text` as a menu label shows it, letter for letter. A popover menu
    /// reads `_` as the mark of the next letter's mnemonic: a project called
    /// `my_app` would lose its underscore, and a process called
    /// `chrome_crashpad` would make `c` a key that chooses Kill Process while
    /// the menu is open. A doubled underscore is drawn as one and marks
    /// nothing.
    ///
    /// Applied to every label GTK reads mnemonics in, here and in
    /// `Dialogs`, whole and after any translation: the app's own strings
    /// mark no mnemonics either, so nothing is lost, and a name — the
    /// user's, a process's, a repository's — needs nothing at its call site.
    nonisolated static func label(_ text: String) -> String {
        text.replacingOccurrences(of: "_", with: "__")
    }

    /// A new `GMenu` (full reference, the caller's to unref once whatever
    /// shows it has taken its own) holding `items`.
    ///
    /// `shownAccelerators` gives the key drawn beside an entry, as
    /// `gtk_accelerator_parse` spells it, for one whose own action has none:
    /// GTK shows an action's accelerator only beside an entry naming that
    /// action without a target, so an entry bound to what it names by an ID
    /// — a tab, a project — would otherwise show no key while one still
    /// reaches it. It only draws the key (the item's `accel` attribute,
    /// which GTK 4's menus read before the application's accelerators); it
    /// binds nothing, and the key keeps running whatever it ran.
    public static func make(_ items: [MenuItem], shownAccelerators: [MenuItem.Entry: String] = [:]) -> OpaquePointer {
        let menu = g_menu_new()!
        for item in items { append(item, to: menu, shownAccelerators: shownAccelerators) }
        return menu
    }

    /// Pops up `model` as a context menu pointing at `point` in `widget`'s
    /// coordinates — a right-click on a row, a tab, a file.
    ///
    /// Ownership: the popover is parented to `widget`, which is where its
    /// items resolve their actions, and unparents itself after it closes.
    /// The unparent waits for an idle: GTK closes the popover before it
    /// activates the chosen item, and the activation needs the popover still
    /// in the widget tree. `widget` must be mapped, or nothing shows, and
    /// its class must unparent children at dispose — GTK's containers and
    /// `Container` do — or a popover open when it goes outlives it.
    @discardableResult
    public static func popover(
        _ model: OpaquePointer, at point: (x: Double, y: Double), in widget: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget> {
        let popover = gtk_popover_menu_new_from_model(terminal_g_menu_model(UnsafeMutableRawPointer(model)))!
        gtk_widget_set_parent(popover, widget)
        var rect = GdkRectangle(x: Int32(point.x), y: Int32(point.y), width: 1, height: 1)
        gtk_popover_set_pointing_to(terminal_gtk_popover(popover), &rect)
        gtk_popover_set_has_arrow(terminal_gtk_popover(popover), 0)
        gtk_widget_set_halign(popover, GTK_ALIGN_START)
        GObjectSignal.connect(popover, "closed") {
            // Held until the idle runs: if `widget` is disposed meanwhile it
            // unparents the popover, which would otherwise free it under us.
            g_object_ref(popover)
            GLibTimeout.once(after: 0) {
                if gtk_widget_get_parent(popover) != nil { gtk_widget_unparent(popover) }
                g_object_unref(popover)
            }
        }
        gtk_popover_popup(terminal_gtk_popover(popover))
        return popover
    }

    private static func append(
        _ item: MenuItem, to menu: OpaquePointer, shownAccelerators: [MenuItem.Entry: String]
    ) {
        switch item {
        case let .action(text, action, target):
            let entry = g_menu_item_new(Menus.label(text), nil)!
            // The target variant is floating; the item sinks it.
            g_menu_item_set_action_and_target_value(entry, action, target.map { g_variant_new_string($0) })
            if let accelerator = shownAccelerators[MenuItem.Entry(action, target: target)] {
                g_menu_item_set_attribute_value(entry, "accel", g_variant_new_string(accelerator))
            }
            g_menu_append_item(menu, entry)
            g_object_unref(UnsafeMutableRawPointer(entry))
        case let .section(items, label):
            let section = make(items, shownAccelerators: shownAccelerators)
            g_menu_append_section(menu, label, terminal_g_menu_model(UnsafeMutableRawPointer(section)))
            g_object_unref(UnsafeMutableRawPointer(section))
        case let .submenu(text, items):
            let submenu = make(items, shownAccelerators: shownAccelerators)
            g_menu_append_submenu(menu, Menus.label(text), terminal_g_menu_model(UnsafeMutableRawPointer(submenu)))
            g_object_unref(UnsafeMutableRawPointer(submenu))
        }
    }
}
