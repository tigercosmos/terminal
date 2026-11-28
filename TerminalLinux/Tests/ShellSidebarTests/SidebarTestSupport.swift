//
//  SidebarTestSupport.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import ShellInterfaces
import TerminalCore
import WorkspaceFakes
import WorkspaceModel

@testable import ShellSidebar

/// Whether GTK could open a display for this test process, with libadwaita
/// and GLib's warnings watched for the domains these views touch
/// (`GtkTestDisplay`, `LogWatch` in `Tests/GtkTestSupport`, which also has
/// the main-loop drain, `Log` and `FinalizationWatch`).
///
/// No test presents a window: views go into an unshown `GtkWindow` (a list
/// view sets its rows up only once rooted), are measured and allocated, and
/// are driven through their actions, their signals and the model.
enum TestDisplay {
    static let isAvailable: Bool = {
        guard GtkTestDisplay.open(adwaita: true) else { return false }
        LogWatch.install(.handlers)
        return true
    }()

    static func check() -> Bool { isAvailable }
}

// MARK: - A window that is never shown

/// An unshown window holding `child`, measured and allocated so lists set
/// their rows up. Destroy it at the end of the test.
func host(_ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 900, height: Int32 = 700) -> UnsafeMutablePointer<GtkWidget> {
    let window = gtk_window_new()!
    gtk_window_set_child(terminal_gtk_window(window), child)
    allocate(window, child, width: width, height: height)
    return window
}

/// Lays `child` out at a fixed size, as showing the window would.
func allocate(_ window: UnsafeMutablePointer<GtkWidget>, _ child: UnsafeMutablePointer<GtkWidget>, width: Int32 = 900, height: Int32 = 700) {
    var minimum: Int32 = 0
    var natural: Int32 = 0
    gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
    gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, width, &minimum, &natural, nil, nil)
    var allocation = GtkAllocation(x: 0, y: 0, width: max(width, minimum), height: height)
    gtk_widget_size_allocate(child, &allocation, -1)
}

// MARK: - Fake panes and tab contents

// The fake terminals, their factory and `makeWorkspace` are the shared ones
// in `Tests/WorkspaceFakes`.

/// What the tabs view shows inside a page: a plain box standing in for the
/// split layout.
final class FakeTabContent: ShellView {
    let widget: UnsafeMutablePointer<GtkWidget>
    let tabID: UUID

    init(tabID: UUID) {
        self.tabID = tabID
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
    }
}

/// A `TabContentFactory` that makes `FakeTabContent`s and remembers each.
final class FakeContentFactory {
    private(set) var made: [(tabID: UUID, projectID: UUID, widget: UnsafeMutablePointer<GtkWidget>)] = []
    private var contents: [UUID: WeakContent] = [:]

    var factory: TabContentFactory {
        { [self] tab, project in
            let content = FakeTabContent(tabID: tab.id)
            made.append((tab.id, project.id, content.widget))
            contents[tab.id] = WeakContent(content: content)
            return content
        }
    }

    func widget(for tabID: UUID) -> UnsafeMutablePointer<GtkWidget>? {
        made.last { $0.tabID == tabID }?.widget
    }

    func content(for tabID: UUID) -> FakeTabContent? { contents[tabID]?.content }

    private struct WeakContent {
        weak var content: FakeTabContent?
    }
}

// MARK: - Shortcut controllers

/// Every key trigger bound by a shortcut controller on `widget` or below,
/// as `scope: trigger` strings — what a test reads to see who owns a key.
func shortcutTriggers(under widget: UnsafeMutablePointer<GtkWidget>) -> [String] {
    var triggers: [String] = []
    var stack = [widget]
    while let current = stack.popLast() {
        triggers += shortcutTriggers(on: current)
        var child = gtk_widget_get_first_child(current)
        while let next = child {
            stack.append(next)
            child = gtk_widget_get_next_sibling(next)
        }
    }
    return triggers
}

