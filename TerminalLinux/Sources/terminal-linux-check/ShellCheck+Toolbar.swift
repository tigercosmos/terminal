//
//  ShellCheck+Toolbar.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellPanels
import ShellSettings
import ShellToolbar
import TerminalCore
import WorkspaceModel

extension ShellCheck {
    var toolbarRepository: String { "\(root)/work/toolbar-repo" }
    var toolbarPlain: String { "\(root)/work/toolbar-plain" }

    /// A repository of its own on `main`, with `feature-one` and
    /// `feature-two` beside it, and a plain directory outside any.
    func makeToolbarRepository() throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: toolbarRepository, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: toolbarPlain, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: "\(root)/work/no-hooks", withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: toolbarRepository)
        for (key, value) in [
            ("user.name", "Shell Check"), ("user.email", "shell-check@example.invalid"),
            ("commit.gpgsign", "false"), ("core.hooksPath", "\(root)/work/no-hooks"),
        ] {
            try git(["config", key, value], in: toolbarRepository)
        }
        try Data("one\ntwo\nthree\n".utf8).write(to: URL(fileURLWithPath: "\(toolbarRepository)/a.txt"))
        try git(["add", "-A"], in: toolbarRepository)
        try git(["commit", "-q", "-m", "initial"], in: toolbarRepository)
        try git(["branch", "feature-one"], in: toolbarRepository)
        try git(["branch", "feature-two"], in: toolbarRepository)
    }

    /// The repository toolbar through the real window, in a project of its
    /// own, leaving the setting at Hide and the first project selected.
    func repositoryToolbar() async throws {
        let home = try unwrap(workspace.selectedProject, "the first project")
        let shell = try unwrap(shell, "the shell")
        var project: Project?
        do {
            try await repositoryToolbar(opening: &project)
        } catch {
            shell.settings.toolbarVisibility = .hide
            SettingsWindow.current?.close()
            project.map(workspace.close)
            workspace.select(projectID: home.id)
            throw error
        }
        shell.settings.toolbarVisibility = .hide
        project.map(workspace.close)
        workspace.select(projectID: home.id)
        try await until("project one") { [self] in workspace.selectedProject === home }
        let homeTab = try unwrap(home.selectedTab, "project one's tab")
        try await untilGTKFocus(on: homeTab)
        // The last click was on the bar, which sends the zoom keys to the
        // interface; the steps after expect them at the terminal, where a
        // click in it puts them back.
        if let pane = homeTab.focusedPane, let surface = surface(session(in: pane)) {
            try await click(surface.pane.drawingArea)
        }
        expect(!window.lastClickWasInInterface, "back in project one, clicked into its terminal")
    }

    private func repositoryToolbar(opening opened: inout Project?) async throws {
        try makeToolbarRepository()
        let shell = try unwrap(shell, "the shell")
        let toolbar = try unwrap(shell.toolbar, "the toolbar")
        let input = try unwrap(input, "the injector")
        let bar = toolbar.widget
        func shown() -> Bool { gtk_widget_get_mapped(bar) != 0 }

        expect(shell.settings.toolbarVisibility == .hide && !shown(), "the Toolbar setting starts at Hide, as on macOS, and no bar shows")
        let project = workspace.newProject()
        opened = project
        let tab = try unwrap(project.selectedTab, "the toolbar project's tab")
        let session = try unwrap(project.selectedSession, "its terminal")
        try await untilGTKFocus(on: tab)
        try await untilPrompt(session)
        // The bar has to stay current with no panel open.
        workspace.isRightPanelVisible = false
        try await run("cd \(toolbarRepository) && echo IN-TOOLBAR-REPO", in: session, expecting: "IN-TOOLBAR-REPO")
        try await until("the shell to report the repository") { [self] in session.workingDirectory == toolbarRepository }

        shell.settings.toolbarVisibility = .auto
        try await until("the bar with the branch and Clean", timeout: 8) { [self] in
            shown() && label("main", in: bar) != nil && label("Clean", in: bar) != nil
        }
        expect(true, "Auto: in a repository the bar shows under the panes with the branch, main, and Clean")
        try await placeAndFocusWindow()
        let paneArea = window.tabs.widget
        expect(
            Self.bottom(of: paneArea, in: window.widget) <= Self.top(of: bar, in: window.widget) + 1,
            "under the panes, which give it the room"
        )

        try await run("printf 'four\\nfive\\n' >> a.txt && echo APPENDED", in: session, expecting: "APPENDED")
        try await until("the line counts", timeout: 8) { [self] in
            label("+2", in: bar) != nil && label("−0", in: bar) != nil && label("Clean", in: bar) == nil
        }
        expect(!workspace.isRightPanelVisible, "with the Git panel closed, a command that changes a file updates the bar to +2 −0")
        expect(
            window.panelHost.isPolling,
            "and the panels' timer keeps where the bar looks current with the sidebar closed, as for a panel on screen"
        )
        try await shoot("toolbar-counts")

        // A click on the bar's empty space leaves the keyboard in the terminal.
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: tab)
        let emptyX = Double(gtk_widget_get_width(bar)) - 40
        let emptyY = Double(gtk_widget_get_height(bar)) / 2
        let empty = try unwrap(rootPoint(of: bar, x: emptyX, y: emptyY), "a point on the bar")
        input.move(toRootX: empty.x, y: empty.y)
        await settle(0.08)
        input.button(1, down: true)
        input.button(1, down: false)
        await settle(0.3)
        try await untilGTKFocus(on: tab)
        expect(true, "a click on the bar's empty space leaves the keyboard in the terminal")

        // The switcher: a click opens it with the keyboard in its field,
        // typing filters, Return switches, the keyboard goes back.
        try await openSwitcher(on: bar, from: "main")
        input.type("two")
        try await until("the list to narrow") { [self] in
            label("feature-two", in: bar) != nil && label("feature-one", in: bar) == nil && label("base", in: bar) == nil
        }
        expect(true, "typing filters the branches")
        try await shoot("toolbar-switcher", focus: false)
        input.tap(Keysym.returnKey)
        try await until("the switch", timeout: 8) { [self] in
            toolbar.model.branch == "feature-two" && !toolbar.model.isBusy && label("feature-two", in: bar) != nil
        }
        expect(
            (try? git(["rev-parse", "--abbrev-ref", "HEAD"], in: toolbarRepository))?
                .trimmingCharacters(in: .whitespacesAndNewlines) == "feature-two",
            "Return switches to the only match, feature-two, in the repository itself"
        )
        try await untilGTKFocus(on: tab)
        expect(true, "and the keyboard is back in the terminal")

        // From the keyboard alone: Down into the list past the current
        // branch, Return on a row.
        try await openSwitcher(on: bar, from: "feature-two")
        input.tap(Keysym.down)
        try await until("a row to take the keyboard") { [self] in
            focusedWidget().map { terminal_object_is_a(UnsafeMutableRawPointer($0), gtk_list_box_row_get_type()) != 0 } ?? false
        }
        input.tap(Keysym.returnKey)
        try await until("the second switch", timeout: 8) { [self] in
            toolbar.model.branch == "feature-one" && !toolbar.model.isBusy
        }
        try await untilGTKFocus(on: tab)
        expect(true, "Down moves from the field into the list, past the current branch; Return there switches to feature-one")
        try await openSwitcher(on: bar, from: "feature-one")
        input.tap(Keysym.escape)
        try await until("the switcher to close") { [self] in searchEntry(in: bar).map { gtk_widget_get_mapped($0) == 0 } ?? true }
        try await untilGTKFocus(on: tab)
        expect(toolbar.model.branch == "feature-one", "Escape closes it, switching nothing, and the terminal has the keyboard")

        // The context menu's Hide, and Settings bringing the bar back.
        let menuPoint = try unwrap(rootPoint(of: bar, x: emptyX, y: emptyY), "a point on the bar")
        input.move(toRootX: menuPoint.x, y: menuPoint.y)
        await settle(0.08)
        input.button(3, down: true)
        input.button(3, down: false)
        try await until("the context menu") { [self] in hideItem(in: bar) != nil }
        try await click(try unwrap(hideItem(in: bar), "the menu's Hide"))
        try await until("the bar to hide") { !shown() && shell.settings.toolbarVisibility == .hide }
        try await untilGTKFocus(on: tab)
        expect(true, "a right-click on the bar offers Hide, which hides it and sets Toolbar to Hide; the terminal keeps the keyboard")
        try await until("the timer to stop", timeout: 6) { [self] in
            !window.panelHost.isPolling
        }
        expect(true, "Hidden, with no panel open, nothing is polled for it")

        activate("settings")
        try await until("the settings window") { SettingsWindow.current.map { gtk_widget_get_visible($0.window) != 0 } ?? false }
        let settingsWindow = try unwrap(SettingsWindow.current, "the settings window")
        if let xid = xid(of: terminal_gtk_window(settingsWindow.window)) {
            input.moveWindow(xid, toX: Int(gtk_widget_get_width(window.widget)) + 20, y: 0)
        }
        let row = try unwrap(toolbarRow(in: settingsWindow.window), "the Toolbar row")
        expect(
            adw_combo_row_get_selected(terminal_gtk_adw_combo_row(row)) == 2,
            "Settings → Appearance has the Toolbar picker, on Hide"
        )
        adw_combo_row_set_selected(terminal_gtk_adw_combo_row(row), 0)
        try await until("the bar back") { shell.settings.toolbarVisibility == .auto && shown() }
        // The window redraws its rows on the next turn after the change.
        try await until("the row to say what Auto does") {
            adw_action_row_get_subtitle(terminal_gtk_adw_action_row(row)).map { String(cString: $0) }
                == "Shows the toolbar only in Git repositories"
        }
        expect(true, "choosing Auto there brings the bar back, and the row says what Auto does")
        try await shoot("toolbar-settings")
        settingsWindow.close()
        try await until("the settings window to close") { SettingsWindow.current == nil }
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: tab)

        // A pane outside any repository.
        try await run("cd \(toolbarPlain) && echo IN-TOOLBAR-PLAIN", in: session, expecting: "IN-TOOLBAR-PLAIN")
        try await until("the bar to go", timeout: 8) { !shown() }
        expect(!toolbar.model.isRepo, "Auto: a pane outside any repository shows no bar")
        shell.settings.toolbarVisibility = .always
        try await until("Always Show's bar") { [self] in shown() && label("No Git Repository", in: bar) != nil }
        expect(label("main", in: bar) == nil, "Always Show: outside a repository it says No Git Repository")
        try await shoot("toolbar-no-repository")
        try await click(try unwrap(label("No Git Repository", in: bar), "No Git Repository"))
        try await until("the Git panel") { [self] in workspace.isRightPanelVisible && workspace.rightPanel == .git }
        expect(true, "which opens the Git panel")
        workspace.isRightPanelVisible = false
    }

    // MARK: - Support

    /// Clicks the branch button reading `branch` and waits for the
    /// switcher's field to have the keyboard.
    private func openSwitcher(on bar: UnsafeMutablePointer<GtkWidget>, from branch: String) async throws {
        try await placeAndFocusWindow()
        // The pointer comes to the button from the panes, as a hand on a
        // mouse does. Left resting on the button while the previous
        // switcher closed from the keyboard, the next click is, about every
        // other time, delivered to the hidden switcher instead (it reaches
        // the popover's capture handlers, not the window's) until the pointer
        // moves: GTK 4.6, not the missing window manager. Unfixed; see
        // fix-focus's report for what was tried.
        if let input, let away = rootPoint(of: window.tabs.widget, x: 100, y: 100) {
            input.move(toRootX: away.x, y: away.y)
            await settle(0.2)
        }
        // The bar names a branch just switched to on its next render.
        try await until("the branch button to read \(branch)") { [self] in label(branch, in: bar) != nil }
        try await click(try unwrap(label(branch, in: bar), "the branch button"))
        do {
            try await until("the switcher with the keyboard in its field") { [self] in
                guard let search = searchEntry(in: bar), gtk_widget_get_mapped(search) != 0,
                      let focus = focusedWidget() else { return false }
                return focus == search || gtk_widget_is_ancestor(focus, search) != 0
            }
        } catch {
            let focus = focusedWidget().map { String(cString: terminal_object_type_name(UnsafeMutableRawPointer($0))) } ?? "nothing"
            let mapped = searchEntry(in: bar).map { gtk_widget_get_mapped($0) != 0 } ?? false
            let button = descendants(of: bar, type: gtk_menu_button_get_type()).first
            let toggle = button.flatMap { gtk_widget_get_first_child($0) }
            let state = "button sensitive \(button.map { gtk_widget_is_sensitive($0) != 0 } ?? false), "
                + "toggle active \(toggle.map { gtk_toggle_button_get_active(terminal_gtk_toggle_button($0)) != 0 } ?? false), "
                + "popover visible \(searchEntry(in: bar).flatMap { gtk_widget_get_ancestor($0, gtk_popover_get_type()) }.map { gtk_widget_get_visible($0) != 0 } ?? false)"
            throw CheckFailure("\(error); the field is mapped: \(mapped), the focus is on \(focus); \(state)")
        }
        let entry = try unwrap(searchEntry(in: bar), "the field")
        let popover = try unwrap(gtk_widget_get_ancestor(entry, gtk_popover_get_type()), "the switcher")
        let rows = descendants(of: popover, type: gtk_list_box_row_get_type())
        let first = rows.first.map { widgetLabels(in: $0) } ?? []
        expect(first.contains(branch), "a click on the branch opens the switcher, the keyboard in its field, \(branch) first")
    }

    private func searchEntry(in bar: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: bar, type: gtk_search_entry_get_type()).first
    }

    /// The context menu's Hide, while the menu is open.
    private func hideItem(in bar: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: bar, type: gtk_popover_menu_get_type()).lazy
            .filter { gtk_widget_get_mapped($0) != 0 }
            .compactMap { [self] in label("Hide", in: $0) }.first
    }

    private func toolbarRow(in settings: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: settings, type: adw_combo_row_get_type()).first { row in
            adw_preferences_row_get_title(terminal_gtk_adw_preferences_row(row)).map { String(cString: $0) } == "Toolbar"
        }
    }

    /// Where a point in `widget`'s coordinates is on the nested server's
    /// root window.
    func rootPoint(of widget: UnsafeMutablePointer<GtkWidget>, x: Double, y: Double) -> (x: Int, y: Int)? {
        guard let native = gtk_widget_get_native(widget), let input else { return nil }
        let nativeWidget = terminal_gtk_widget(UnsafeMutableRawPointer(native))!
        var nativeX = 0.0
        var nativeY = 0.0
        guard gtk_widget_translate_coordinates(widget, nativeWidget, x, y, &nativeX, &nativeY) != 0 else { return nil }
        var dx = 0.0
        var dy = 0.0
        gtk_native_get_surface_transform(native, &dx, &dy)
        guard let surface = gtk_native_get_surface(native), terminal_gdk_surface_is_x11(surface) != 0 else { return nil }
        let origin = input.rootPosition(of: gdk_x11_surface_get_xid(surface))
        return (origin.x + Int(nativeX + dx), origin.y + Int(nativeY + dy))
    }

    static func top(of widget: UnsafeMutablePointer<GtkWidget>, in root: UnsafeMutablePointer<GtkWidget>) -> Double {
        var x = 0.0
        var y = 0.0
        _ = gtk_widget_translate_coordinates(widget, root, 0, 0, &x, &y)
        return y
    }

    static func bottom(of widget: UnsafeMutablePointer<GtkWidget>, in root: UnsafeMutablePointer<GtkWidget>) -> Double {
        top(of: widget, in: root) + Double(gtk_widget_get_height(widget))
    }
}
