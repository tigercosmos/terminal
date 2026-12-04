//
//  ActionTable.swift
//  TerminalLinux
//

import CGtk

/// One command as GTK sees it: an action name, the keys that trigger it, and
/// what it does. The app builds these from its own command table — the one
/// the palette, the menus and the automation's `pressKey` also read — so this
/// module needs nothing from the workspace model.
public struct ActionCommand {
    /// The action's name without its group prefix: `new-session`, installed
    /// as `app.new-session`. GIO allows ASCII letters, digits, `-` and `.`.
    public let name: String
    /// Accelerators in `gtk_accelerator_parse` syntax: `<Alt>t`,
    /// `<Control>1`. A bracket key lists both keyvals (`<Shift><Alt>bracketright`
    /// and `<Shift><Alt>braceright`), so it works whatever the layout.
    public let accels: [String]
    /// Whether the command can run now. Read by `ActionTable.refresh()` and
    /// again before every run.
    public let isEnabled: @MainActor () -> Bool
    public let run: @MainActor () -> Void

    public init(
        name: String, accels: [String] = [], isEnabled: @escaping @MainActor () -> Bool = { true },
        run: @escaping @MainActor () -> Void
    ) {
        self.name = name
        self.accels = accels
        self.isEnabled = isEnabled
        self.run = run
    }
}

/// A set of commands installed as `GSimpleAction`s with their shortcuts.
///
/// Two scopes, because a terminal sees almost every key:
///
/// - **Application** (`install(_:on:)`): actions on the `GtkApplication`
///   with `gtk_application_set_accels_for_action`. GTK runs these from a
///   capture-phase, global-scope controller on each window, so they fire
///   *before* the focused terminal sees the key — a probe confirmed it. The
///   app's keys belong here: the macOS ⌘ keys, with Alt for ⌘, which a
///   shell then no longer sees as Meta.
/// - **Local** (`installLocal(_:on:prefix:phase:)`): an action group on one
///   widget and a `GtkShortcutController` with local scope, so the keys work
///   only while focus is inside that widget — the editor's Alt+S,
///   the commit box's Alt+Return — and never reach a terminal elsewhere.
///
/// In both scopes a shortcut resolves to its action by name, and GTK treats a
/// *disabled* action's shortcut as unhandled: the key carries on to the
/// focused widget. So `refresh()` after the model changes is what lets a key
/// fall through to the terminal while its command has nothing to do — the
/// tests check this for the local scope. The enabled state follows the model
/// only on the next main-loop turn, when the owner's coalesced render calls
/// `refresh()`, so a key queued ahead of that render is still consumed (the
/// run re-checks `isEnabled` and does nothing) — tolerable for a key pressed
/// within one turn of the change, and cheaper than refreshing the table on
/// every model mutation, streamed titles included.
///
/// Ownership: the table is attached to the application or widget it was
/// installed on (`Ownership`), one table per owner; installing again on the
/// same owner replaces the old table, though not actions it already added.
/// The commands' closures are owned by the actions' signal connections, so
/// capture controllers `[weak self]`.
///
/// Threading: main actor.
public final class ActionTable {
    /// `app` for the application, or the local group's prefix.
    public let prefix: String
    public let commands: [ActionCommand]
    /// The table's own reference to each action; the action map holds
    /// another.
    private let actions: [String: OpaquePointer]

    private init(prefix: String, commands: [ActionCommand], actions: [String: OpaquePointer]) {
        self.prefix = prefix
        self.commands = commands
        self.actions = actions
    }

    deinit {
        for action in actions.values { g_object_unref(UnsafeMutableRawPointer(action)) }
    }

    /// Installs `commands` as `app.<name>` actions with global accelerators.
    @discardableResult
    public static func install(
        _ commands: [ActionCommand], on application: UnsafeMutablePointer<GtkApplication>
    ) -> ActionTable {
        let map = terminal_g_action_map(application)
        let actions = makeActions(commands) { g_action_map_add_action(map, $0) }
        for command in commands {
            withCStringArray(command.accels) { accels in
                gtk_application_set_accels_for_action(application, "app.\(command.name)", accels)
            }
        }
        let table = ActionTable(prefix: "app", commands: commands, actions: actions)
        Ownership.attach(table, to: application)
        return table
    }

