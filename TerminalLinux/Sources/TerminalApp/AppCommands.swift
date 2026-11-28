//
//  AppCommands.swift
//  TerminalLinux
//
//  The menus of terminal/TerminalApp.swift (`TerminalCommands`) at c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import WorkspaceModel

/// The command table as GTK sees it: application actions with their keys,
/// and the primary menu built from the same entries, so a label or a key can
/// never differ between the two.
package enum AppCommands {
    /// Every app-scope command as `app.<name>` with its accelerators. The
    /// other scopes are not application keys: copy and paste are the pane's,
    /// the find bar's and the editor's are local to their widgets — as
    /// application accelerators they would run before the terminal saw
    /// Return or Escape.
    ///
    /// Hook commands are installed before their package sets the hook: their
    /// keys are reserved, and disabled until then, which lets the key
    /// through to the terminal meanwhile.
    static func actionCommands(for shell: AppShell) -> [ActionCommand] {
        tableActions(for: shell) + menuOnly.map { entry in
            ActionCommand(
                name: entry.name,
                isEnabled: { [weak shell] in shell.map { entry.command(in: $0.workspace) != nil } ?? false },
                run: { [weak shell] in shell.map { entry.command(in: $0.workspace)?.run(in: $0.workspace) } }
            )
        }
    }

    private static func tableActions(for shell: AppShell) -> [ActionCommand] {
        Command.commands(in: .app).map { command in
            if command.id == .closePane {
                // With no project open, macOS's ⌘W closes the window and the
                // app stays running, with a window a Dock click brings back.
                // Here it closes the front window too while others are open
                // (`AppShell.close`). The last window's closing is quitting —
                // the quit path, with its unsaved prompts and save — since an
                // app left running without a window would be out of reach:
                // nothing shows it, and the next launch would hand its
                // directories to the hidden instance. Either way the command
                // stays enabled for it. Otherwise it is as the model says,
                // which disables it over unsaved content nobody is there to
                // confirm closing.
                return ActionCommand(
                    name: command.name, accels: command.accelerators,
                    isEnabled: { [weak shell] in
                        shell.map { $0.workspace.projects.isEmpty || command.isEnabled(in: $0.workspace) } ?? false
                    },
                    run: { [weak shell] in shell?.closePane() }
                )
            }
            return ActionCommand(
                name: command.name, accels: command.accelerators,
                isEnabled: { [weak shell] in shell.map { command.isEnabled(in: $0.workspace) } ?? false },
                run: { [weak shell] in shell.map { command.run(in: $0.workspace) } }
            )
        }
    }

    // MARK: - Menu-only actions

    /// A menu entry for commands whose keys are local to a widget — the
    /// terminal find bar's Return, the editor's Ctrl+S and F3 — and so have
    /// no application action a menu item could name. Its action, installed
    /// without a key so no key is taken from a terminal, runs whichever of
    /// `commands` can run now: the focused terminal's find bar, or the
    /// focused editor's — what macOS's Find menu does through
    /// `performFindAction` on the focused pane.
    struct MenuOnlyEntry {
        /// The action's name, `app.<name>`; not a command-table name, so it
        /// can never collide with one.
        let name: String
        let commands: [CommandID]

        /// The first of `commands` enabled in `workspace`, nil when none is.
        func command(in workspace: Workspace) -> Command? {
            commands.lazy.compactMap(Command.named).first { $0.isEnabled(in: workspace) }
        }

        /// The title the commands share, under its macOS key.
        var title: String {
            commands.first.flatMap(Command.named).map(AppCommands.title(of:)) ?? name
        }
    }

    static let findAndReplace = MenuOnlyEntry(name: "menu-find-replace", commands: [.editorFindAndReplace])
    static let findNext = MenuOnlyEntry(name: "menu-find-next", commands: [.findBarNext, .editorFindNext])
    static let findPrevious = MenuOnlyEntry(
        name: "menu-find-previous", commands: [.findBarPrevious, .editorFindPrevious]
    )
    static let save = MenuOnlyEntry(name: "menu-save", commands: [.save])
    static let menuOnly = [findAndReplace, findNext, findPrevious, save]

    // MARK: - The primary menu

    /// The primary menu: the items of macOS's menus that do something on
    /// Linux, grouped as there — File and Edit at the top, then the Tabs,
    /// Projects and Agents menus, View, and the app menu's Settings and Quit
    /// last, as GNOME apps end theirs. GTK shows each item's key from the
    /// application's accelerators, and greys the item with its action; a
    /// menu-only entry shows no key, since its keys work only where focus is.
    ///
    /// Built each time the menu opens (`installPrimaryMenu`): the Projects
    /// and Tabs submenus end with the first nine projects and tabs by name,
    /// as macOS's do. Each is bound to the tab or project it names, by ID
    /// (`selectTabEntry`, `selectProjectEntry`), not to its numbered
    /// command: the menu stays open while a shell exits and its tab closes,
    /// and "B" must not then select whatever is second by then. GTK shows
    /// an action's key only beside an entry without a target, so each one's
    /// Alt+N or Ctrl+Alt+N is drawn from `shownAccelerators(for:)`; the keys
    /// themselves stay on the numbered commands.
    ///
    /// Each window's menu button builds its own, from its own workspace: the
    /// projects and tabs listed are that window's, and the window whose
    /// button opened the menu is the active one, which the actions run on.
    ///
    /// Left out of macOS's menus: Check for Updates (no updater on Linux) and
    /// Use Selection for Find, which Find… replaces by starting from the
    /// selection. The Browser menu is a submenu beside Find.
    package static func primaryMenu(for workspace: Workspace?) -> [MenuItem] {
        func items(_ ids: [CommandID]) -> [MenuItem] { ids.compactMap(item) }
        func section(_ items: [MenuItem]) -> [MenuItem] { items.isEmpty ? [] : [.section(items)] }
        let directions: [PaneFocusDirection] = [.up, .down, .left, .right]
        let projects = workspace?.projects ?? []
        let tabs = workspace?.selectedProject?.tabs ?? []
        // Built a submenu at a time, each typed: Swift 6.2 cannot type-check
        // the whole menu as one literal in reasonable time.
        let resize: MenuItem = .submenu(AppText.resizePane, directions.compactMap { direction in
            Command.named(.resizePane(direction)).map {
                .action(AppText.direction(direction), "app.\($0.name)")
            }
        })
        let tabItems: [MenuItem] = tabs.prefix(9).enumerated().map { index, tab in
            .action(
                // Shown, never raw, as in the strip: a program picks its
                // terminal's title.
                tab.shownTitle ?? AppText.tabNumber(index + 1), "app.\(selectTabEntry)",
                target: tab.id.uuidString
            )
        }
        let tabsMenu: MenuItem = .submenu(AppText.tabsMenu, [
            .section(items([.splitLeft, .splitUp])),
            .section(items(directions.map(CommandID.focusPane) + [.focusPreviousPane, .focusNextPane])),
            .section(items([.togglePaneZoom, .equalizePanes]) + [resize]),
            .section(items([.nextTab, .previousTab])),
        ] + section(tabItems))
        let projectItems: [MenuItem] = projects.prefix(9).map { project in
            .action(project.shownName, "app.\(selectProjectEntry)", target: project.id.uuidString)
        }
        let projectsMenu: MenuItem = .submenu(
            AppText.projectsMenu, [.section(items([.nextProject, .previousProject]))] + section(projectItems)
        )
        let findEntries: [MenuItem] = [findAndReplace, findNext, findPrevious].map(item)
        let findMenu: MenuItem = .submenu(AppText.findMenu, items([.find]) + findEntries)
        let browserMenu: MenuItem = .submenu(AppText.browserMenu, [
            .section(items([.focusAddressBar, .reloadPage, .stopLoading])),
            .section(items([.openInDefaultBrowser])),
        ])
        return [
            .section(items([.newProject, .newSession, .newBrowserTab, .newWindow, .commandPalette])),
            .section(items([.splitRight, .splitDown]) + [tabsMenu, projectsMenu] + items([.nextAgentNeedingAttention])),
            .section([findMenu, browserMenu] + items([.clearTerminal])),
            .section(items([.toggleLeftSidebar, .toggleRightSidebar])),
            .section(items([.toggleFilesPanel, .toggleGitPanel, .toggleComparePanel, .toggleInfoPanel])),
            .section(items([.zoomIn, .zoomOut, .zoomReset])),
            .section([item(save)] + items([.closePane])),
            .section(items([.settings, .quit])),
        ]
    }

    /// The key beside each named tab and project of `primaryMenu(for:)`:
    /// the numbered command's for the same place — Alt+2 beside the second
    /// tab, Ctrl+Alt+2 beside the second project — which the entries do not
    /// run but which selects what they name while the menu is as built.
    static func shownAccelerators(for workspace: Workspace?) -> [MenuItem.Entry: String] {
        func numbered(_ targets: [String], _ action: String, _ command: (Int) -> CommandID) -> [(MenuItem.Entry, String)] {
            targets.prefix(9).enumerated().compactMap { index, target in
                Command.named(command(index + 1))?.accelerators.first.map {
                    (MenuItem.Entry("app.\(action)", target: target), $0)
                }
            }
        }
        let tabs = numbered(
            (workspace?.selectedProject?.tabs ?? []).map(\.id.uuidString), selectTabEntry, CommandID.selectTab
        )
        let projects = numbered(
            (workspace?.projects ?? []).map(\.id.uuidString), selectProjectEntry, CommandID.selectProject
        )
        return Dictionary(tabs + projects, uniquingKeysWith: { first, _ in first })
    }

    /// The action of a menu entry naming one tab, with the tab's ID as its
    /// target: selects that tab and its project, in whichever window holds
    /// them, or does nothing once it has closed (`AppShell`).
    static let selectTabEntry = "menu-select-tab"
    /// The same for a project.
    static let selectProjectEntry = "menu-select-project"

    /// The menu entry for `id`, or nil for a command that is not app-scoped.
    private static func item(_ id: CommandID) -> MenuItem? {
        guard let command = Command.named(id), command.scope == .app else { return nil }
        return .action(title(of: command), "app.\(command.name)")
    }

    private static func item(_ entry: MenuOnlyEntry) -> MenuItem {
        .action(entry.title, "app.\(entry.name)")
    }

    /// Gives `button` the primary menu, built afresh each time it opens so
    /// the named projects and tabs are the current ones. GTK calls the
    /// function before every popup (`gtk_menu_button_set_create_popup_func`),
    /// and the new model replaces the last popover; building it is a few
    /// dozen `GMenuItem`s, and costs nothing while the menu stays closed —
    /// rebuilding on every model change would run at every streamed title.
    ///
    /// The menu closes when the tabs or projects it numbers change while it
    /// is open — a shell exiting closes its tab, an automation request
    /// opens a project: each numbered entry shows the key of the place it
    /// was built at, Alt+2 beside the second tab, and the key then selects
    /// whatever is second now. Reopened, it lists them as they are.
    static func installPrimaryMenu(on button: UnsafeMutablePointer<GtkWidget>, workspace: Workspace) {
        let rebuild = PrimaryMenuRebuild { [weak workspace] menuButton in
            let menu = Menus.make(primaryMenu(for: workspace), shownAccelerators: shownAccelerators(for: workspace))
            gtk_menu_button_set_menu_model(menuButton, terminal_g_menu_model(UnsafeMutableRawPointer(menu)))
            g_object_unref(UnsafeMutableRawPointer(menu))
            return NumberedEntries(workspace)
        }
        gtk_menu_button_set_create_popup_func(
            terminal_gtk_menu_button(button), primaryMenuRebuildThunk,
            Unmanaged.passRetained(rebuild).toOpaque(), primaryMenuRebuildRelease
        )
        // Owned by the button, as the function above is, so it ends with it.
        workspace.observe(owner: button) { [weak workspace] in
            let menuButton = terminal_gtk_menu_button(button)
            guard let built = rebuild.built, let popover = gtk_menu_button_get_popover(menuButton),
                  gtk_widget_get_visible(terminal_gtk_widget(UnsafeMutableRawPointer(popover))) != 0,
                  NumberedEntries(workspace) != built
            else { return }
            gtk_menu_button_popdown(menuButton)
        }
    }

    /// What the primary menu numbers: the first nine tabs of the selected
    /// project and the first nine projects, in order — the entries whose
    /// shown keys are positional (`shownAccelerators(for:)`).
    struct NumberedEntries: Equatable {
        let tabs: [UUID]
        let projects: [UUID]

        init(_ workspace: Workspace?) {
            tabs = (workspace?.selectedProject?.tabs ?? []).prefix(9).map(\.id)
            projects = (workspace?.projects ?? []).prefix(9).map(\.id)
        }
    }

    /// The command's title in the user's language, under its macOS key.
    static func title(of command: Command) -> String {
        AppText.lookup(command.titleKey)
    }
}

/// What the menu button's create-popup function runs, and what the menu it
/// last built numbers; the button owns it through the destroy notify.
private final class PrimaryMenuRebuild {
    let run: @MainActor (OpaquePointer) -> AppCommands.NumberedEntries
    private(set) var built: AppCommands.NumberedEntries?

    init(_ run: @escaping @MainActor (OpaquePointer) -> AppCommands.NumberedEntries) {
        self.run = run
    }

    func rebuild(_ button: OpaquePointer) {
        built = run(button)
    }
}

/// `GtkMenuButtonCreatePopupFunc`, on the main loop.
private nonisolated func primaryMenuRebuildThunk(_ button: OpaquePointer?, _ data: gpointer?) {
    guard let button, let data else { return }
    MainActor.assumeIsolated {
        Unmanaged<PrimaryMenuRebuild>.fromOpaque(data).takeUnretainedValue().rebuild(button)
    }
}

/// The create-popup function's `GDestroyNotify`: the button is going, or
/// has a new function.
private nonisolated func primaryMenuRebuildRelease(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<PrimaryMenuRebuild>.fromOpaque(data).release()
}
