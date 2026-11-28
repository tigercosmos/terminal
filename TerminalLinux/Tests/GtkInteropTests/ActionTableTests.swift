//
//  ActionTableTests.swift
//  TerminalLinux
//

import CGtk
import GtkTestSupport
import Testing

@testable import GtkInterop

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct ActionTableTests {
    final class State {
        var isEnabled = false
        var runs = 0
    }

    private func commands(_ state: State, accels: [String]) -> [ActionCommand] {
        [ActionCommand(name: "close-pane", accels: accels, isEnabled: { state.isEnabled }, run: { state.runs += 1 })]
    }

    /// Never registered, so nothing reaches the session bus.
    private func makeApplication() -> UnsafeMutablePointer<GtkApplication> {
        gtk_application_new("org.terminal.GtkInteropTests", G_APPLICATION_NON_UNIQUE)!
    }

    /// GIO answers `GActionGroup` calls on an application only once it is
    /// registered, which would reach the session bus; the action itself is
    /// what a registered application and its accelerators activate.
    @Test func applicationActionsFollowIsEnabled() throws {
        let application = makeApplication()
        let state = State()
        weak var weakTable: ActionTable?
        do {
            let table = ActionTable.install(commands(state, accels: ["<Control><Shift>w"]), on: application)
            weakTable = table
            let action = try #require(g_action_map_lookup_action(terminal_g_action_map(application), "close-pane"))
            #expect(!table.isEnabled("close-pane"))
            #expect(g_action_get_enabled(action) == 0)

            g_action_activate(action, nil)
            #expect(table.activate("close-pane") == false)
            #expect(state.runs == 0, "a disabled action does not run")

            state.isEnabled = true
            table.refresh()
            #expect(table.isEnabled("close-pane"))
            #expect(g_action_get_enabled(action) != 0)
            g_action_activate(action, nil)
            #expect(table.activate("close-pane"))
            #expect(state.runs == 2)

            // Enabled in GIO's eyes but not now: the run is checked again.
            state.isEnabled = false
            g_action_activate(action, nil)
            #expect(state.runs == 2)
        }

        let accels = gtk_application_get_accels_for_action(application, "app.close-pane")!
        #expect(accels[0].map { String(cString: $0) } == "<Shift><Control>w")
        #expect(accels[1] == nil)
        g_strfreev(accels)

        #expect(weakTable != nil, "the application owns its table")
        g_object_unref(application)
        #expect(weakTable == nil)
    }

    /// The local table's shortcut resolves through a named action, which GTK
    /// does not count as handled while the action is disabled — so the key
    /// goes on to the focused widget, as risk 2 in the plan needs.
    @Test func localShortcutsPassKeysOnWhileDisabled() {
        let widget = owned(gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!)
        defer { g_object_unref(widget) }
        let state = State()
        let table = ActionTable.installLocal(
            commands(state, accels: ["<Control>Return", "<Control>KP_Enter"]), on: widget, prefix: "commit",
            phase: GTK_PHASE_CAPTURE
        )
        #expect(table.detailedName("close-pane") == "commit.close-pane")

        let controller = shortcutController(of: widget)
        #expect(controller != nil)
        if let controller {
            let shortcuts = terminal_gtk_shortcut_controller(UnsafeMutableRawPointer(controller))
            #expect(gtk_shortcut_controller_get_scope(shortcuts) == GTK_SHORTCUT_SCOPE_LOCAL)
            #expect(gtk_event_controller_get_propagation_phase(controller) == GTK_PHASE_CAPTURE)
            #expect(g_list_model_get_n_items(terminal_g_list_model(UnsafeMutableRawPointer(controller))) == 2)
            g_object_unref(UnsafeMutableRawPointer(controller))
        }

        let action = gtk_named_action_new("commit.close-pane")!
        defer { g_object_unref(UnsafeMutableRawPointer(action)) }
        #expect(gtk_shortcut_action_activate(action, GTK_SHORTCUT_ACTION_EXCLUSIVE, widget, nil) == 0)
        #expect(state.runs == 0)

        state.isEnabled = true
        table.refresh()
        #expect(gtk_shortcut_action_activate(action, GTK_SHORTCUT_ACTION_EXCLUSIVE, widget, nil) != 0)
        #expect(state.runs == 1)
        #expect(Widgets.activateAction(widget, "commit.close-pane"))
        #expect(state.runs == 2)
    }

    /// AdwTabView's own Ctrl+Tab, Ctrl+PageUp and Alt+digit bindings come
    /// off, so the app's table decides those keys.
    @Test func tabViewShortcutsCanBeRemoved() {
        adw_init()
        let tabView = owned(terminal_gtk_widget(UnsafeMutableRawPointer(adw_tab_view_new()))!)
        defer { g_object_unref(tabView) }
        #expect(ActionTable.removeShortcutControllers(from: tabView) == 1)
        #expect(shortcutController(of: tabView) == nil)
        #expect(ActionTable.removeShortcutControllers(from: tabView) == 0)
    }

    /// The widget's shortcut controller, with a reference the caller drops.
    private func shortcutController(of widget: UnsafeMutablePointer<GtkWidget>) -> OpaquePointer? {
        let controllers = gtk_widget_observe_controllers(widget)!
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        for index in 0..<g_list_model_get_n_items(controllers) {
            guard let controller = g_list_model_get_item(controllers, index) else { continue }
            if terminal_object_is_a(controller, gtk_shortcut_controller_get_type()) != 0 {
                return OpaquePointer(controller)
            }
            g_object_unref(controller)
        }
        return nil
    }
}

/// Table checks need no display: accelerator parsing is GTK's keyval
/// tables, not the display's keymap.
struct ActionTableProblemTests {
    @Test func problemsFindCollisionsBadAccelsAndRepeatedNames() {
        let commands = [
            ActionCommand(name: "new-session", accels: ["<Control><Shift>t"]) {},
            ActionCommand(name: "reopen", accels: ["<Shift><Primary>T"]) {},
            ActionCommand(name: "zoom-in", accels: ["<Control>equal", "<Control>plus"]) {},
            ActionCommand(name: "broken", accels: ["<Control>nosuchkey"]) {},
            ActionCommand(name: "zoom-in") {},
        ]
        let problems = ActionTable.problems(in: commands)
        #expect(problems.contains(.duplicateTrigger(accel: "<Control><Shift>t", commands: ["new-session", "reopen"])))
        #expect(problems.contains(.unparsable(accel: "<Control>nosuchkey", command: "broken")))
        #expect(problems.contains(.duplicateName("zoom-in")))
        #expect(problems.count == 3, "\(problems)")
        #expect(ActionTable.problems(in: Array(commands.prefix(1))).isEmpty)
    }

    @Test func accelLabelsReadAsGTKShowsThem() {
        #expect(ActionTable.label(forAccel: "<Control><Shift>t") == "Shift+Ctrl+T")
        #expect(ActionTable.label(forAccel: "<Control>nosuchkey") == nil)
    }
}