    /// Installs `commands` as `<prefix>.<name>` actions on `widget`, with a
    /// local-scope shortcut controller for their accelerators.
    ///
    /// `phase` decides who sees the key first. `GTK_PHASE_BUBBLE` (the
    /// default) lets the focused child handle it and runs the shortcut only
    /// if it declines. `GTK_PHASE_CAPTURE` runs the shortcut first — what a
    /// key the child would otherwise consume needs, such as Alt+Return in a
    /// `GtkTextView`, which inserts a newline.
    @discardableResult
    public static func installLocal(
        _ commands: [ActionCommand], on widget: UnsafeMutablePointer<GtkWidget>, prefix: String,
        phase: GtkPropagationPhase = GTK_PHASE_BUBBLE
    ) -> ActionTable {
        let group = g_simple_action_group_new()!
        let map = terminal_g_action_map(UnsafeMutableRawPointer(group))
        let actions = makeActions(commands) { g_action_map_add_action(map, $0) }
        gtk_widget_insert_action_group(widget, prefix, terminal_g_action_group(UnsafeMutableRawPointer(group)))
        g_object_unref(UnsafeMutableRawPointer(group))

        let controller = gtk_shortcut_controller_new()!
        let shortcuts = terminal_gtk_shortcut_controller(UnsafeMutableRawPointer(controller))
        gtk_shortcut_controller_set_scope(shortcuts, GTK_SHORTCUT_SCOPE_LOCAL)
        gtk_event_controller_set_propagation_phase(controller, phase)
        for command in commands {
            for accel in command.accels {
                // An accelerator that does not parse is skipped here;
                // `problems(in:)` is where a test reports it.
                guard let trigger = gtk_shortcut_trigger_parse_string(accel) else { continue }
                // `gtk_shortcut_new` and `add_shortcut` take over the
                // references they are given.
                let shortcut = gtk_shortcut_new(trigger, gtk_named_action_new("\(prefix).\(command.name)"))
                gtk_shortcut_controller_add_shortcut(shortcuts, shortcut)
            }
        }
        gtk_widget_add_controller(widget, controller)

        let table = ActionTable(prefix: prefix, commands: commands, actions: actions)
        Ownership.attach(table, to: widget)
        return table
    }

    /// Re-reads every command's `isEnabled` into its action. Call after the
    /// model changes — from an `observe` render, say — so menus grey out and
    /// shortcuts of idle commands pass their keys on.
    public func refresh() {
        for command in commands {
            guard let action = actions[command.name] else { continue }
            g_simple_action_set_enabled(action, command.isEnabled() ? 1 : 0)
        }
    }

    /// The action's enabled state as of the last `refresh()`.
    public func isEnabled(_ name: String) -> Bool {
        guard let action = actions[name] else { return false }
        return g_action_get_enabled(terminal_g_action(UnsafeMutableRawPointer(action))) != 0
    }

    /// Runs the command named `name` if it is enabled now, for the palette
    /// and the automation, which reach commands by name rather than by key.
    /// Returns whether it ran.
    @discardableResult
    public func activate(_ name: String) -> Bool {
        guard let command = commands.first(where: { $0.name == name }), command.isEnabled() else { return false }
        command.run()
        return true
    }

    /// Takes every `GtkShortcutController` with `scope` off `widget`, and
    /// returns how many there were.
    ///
    /// For widgets that bring shortcuts of their own which the app's table
    /// has to win against. `AdwTabView` 1.1 installs a managed-scope
    /// controller binding Ctrl+Tab, Ctrl+PageUp/PageDown, Ctrl+Home/End and
    /// Alt+0–9, with no API to turn it off until 1.2's
    /// `adw_tab_view_set_shortcuts`; removing the controller is the probe-
    /// checked way. Class-level bindings (`gtk_widget_class_add_binding`)
    /// are not controllers on the widget and are not touched.
    @discardableResult
    public static func removeShortcutControllers(
        from widget: UnsafeMutablePointer<GtkWidget>, scope: GtkShortcutScope = GTK_SHORTCUT_SCOPE_MANAGED
    ) -> Int {
        // Collected first: removing while walking the live list model would
        // shift the positions under the walk.
        var matching: [OpaquePointer] = []
        let controllers = gtk_widget_observe_controllers(widget)!
        for index in 0..<g_list_model_get_n_items(controllers) {
            guard let item = g_list_model_get_item(controllers, index) else { continue }
            if terminal_object_is_a(item, gtk_shortcut_controller_get_type()) != 0,
               gtk_shortcut_controller_get_scope(terminal_gtk_shortcut_controller(item)) == scope {
                matching.append(OpaquePointer(item))
            } else {
                g_object_unref(item)
            }
        }
        g_object_unref(UnsafeMutableRawPointer(controllers))
        for controller in matching {
            gtk_widget_remove_controller(widget, controller)
            g_object_unref(UnsafeMutableRawPointer(controller))
        }
        return matching.count
    }