func shortcutTriggers(on widget: UnsafeMutablePointer<GtkWidget>) -> [String] {
    var triggers: [String] = []
    let controllers = gtk_widget_observe_controllers(widget)!
    defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
    for index in 0..<g_list_model_get_n_items(controllers) {
        guard let controller = g_list_model_get_item(controllers, index) else { continue }
        defer { g_object_unref(controller) }
        guard terminal_object_is_a(controller, gtk_shortcut_controller_get_type()) != 0 else { continue }
        let scope = gtk_shortcut_controller_get_scope(terminal_gtk_shortcut_controller(controller))
        let model = terminal_g_list_model(controller)
        for item in 0..<g_list_model_get_n_items(model) {
            guard let shortcut = g_list_model_get_item(model, item) else { continue }
            defer { g_object_unref(shortcut) }
            guard terminal_is_shortcut(shortcut) != 0,
                  let trigger = gtk_shortcut_get_trigger(terminal_gtk_shortcut(shortcut)),
                  let text = gtk_shortcut_trigger_to_string(trigger) else { continue }
            triggers.append("\(scope.rawValue): \(String(cString: text))")
            g_free(text)
        }
    }
    return triggers
}

/// The key `accel` names as GTK matches it, so `<Primary>Tab` and
/// `<Control>Tab` compare equal.
func normalizedKey(_ accel: String) -> String? {
    var keyval: guint = 0
    var modifiers = GdkModifierType(rawValue: 0)
    guard gtk_accelerator_parse(accel, &keyval, &modifiers) != 0, keyval != 0 else { return nil }
    return "\(gdk_keyval_to_lower(keyval)):\(modifiers.rawValue & gtk_accelerator_get_default_mod_mask().rawValue)"
}

// MARK: - Menus

/// The items of a `GMenuModel`, sections flattened: (label, action).
func menuItems(_ model: OpaquePointer) -> [(label: String, action: String)] {
    var items: [(String, String)] = []
    let menu = terminal_g_menu_model(UnsafeMutableRawPointer(model))
    for index in 0..<g_menu_model_get_n_items(menu) {
        if let section = g_menu_model_get_item_link(menu, index, "section") {
            items += menuItems(OpaquePointer(section))
            g_object_unref(UnsafeMutableRawPointer(section))
            continue
        }
        let label = terminal_menu_item_dup_string(menu, index, "label").map { pointer -> String in
            defer { g_free(pointer) }
            return String(cString: pointer)
        } ?? ""
        let action = terminal_menu_item_dup_string(menu, index, "action").map { pointer -> String in
            defer { g_free(pointer) }
            return String(cString: pointer)
        } ?? ""
        items.append((label, action))
    }
    return items
}

/// `[MenuItem]` flattened the same way, for menus built per popup.
func flatten(_ items: [MenuItem]) -> [(label: String, action: String)] {
    items.flatMap { item -> [(label: String, action: String)] in
        switch item {
        case let .action(label, action, _): [(label, action)]
        case let .section(items, _): flatten(items)
        case let .submenu(_, items): flatten(items)
        }
    }
}

func labelText(_ label: UnsafeMutablePointer<GtkWidget>) -> String {
    gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) } ?? ""
}

/// Emits `signal`, one taking no arguments and returning nothing, on
/// `instance` — the way GTK does when the user triggers it. Through
/// `g_signal_emitv`, since `g_signal_emit_by_name` is variadic.
func emit(_ instance: gpointer, _ signal: String) {
    let id = g_signal_lookup(signal, terminal_object_type(instance))
    precondition(id != 0, "no signal \(signal)")
    var parameters = [GValue()]
    g_value_init(&parameters[0], terminal_object_type(instance))
    g_value_set_object(&parameters[0], instance)
    g_signal_emitv(&parameters, id, 0, nil)
    g_value_unset(&parameters[0])
}

/// Tab content that takes a tab dropped on it, as the split layout does:
/// records each call, and merges the tab into its own on a drop.
final class FakeDropContent: ShellView, TabDropTarget {
    let widget: UnsafeMutablePointer<GtkWidget>
    let tab: PaneTab
    weak var project: Project?
    private(set) var moves: [(point: CGPoint, tabID: UUID?)] = []
    private(set) var drops: [(tabID: UUID, point: CGPoint)] = []
    private(set) var clears = 0

    init(tab: PaneTab, project: Project) {
        self.tab = tab
        self.project = project
        widget = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
    }

    func tabDragMoved(to point: CGPoint, from tabID: UUID?) -> Bool {
        moves.append((point, tabID))
        return tabID != tab.id
    }

    func performTabDrop(_ tabID: UUID, at point: CGPoint) -> Bool {
        drops.append((tabID, point))
        return project?.moveTab(tabID, into: tab.id, toward: .right, beside: tab.allPanes[0].id) ?? false
    }

    func clearTabDrop() {
        clears += 1
    }
}