    /// `prefix.name`, as menus and `gtk_widget_activate_action` want it.
    public func detailedName(_ name: String) -> String {
        "\(prefix).\(name)"
    }

    private static func makeActions(
        _ commands: [ActionCommand], add: (OpaquePointer?) -> Void
    ) -> [String: OpaquePointer] {
        var actions: [String: OpaquePointer] = [:]
        for command in commands {
            let action = g_simple_action_new(command.name, nil)!
            let run = command.run
            let isEnabled = command.isEnabled
            // Checked again here: the state set by the last `refresh` can be
            // stale by the time a key arrives.
            GObjectSignal.onActionActivate(UnsafeMutableRawPointer(action)) { _ in
                if isEnabled() { run() }
            }
            g_simple_action_set_enabled(action, isEnabled() ? 1 : 0)
            add(terminal_g_action(UnsafeMutableRawPointer(action)))
            actions[command.name] = action
        }
        return actions
    }
}

// MARK: - Checking a table

extension ActionTable {
    /// Something wrong with a command table that GTK would not report.
    public enum Problem: Equatable, CustomStringConvertible {
        /// `gtk_accelerator_parse` rejects the accelerator.
        case unparsable(accel: String, command: String)
        /// Two or more commands, or one command twice, claim the same key.
        case duplicateTrigger(accel: String, commands: [String])
        case duplicateName(String)

        public var description: String {
            switch self {
            case let .unparsable(accel, command): "\(command): cannot parse \(accel)"
            case let .duplicateTrigger(accel, commands):
                "\(accel) is bound to \(commands.joined(separator: ", "))"
            case let .duplicateName(name): "\(name) is declared twice"
            }
        }
    }

    /// Unparsable accelerators, keys claimed twice and names declared twice
    /// in one scope — for a unit test over the app's whole table. Keys are
    /// compared as GTK matches them, so `<Control>T` and `<Primary>t`
    /// collide. Needs no display.
    public static func problems(in commands: [ActionCommand]) -> [Problem] {
        var problems: [Problem] = []
        var seenNames: Set<String> = []
        var claims: [String: (accel: String, commands: [String])] = [:]
        var order: [String] = []

        for command in commands {
            if !seenNames.insert(command.name).inserted { problems.append(.duplicateName(command.name)) }
            for accel in command.accels {
                guard let key = triggerKey(accel) else {
                    problems.append(.unparsable(accel: accel, command: command.name))
                    continue
                }
                if claims[key] == nil { order.append(key) }
                claims[key, default: (accel, [])].commands.append(command.name)
            }
        }
        for key in order {
            guard let claim = claims[key], claim.commands.count > 1 else { continue }
            problems.append(.duplicateTrigger(accel: claim.accel, commands: claim.commands))
        }
        return problems
    }

    /// The accelerator as a user reads it — `Shift+Alt+N` — for the palette
    /// and menus; nil when it does not parse.
    public static func label(forAccel accel: String) -> String? {
        var keyval: guint = 0
        var modifiers = GdkModifierType(rawValue: 0)
        guard gtk_accelerator_parse(accel, &keyval, &modifiers) != 0, keyval != 0,
              let label = gtk_accelerator_get_label(keyval, modifiers)
        else { return nil }
        defer { g_free(label) }
        return String(cString: label)
    }

    /// What GTK matches on: the lowercased keyval and the modifiers that
    /// count for accelerators.
    private static func triggerKey(_ accel: String) -> String? {
        var keyval: guint = 0
        var modifiers = GdkModifierType(rawValue: 0)
        guard gtk_accelerator_parse(accel, &keyval, &modifiers) != 0, keyval != 0 else { return nil }
        let mask = gtk_accelerator_get_default_mod_mask().rawValue
        return "\(gdk_keyval_to_lower(keyval)):\(modifiers.rawValue & mask)"
    }
}
