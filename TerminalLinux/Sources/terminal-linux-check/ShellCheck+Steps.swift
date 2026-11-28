//
//  ShellCheck+Steps.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellSessions
import ShellSettings
import TerminalApp
import TerminalCore
import TerminalPane
import WorkspaceModel

extension ShellCheck {
    // MARK: - First launch

    func firstLaunch() async throws {
        let shell = makeShell()
        let outcome = shell.start(openingDirectories: [])
        expect(outcome == .noSavedSession, "a first launch finds no saved session")
        expect(
            workspace.projects.count == 1 && workspace.projects.first?.tabs.count == 1,
            "and opens one project with one terminal"
        )
        shell.present()
        try await until("the window to map") { [self] in gtk_widget_get_mapped(window.widget) != 0 }
        try await placeAndFocusWindow()

        let session = workspace.selectedSession
        try await untilPrompt(session, "the first shell's prompt")
        try await run("echo FIRST-$((6*7))", in: session, expecting: "FIRST-42")
        expect(true, "a command sent through the surface is answered on the terminal's screen")
        try await until("the shell to report its directory") { session?.workingDirectory == AppPaths.home() }
        expect(true, "the first terminal starts in the home directory, as on macOS")
        try await until("the pane to take keyboard focus") { [self] in
            surface(session).map { gtk_widget_has_focus($0.pane.drawingArea) != 0 } ?? false
        }
        expect(true, "the first terminal has the keyboard")
        // Real keys, through the X server, as a user types them: the shell
        // echoes each one, and runs the line at Return.
        let input = try unwrap(input, "the injector")
        input.type("echo TYPED-$((5*5))")
        try await until("the typed keys to be echoed") { [self] in text(session).contains("echo TYPED-$((5*5))") }
        input.tap(Keysym.returnKey)
        try await until("the typed command's answer") { [self] in text(session).contains("TYPED-25") }
        expect(true, "keys typed into the pane are echoed, and Return runs them")
        expect(sidebarRowCount() == 1, "the sidebar lists the one project")
        expect(tabBarPageCount() == 1, "the tab strip shows the one tab")
        expect(window.title == session?.title, "the window title follows the focused session (\(window.title))")
        expect(adwFlapRevealed(), "the sidebar is shown")
        expect(
            gtk_widget_get_visible(window.panelHost.widget) == 0 && !workspace.isRightPanelVisible,
            "the right panel is closed at a first launch"
        )
        expect(
            workspace.availablePanels == [.info, .files, .git, .compare],
            "with Info, Files, Git and Compare registered (\(workspace.availablePanels.map(\.rawValue).sorted()))"
        )
        try await shoot("first-launch")

        // The sidebar follows the model both ways.
        activate("toggle-left-sidebar")
        try await until("the sidebar to hide") { [self] in !adwFlapRevealed() && !workspace.isLeftSidebarVisible }
        expect(!sidebarToggleActive(), "Toggle Left Sidebar hides the sidebar and releases the header's toggle")
        gtk_toggle_button_set_active(terminal_gtk_toggle_button(window.sidebarToggle), 1)
        try await until("the sidebar to show") { [self] in adwFlapRevealed() && workspace.isLeftSidebarVisible }
        expect(true, "and the header's toggle shows it again, through the model")
        try await untilGTKFocus(on: try unwrap(workspace.selectedProject?.selectedTab, "the tab"))
        expect(true, "with the keyboard still in the terminal")
    }

    func sidebarToggleActive() -> Bool {
        gtk_toggle_button_get_active(terminal_gtk_toggle_button(window.sidebarToggle)) != 0
    }

    /// No window manager: the window maps at the origin; it is put there
    /// explicitly, and given the keyboard, which nobody else would.
    func placeAndFocusWindow() async throws {
        guard let input, let xid = xid(of: window.window) else { throw CheckFailure("no X11 window") }
        input.moveWindow(xid, toX: 0, y: 0)
        input.focus(xid)
        try await until("the window to become active") { [self] in gtk_window_is_active(window.window) != 0 }
    }

    // MARK: - Commands

    func commands() async throws {
        let project = try unwrap(workspace.selectedProject, "a project")
        activate("new-session")
        try await until("a second tab") { project.tabs.count == 2 }
        expect(project.selectedTabID == project.tabs.last?.id, "New Session opens a tab and selects it")
        let tab = try unwrap(project.selectedTab, "the new tab")
        try await untilPrompt(project.selectedSession, "the new tab's prompt")

        activate("split-right")
        try await until("a split") { tab.allPanes.count == 2 }
        expect(splitAxes(tab.layout) == [.horizontal], "Split Right splits side by side")
        try await untilPrompt(project.selectedSession, "the right pane's prompt")
        activate("split-down")
        try await until("a second split") { tab.allPanes.count == 3 }
        expect(splitAxes(tab.layout).count == 2, "Split Down splits the focused pane again")
        let bottomRight = tab.focusedPaneID
        expect(tab.allPanes.last?.id == bottomRight, "and focuses the new pane")
        try await untilPrompt(project.selectedSession, "the bottom pane's prompt")

        activate("focus-pane-left")
        try await until("focus to move left") { tab.focusedPaneID == tab.allPanes.first?.id }
        try await untilGTKFocus(on: tab)
        expect(true, "Focus Pane Left moves the model's focus and GTK's to the left pane")
        activate("focus-next-pane")
        try await until("focus to move on") { tab.focusedPaneID == tab.allPanes[1].id }
        activate("focus-prev-pane")
        try await until("focus to move back") { tab.focusedPaneID == tab.allPanes[0].id }
        activate("focus-pane-right")
        try await until("focus to move right") { tab.focusedPaneID != tab.allPanes[0].id }
        try await untilGTKFocus(on: tab)
        expect(true, "Focus Next, Previous and Right move focus, and GTK's focus follows")

        activate("toggle-pane-zoom")
        try await until("the zoom") { tab.isZoomed }
        let hidden = tab.allPanes.filter { $0.id != tab.focusedPaneID }.compactMap { surface(session(in: $0)) }
        try await until("the other panes to be hidden") {
            hidden.allSatisfy { gtk_widget_get_mapped($0.pane.drawingArea) == 0 }
        }
        expect(true, "Toggle Pane Zoom shows the focused pane alone")
        activate("toggle-pane-zoom")
        try await until("the zoom to end") { !tab.isZoomed }
        try await until("every pane to show again") {
            hidden.allSatisfy { gtk_widget_get_mapped($0.pane.drawingArea) != 0 }
        }
        expect(true, "and toggling it again shows them all")

        activate("resize-pane-left")
        try await until("a resize") { [self] in fractions(tab.layout).contains { abs($0 - 0.5) > 0.01 } }
        expect(true, "Resize Pane moves a divider")
        activate("equalize-panes")
        try await until("equal panes") { [self] in fractions(tab.layout).allSatisfy { abs($0 - 0.5) < 0.001 } }
        expect(true, "Equalize Panes evens every split")

        // Something in each pane, for the screenshot and for the restore.
        for (index, pane) in tab.allPanes.enumerated() {
            try await run("echo pane-\(index + 1) of tab two", in: session(in: pane), expecting: "pane-\(index + 1) of")
        }

        // Close Pane on a split of its own, in a third tab.
        activate("new-session")
        try await until("a third tab") { project.tabs.count == 3 }
        let third = try unwrap(project.selectedTab, "the third tab")
        try await untilPrompt(project.selectedSession)
        activate("split-right")
        try await until("a split in the third tab") { third.allPanes.count == 2 }
        let closing = project.selectedSession
        try await untilPrompt(closing)
        let closingPID = try unwrap(surface(closing)?.childPID, "the closing pane's shell")
        activate("close-pane")
        try await until("the pane to close") { third.allPanes.count == 1 }
        expect(
            await ProcessProbe.waitForExit(closingPID, timeout: 5, waiter: waiter),
            "Close Pane closes the focused pane and ends its shell (pid \(closingPID))"
        )
        expect(project.tabs.count == 3, "and keeps the tab while it has panes")
        try await run("echo third tab", in: project.selectedSession, expecting: "third tab")
    }

    // MARK: - Tabs and projects

    func tabsAndProjects() async throws {
        let first = try unwrap(workspace.selectedProject, "a project")
        activate("select-tab-1")
        try await until("the first tab") { first.selectedTabID == first.tabs.first?.id }
        try await until("the strip to follow") { [self] in tabBarSelectedIndex() == 0 }
        expect(true, "Tab 1 selects the first tab, and the strip shows it")
        activate("next-tab")
        try await until("the next tab") { first.selectedTabID == first.tabs[1].id }
        try await until("the strip to follow") { [self] in tabBarSelectedIndex() == 1 }
        expect(true, "Next Tab moves the strip's selection")
        activate("prev-tab")
        try await until("the previous tab") { first.selectedTabID == first.tabs[0].id }
        try await until("the strip to follow") { [self] in tabBarSelectedIndex() == 0 }
        expect(true, "Previous Tab moves it back")

        first.rename(to: "terminal")
        var names = ["terminal"]
        for name in ["api-server", "docs", "infra"] {
            let count = workspace.projects.count
            activate("new-project")
            try await until("project \(name)") { [self] in workspace.projects.count == count + 1 }
            workspace.selectedProject?.rename(to: name)
            names.append(name)
            try await untilPrompt(workspace.selectedSession, "\(name)'s prompt")
        }
        expect(workspace.projects.map(\.name) == names, "New Project opens a project after the selected one")
        try await until("the sidebar to list four projects") { [self] in sidebarRowCount() == 4 }
        let labels = Set(widgetLabels(in: window.sidebar.widget))
        expect(names.allSatisfy(labels.contains), "the sidebar shows every project's name")
        expect(sidebarSelectedIndex() == 3, "and highlights the selected one")
        expect(tabBarPageCount() == 1, "the strip shows the new project's one tab")

        activate("select-project-1")
        try await until("project one") { [self] in workspace.selectedProject === first }
        try await until("the sidebar to follow") { [self] in sidebarSelectedIndex() == 0 }
        expect(tabBarPageCount() == 3, "Project 1 selects it, and the strip shows its three tabs")
        activate("next-project")
        try await until("the next project") { [self] in workspace.selectedProject?.name == "api-server" }
        activate("prev-project")
        try await until("the previous project") { [self] in workspace.selectedProject === first }
        expect(sidebarSelectedIndex() == 0, "Next and Previous Project move the sidebar's highlight")
        try await untilGTKFocus(on: try unwrap(first.selectedTab, "the selected tab"))
        expect(true, "switching back gives the project's focused pane the keyboard")

        let originalTabs = Set(workspace.projects.flatMap(\.tabs).map(\.id))
        // Faster than libadwaita 1.1's tab animations, which once freed
        // tabs mid-animation when the strip was re-pointed: key repeat on
        // Next Project, and a new tab followed at once by a switch.
        for _ in 0..<24 {
            activate("next-project")
            await settle(0.03)
        }
        for _ in 0..<4 {
            activate("new-session")
            await settle(0.02)
            activate("next-project")
            await settle(0.03)
        }
        await settle(0.5)
        expect(workspace.projects.count == 4, "switching projects faster than the strip animates is safe")
        for project in workspace.projects {
            for tab in project.tabs where !originalTabs.contains(tab.id) { project.close(tab) }
        }
        activate("select-project-1")
        try await until("project one") { [self] in workspace.selectedProject === first }

        // What a second `terminal-linux DIR` hands the running app.
        let opened = workspace.openDirectories(["\(root)/work"])
        try await until("the opened directory's project") { [self] in workspace.selectedProject === opened.first }
        expect(opened.first?.name == "work", "a directory handed to the app opens as a project named after it")
        try await until("its shell to start in it") {
            opened.first?.selectedSession?.workingDirectory == "\(self.root)/work"
        }
        expect(true, "and its terminal starts there")
        workspace.close(opened[0])
        activate("select-project-1")
        try await until("project one again") { [self] in workspace.selectedProject === first }
    }

    // MARK: - Shell exit

    func shellExitClosesPane() async throws {
        let project = try unwrap(workspace.selectedProject, "a project")
        activate("new-session")
        try await until("a fourth tab") { project.tabs.count == 4 }
        let tab = try unwrap(project.selectedTab, "the new tab")
        try await untilPrompt(project.selectedSession)
        activate("split-right")
        try await until("a split") { tab.allPanes.count == 2 }
        let exiting = project.selectedSession
        try await untilPrompt(exiting)
        let pid = try unwrap(surface(exiting)?.childPID, "the shell")
        surface(exiting)?.sendText("exit\n")
        try await until("the pane to close") { tab.allPanes.count == 1 }
        expect(true, "a shell that exits closes its pane through the model")
        expect(await ProcessProbe.waitForExit(pid, timeout: 5, waiter: waiter), "and its process is reaped")
        let last = project.selectedSession
        surface(last)?.sendText("exit\n")
        try await until("the tab to close") { project.tabs.count == 3 }
        expect(true, "the last pane's shell exiting closes its tab")
        activate("select-tab-1")
        try await until("the first tab") { project.selectedTabID == project.tabs.first?.id }
    }

    // MARK: - Find

    func find() async throws {
        let session = try unwrap(workspace.focusedSession, "a focused terminal")
        let surface = try unwrap(surface(session), "its surface")
        try await untilPrompt(session)
        try await run("printf 'fi%s\\n' nd-me nd-me nd-me", in: session, expecting: "find-me")
        activate("find")
        try await until("the find bar") { gtk_widget_get_visible(surface.findBar.widget) != 0 }
        try await until("the find field to take the keyboard") {
            gtk_widget_has_focus(surface.findBar.entry) != 0
                || gtk_widget_get_focus_child(surface.findBar.entry) != nil
        }
        expect(true, "Find opens the focused terminal's find bar and focuses its field")
        gtk_editable_set_text(terminal_gtk_editable(surface.findBar.entry), "find-me")
        try await until("a count") {
            Self.labelText(surface.findBar.countLabel).hasSuffix("3")
        }
        expect(true, "typing a needle counts its matches (\(Self.labelText(surface.findBar.countLabel)))")
        Command.named(.findBarNext)?.run(in: workspace)
        try await until("a selected match") { Self.labelText(surface.findBar.countLabel).contains("/3") }
        expect(true, "Find Next steps to a match (\(Self.labelText(surface.findBar.countLabel)))")
        try await shoot("find")
        Command.named(.findBarClose)?.run(in: workspace)
        try await until("the bar to close") { gtk_widget_get_visible(surface.findBar.widget) == 0 }
        try await until("the keyboard to return to the terminal") {
            gtk_widget_has_focus(surface.pane.drawingArea) != 0
        }
        expect(true, "Close hides the bar and gives the terminal the keyboard back")

        // Real keys, sent in one go with no wait between them, so GTK finds
        // them all queued: what reaches whom must not depend on an idle
        // render running between two keys.
        let input = try unwrap(input, "the injector")
        try await placeAndFocusWindow()
        try await until("the terminal to have the keyboard") { gtk_widget_has_focus(surface.pane.drawingArea) != 0 }
        try await untilPrompt(session)
        input.tap(UInt(Character("f").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        // Over the selected "find-me", so the field shows whether they came.
        input.type("find-m")
        input.tap(Keysym.returnKey)
        try await until("the typed needle in the field") { [self] in
            fieldText(surface.findBar) == "find-m" && Self.labelText(surface.findBar.countLabel).contains("/3")
        }
        await settle(0.5)
        let lastLine = text(session).split(separator: "\n").last.map(String.init) ?? ""
        expect(
            lastLine == "$" && !text(session).contains("command not found"),
            "keys typed straight after Ctrl+Shift+F, Return included, go to the field and not the shell (\(lastLine))"
        )
        input.tap(Keysym.escape)
        input.type("echo AFTER-$((20+22))")
        input.tap(Keysym.returnKey)
        try await until("the command typed after Escape to run") { [self] in text(session).contains("AFTER-42") }
        expect(
            gtk_widget_get_visible(surface.findBar.widget) == 0 && fieldText(surface.findBar) == "find-m",
            "and keys typed straight after Escape reach the shell, not the closed field"
        )
    }

    /// What the quit step resizes the window to, from the default 900×600.
    static let resizedWindow = (width: 1100, height: 760)

    func defaultSize(of window: UnsafeMutablePointer<GtkWindow>) -> (width: Int, height: Int) {
        var width: Int32 = 0
        var height: Int32 = 0
        gtk_window_get_default_size(window, &width, &height)
        return (Int(width), Int(height))
    }

    func fieldText(_ bar: TerminalFindBar) -> String {
        gtk_editable_get_text(terminal_gtk_editable(bar.entry)).map { String(cString: $0) } ?? ""
    }

    // MARK: - Settings

    func settingsWindow() async throws {
        let shell = try unwrap(shell, "the shell")
        let surface = try unwrap(surface(workspace.focusedSession), "a focused terminal")
        activate("settings")
        try await until("the settings window") {
            SettingsWindow.current.map { gtk_widget_get_visible($0.window) != 0 } ?? false
        }
        let opened = SettingsWindow.current
        activate("settings")
        await settle(0.1)
        expect(
            SettingsWindow.current === opened && preferencesWindowCount() == 1,
            "Settings opens one settings window, and asking again shows the same one"
        )
        expect(
            opened.map { gtk_window_get_transient_for(terminal_gtk_window($0.window)) == window.window } ?? false,
            "over the main window"
        )
        if let input, let opened, let xid = xid(of: terminal_gtk_window(opened.window)) {
            input.moveWindow(xid, toX: Int(gtk_widget_get_width(window.widget)) + 20, y: 0)
        }

        let cellWidth = try unwrap(surface.pane.geometry?.metrics.cellWidth, "the cell width")
        let columns = try unwrap(surface.pane.session?.withSnapshot { $0.columns }, "the grid")
        shell.settings.fontSize += 6
        try await until("the font change to reach the terminal") {
            (surface.pane.geometry?.metrics.cellWidth ?? 0) > cellWidth
        }
        try await until("the grid to follow") {
            (surface.pane.session?.withSnapshot { $0.columns } ?? columns) < columns
        }
        expect(true, "a font size change reaches a live terminal's cell size and grid")
        shell.settings.resetFontSize()
        try await until("the font size to come back") { surface.pane.geometry?.metrics.cellWidth == cellWidth }

        shell.settings.theme = .light
        try await until("the light palette") {
            !shell.factory.isDark && surface.pane.palette.background == shell.appearance.palette(dark: false).background
        }
        expect(true, "Theme Light switches the terminals to the light palette")
        shell.settings.theme = .dark
        try await until("the dark palette") {
            shell.factory.isDark && surface.pane.palette.background == shell.appearance.palette(dark: true).background
        }
        expect(
            surface.pane.palette.background != shell.appearance.palette(dark: false).background,
            "and Theme Dark back to the dark one"
        )

        shell.settings.cursorShape = .bar
        try await until("the cursor setting to reach the pane") { surface.pane.cursorShape == 2 }
        expect(
            surface.pane.session?.withSnapshot { $0.cursor_shape } == 2,
            "the cursor shape setting reaches a running terminal"
        )
        shell.settings.cursorShape = .block

        try await shoot("settings")
        SettingsWindow.current?.close()
        try await until("the settings window to close") { SettingsWindow.current == nil }
    }

    // MARK: - Screenshots of the scenes not shot elsewhere

    func screenshots() async throws {
        let first = try unwrap(workspace.projects.first, "the first project")
        // Made by "tabs and projects", which `SHELL_CHECK_ONLY` may skip.
        let splitTab = try unwrap(
            first.tabs.dropFirst().first, "second tab in the first project (\"tabs and projects\" makes it)"
        )
        activate("select-tab-2")
        try await until("the split tab") { first.selectedTabID == splitTab.id }
        try await shoot("split-three-panes")
        activate("select-project-2")
        try await until("the second project") { [self] in workspace.selectedProject?.name == "api-server" }
        try await run("ls -la /usr | head -8", in: workspace.selectedSession, expecting: "total")
        try await shoot("projects")
        activate("select-project-1")
        try await until("project one") { [self] in workspace.selectedProject === first }
        // Each key a turn of the main loop apart, as a person's are: an
        // action is enabled only at the table's refresh after its project
        // is selected (`twoSelectionsInOneTurn`).
        try await until("the strip to show project one") { [self] in tabBarPageCount() == first.tabs.count }
        activate("select-tab-1")
        try await until("the first tab") { first.selectedTabID == first.tabs[0].id }
        try await until("the strip to follow") { [self] in tabBarSelectedIndex() == 0 }
    }

    /// Captures the window in the dark and the light theme, as
    /// `<name>-dark.png` and `<name>-light.png` — or, with `bothThemes`
    /// false, as `<name>.png` in the appearance it has now, which a preview
    /// may be holding. Nothing without `--shots-dir`.
    ///
    /// With `focus`, the window is first given the keyboard, which a prompt
    /// or another window may have taken (with no window manager nobody gives
    /// it back), and the settings window, when it is open, is captured beside
    /// it. Without, nothing in flight is ended: a drag, an open popover or
    /// menu, the switcher, the palette. `extra` widens the capture and gives
    /// it a minimum height, for a popover reaching past the window's edge.
    func shoot(
        _ name: String, focus: Bool = true, bothThemes: Bool = true, extra: (width: Int, minHeight: Int) = (0, 0)
    ) async throws {
        guard let directory = options.shotsDirectory, let screen, let shell else { return }
        if focus { try await placeAndFocusWindow() }
        func capture(_ path: String) {
            var width = Int(gtk_widget_get_width(window.widget)) + extra.width
            var height = max(Int(gtk_widget_get_height(window.widget)), extra.minHeight)
            if focus, let settings = SettingsWindow.current {
                width += 20 + Int(gtk_widget_get_width(settings.window))
                height = max(height, Int(gtk_widget_get_height(settings.window)) + 40)
            }
            let written = screen.capture(x: 0, y: 0, width: width, height: height, to: path)
            print(written ? "[shot] \(path)" : "[shot] could not write \(path)")
        }
        // A palette change redraws every terminal; this is the time it
        // takes to reach the screen, which nothing reports.
        guard bothThemes else {
            await settle(0.7)
            return capture("\(directory)/\(name).png")
        }
        let original = shell.settings.theme
        for (theme, suffix) in [(AppTheme.dark, "dark"), (AppTheme.light, "light")] {
            shell.settings.theme = theme
            try await until("the \(suffix) theme") { shell.appearance.isDark == (theme == .dark) }
            await settle(0.7)
            capture("\(directory)/\(name)-\(suffix).png")
        }
        shell.settings.theme = original
        try await until("the theme to come back") { shell.appearance.isDark == (original != .light) || original == .system }
    }

    /// Two selections in one main-loop turn — another project, and a pane in
    /// one of its tabs not shown — before anything renders: what a
    /// notification's click does (`Workspace.revealSession`). Through the
    /// model, not the actions: `select-tab-N` for the other project's tabs
    /// is enabled only at the action table's next refresh, a turn later.
    func twoSelectionsInOneTurn() async throws {
        let first = try unwrap(workspace.projects.first, "the first project")
        activate("select-project-1")
        try await until("project one") { [self] in workspace.selectedProject === first }
        activate("select-tab-1")
        try await until("its first tab") { [self] in first.selectedTabID == first.tabs[0].id && tabBarSelectedIndex() == 0 }
        let tab = try unwrap(first.tabs.first { $0.allPanes.count > 1 }, "a split tab in project one")
        let pane = try unwrap(tab.allPanes.first { $0.id != tab.focusedPaneID }, "a pane not focused in it")
        let target = try unwrap(session(in: pane), "its terminal")
        activate("select-project-2")
        try await until("the strip to show project two") { [self] in
            workspace.selectedProject !== first && tabBarPageCount() == workspace.selectedProject?.tabs.count
        }

        expect(workspace.revealSession(id: target.id), "revealing a terminal in another project finds it")
        expect(
            workspace.selectedProject === first && first.selectedTabID == tab.id && tab.focusedPaneID == pane.id,
            "the model selects its project and tab and focuses its pane, in the one turn"
        )
        try await until("the strip to show its tab") { [self] in
            tabBarPageCount() == first.tabs.count && tabBarSelectedIndex() == first.tabs.firstIndex { $0 === tab }
        }
        try await untilGTKFocus(on: tab)
        expect(
            surface(target).map { gtk_widget_has_focus($0.pane.drawingArea) != 0 } == true,
            "and the view follows: its tab shown, GTK's focus in that terminal"
        )

        // Back where the steps after expect to start.
        activate("select-tab-1")
        try await until("the first tab") { first.selectedTabID == first.tabs[0].id }
        try await untilGTKFocus(on: first.tabs[0])
    }

    // MARK: - Quit

    func quitEndsTerminals() async throws {
        let shell = try unwrap(shell, "the shell")
        let first = try unwrap(workspace.projects.first, "the first project")
        // Directories each pane will be restored into.
        for name in ["a", "b", "c", "d"] {
            try FileManager.default.createDirectory(atPath: "\(root)/work/\(name)", withIntermediateDirectories: true)
        }
        let sessions = first.tabs.flatMap(\.sessions)
        for (index, session) in sessions.prefix(4).enumerated() {
            let directory = "\(root)/work/\(["a", "b", "c", "d"][index])"
            surface(session)?.sendText("cd \(directory)\n")
            try await until("pane \(index + 1) to report \(directory)") { session.workingDirectory == directory }
        }

        // A foreground job that ignores the hangup, which the kill 120 ms
        // later must end, and a job meant to outlive the terminal.
        let jobs = try unwrap(first.tabs.last?.sessions.first, "the third tab's terminal")
        try await run("nohup sleep 600 >/dev/null 2>&1 & echo NOHUP-$!", in: jobs, expecting: "NOHUP-")
        let survivor = try unwrap(number(after: "NOHUP-", in: jobs), "the nohup job's pid")
        let survivorProcess = StartedProcess(pid: survivor)
        strays.append(survivorProcess)
        try await run("sh -c 'trap \"\" HUP; echo FG-$$; exec sleep 600'", in: jobs, expecting: "FG-")
        let foreground = try unwrap(number(after: "FG-", in: jobs), "the foreground job's pid")
        strays.append(StartedProcess(pid: foreground))
        try await until("the job to hold the foreground") { [self] in
            surface(jobs)?.foregroundPID == foreground
        }
        let shells = workspace.projects.flatMap(\.sessions).compactMap { surface($0)?.childPID }

        // The user resizes the window: here, as a window manager does it
        // when an edge is dragged, through the X server, which tells GDK
        // with a `ConfigureNotify`. That size must be the one saved.
        let windowID = try unwrap(xid(of: window.window), "the window's X11 id")
        input?.resizeWindow(windowID, width: Self.resizedWindow.width, height: Self.resizedWindow.height)
        try await until("GTK to take the new size") { [self] in defaultSize(of: window.window) == Self.resizedWindow }
        expect(true, "a resize through the X server becomes the window's default size")

        window.setSidebarWidth(300)
        expectedRestore = RestoreExpectation(workspace: workspace)
        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        activate("quit")
        try await until("the quit") { quitHappened }
        expect(window.isDestroyed, "Quit takes the window down")
        expect(FileManager.default.fileExists(atPath: paths.sessionSnapshotFile.path), "after saving the session")
        let saved = WindowState.load(from: paths)
        expect(saved.sidebarWidth == 300, "and the window's state")
        expect(
            (saved.width, saved.height) == Self.resizedWindow,
            "with the size the user resized the window to (\(saved.width)×\(saved.height))"
        )
        for pid in shells {
            expect(await ProcessProbe.waitForExit(pid, timeout: 5, waiter: waiter), "quitting ended shell \(pid)")
        }
        expect(
            await ProcessProbe.waitForExit(foreground, timeout: 5, waiter: waiter),
            "and the foreground job that ignored SIGHUP (pid \(foreground)), killed after the grace period"
        )
        await settle(0.3)
        expect(ProcessProbe.exists(survivor), "a nohup job (pid \(survivor)) is not the app's to end")
        survivorProcess.send(SIGKILL)
        self.shell = nil
    }

    func relaunchRestores() async throws {
        let expected = try unwrap(expectedRestore, "what was saved")
        let shell = makeShell()
        let outcome = shell.start(openingDirectories: [])
        expect(outcome == .restored, "the relaunch restores the saved session")
        expect(defaultSize(of: window.window) == Self.resizedWindow, "in a window of the size it was left at")
        let restored = RestoreExpectation(workspace: workspace)
        expect(restored.names == expected.names, "with its projects (\(restored.names))")
        expect(restored.tabCounts == expected.tabCounts, "their tabs (\(restored.tabCounts))")
        expect(restored.panes == expected.panes, "and every tab's split (\(restored.panes))")
        expect(restored.selectedProject == expected.selectedProject, "and the selected project")
        let launches = workspace.projects.flatMap(\.sessions).map(\.launch.workingDirectory)
        expect(
            launches == expected.directories,
            "each terminal starts in its saved directory"
        )

        // Every terminal runs, shown or not: the ones in tabs not shown
        // started without a size of their own.
        let all = workspace.projects.flatMap(\.sessions)
        let hidden = all.filter { session in
            !(workspace.selectedProject?.selectedTab?.sessions.contains { $0 === session } ?? false)
        }
        expect(!hidden.isEmpty, "the restored session has terminals not on screen (\(hidden.count))")
        let unshown = hidden.compactMap { self.surface($0) }.filter { $0.pane.geometry == nil }
        try await until("every hidden terminal's shell", timeout: 10) { [self] in
            hidden.allSatisfy { self.surface($0)?.childPID != nil }
        }
        expect(true, "every restored terminal has a running shell, shown or not")
        expect(
            !unshown.isEmpty && unshown.allSatisfy { $0.pane.geometry == nil && $0.pane.session != nil },
            "the hidden ones started with no allocation (TerminalPane.startShell)"
        )
        if let hiddenSession = hidden.first {
            try await untilPrompt(hiddenSession, "a hidden terminal's prompt")
            try await run("echo HIDDEN-$((2+3))", in: hiddenSession, expecting: "HIDDEN-5")
            expect(true, "a hidden restored terminal answers a command")
        }
        shell.present()
        try await until("the window") { [self] in gtk_widget_get_mapped(window.widget) != 0 }
        try await placeAndFocusWindow()
        expect(window.sidebarWidth == 300, "the sidebar keeps its width across the relaunch")
        // The surface's size: the window widget's own is less its CSS border.
        let surface = gtk_native_get_surface(OpaquePointer(window.window))
        let mapped = (width: Int(gdk_surface_get_width(surface)), height: Int(gdk_surface_get_height(surface)))
        expect(mapped == Self.resizedWindow, "and maps at that size (\(mapped.width)×\(mapped.height))")
        let directories = all.map(\.workingDirectory)
        try await until("every terminal to report its directory", timeout: 10) {
            all.map(\.workingDirectory) == expected.reported
        }
        expect(true, "and every terminal reports the directory it was saved in (\(directories.count))")
        // What the review step left, only where it ran: the smoke runs this
        // step without it.
        if isSelected(Self.reviewStep) { try await reviewRestored() }
        // Back where the steps after expect to start.
        if let first = workspace.projects.first, workspace.selectedProject !== first {
            workspace.select(projectID: first.id)
            try await until("project one") { [self] in workspace.selectedProject === first }
        }
    }

    // MARK: - The desktop entry

    func desktopEntry() async throws {
        let written = try DesktopEntry.install(paths: paths, executable: "/opt/My Apps/terminal-linux")
        let entry = (try? String(contentsOf: paths.desktopFile, encoding: .utf8)) ?? ""
        expect(paths.desktopFile.path.hasPrefix(root + "/"), "the entry goes to the check's data directory")
        expect(entry.contains("Exec=\"/opt/My Apps/terminal-linux\" %F"), "Exec quotes a path with a space")
        expect(entry.contains("StartupWMClass=\(AppPaths.applicationID)"), "StartupWMClass is the app ID")
        expect(entry.contains("Icon=\(AppPaths.applicationID)"), "the repository's icon is installed (\(written.count) files)")
        expect(
            FileManager.default.fileExists(atPath: DesktopEntry.iconFile(size: 256, paths: paths).path),
            "at each hicolor size"
        )
        try DesktopEntry.uninstall(paths: paths)
        expect(
            !FileManager.default.fileExists(atPath: paths.desktopFile.path)
                && !FileManager.default.fileExists(atPath: DesktopEntry.iconFile(size: 256, paths: paths).path),
            "uninstalling removes the entry and the icons"
        )

        // Exec, as GLib reads it back: key-file unescaping, then the
        // shell-style quoting GDesktopAppInfo parses. No character in the
        // path may end the line.
        let hostile = "/opt/a\tb\nc\\d\re \"$x`y`\"/terminal-linux"
        let exec = DesktopEntry.quotedExec(hostile)
        expect(
            !exec.contains("\n") && !exec.contains("\r") && !exec.contains("\t"),
            "Exec escapes a newline, a carriage return and a tab (\(exec))"
        )
        let hostileEntry = DesktopEntry.contents(executable: hostile, icon: "x")
        expect(
            hostileEntry.split(separator: "\n").count == DesktopEntry.contents(executable: "/t", icon: "x")
                .split(separator: "\n").count,
            "so the entry keeps its lines"
        )
        expect(Self.glibExec(hostileEntry) == [hostile, "%F"], "and GLib reads the path back byte for byte")

        // Ownership: its own entry may be replaced — after the binary moved,
        // say — but nothing the user edited, nothing another package put
        // there, and nothing that is not a plain file.
        try DesktopEntry.install(paths: paths, executable: "/opt/My Apps/terminal-linux")
        try DesktopEntry.install(paths: paths, executable: "/opt/Moved/terminal-linux")
        let installed = (try? String(contentsOf: paths.desktopFile, encoding: .utf8)) ?? ""
        expect(installed.contains("/opt/Moved/terminal-linux"), "installing again replaces its own entry")
        let edited = installed.replacingOccurrences(of: "Name=Terminal\n", with: "Name=My Terminal\n")
        try Data(edited.utf8).write(to: paths.desktopFile)
        func refusal(_ body: () throws -> Void) -> String? {
            do {
                try body()
                return nil
            } catch {
                return "\(error)"
            }
        }
        let icon = DesktopEntry.iconFile(size: 256, paths: paths)
        let overwrite = refusal { try DesktopEntry.install(paths: paths, executable: "/opt/My Apps/terminal-linux") }
        let remove = refusal { try DesktopEntry.uninstall(paths: paths) }
        expect(
            overwrite?.contains("refusing to overwrite \(paths.desktopFile.path)") == true
                && remove?.contains("refusing to remove \(paths.desktopFile.path)") == true
                && (try? String(contentsOf: paths.desktopFile, encoding: .utf8)) == edited
                && FileManager.default.fileExists(atPath: icon.path),
            "an entry the user edited is neither overwritten nor removed, and nothing else is either (\(remove ?? "removed"))"
        )
        try Data(installed.utf8).write(to: paths.desktopFile)
        try Data("not the icon".utf8).write(to: icon)
        let foreignIcon = refusal { try DesktopEntry.uninstall(paths: paths) }
        expect(
            foreignIcon?.contains("refusing to remove \(icon.path): it is not Terminal's icon") == true
                && FileManager.default.fileExists(atPath: paths.desktopFile.path),
            "nor is an icon that is not Terminal's"
        )
        try removeCheckFile(icon.path)
        try DesktopEntry.uninstall(paths: paths)

        // Installed from a checkout that then moves away: the entry records
        // the icons it installed, so uninstalling needs no checkout — and
        // still refuses an icon that is not the one installed.
        let checkout = "\(root)/work/moved-checkout"
        try FileManager.default.createDirectory(atPath: checkout, withIntermediateDirectories: true)
        for size in DesktopEntry.iconSizes {
            let name = DesktopEntry.iconSource(size: size).lastPathComponent
            try FileManager.default.copyItem(
                at: DesktopEntry.iconSource(size: size), to: URL(fileURLWithPath: "\(checkout)/\(name)")
            )
        }
        try DesktopEntry.install(
            paths: paths, executable: "/opt/My Apps/terminal-linux", sources: URL(fileURLWithPath: checkout)
        )
        let gone = URL(fileURLWithPath: "\(root)/work/checkout-gone", isDirectory: true)
        let installedIcon = try Data(contentsOf: icon)
        try Data("not the icon".utf8).write(to: icon)
        let replacedIcon = refusal { try DesktopEntry.uninstall(paths: paths, sources: gone) }
        try installedIcon.write(to: icon)
        let movedAway = refusal { try DesktopEntry.uninstall(paths: paths, sources: gone) }
        expect(
            replacedIcon?.contains("refusing to remove \(icon.path): it is not Terminal's icon") == true
                && movedAway == nil && !FileManager.default.fileExists(atPath: paths.desktopFile.path)
                && !DesktopEntry.iconSizes.contains { FileManager.default.fileExists(atPath: DesktopEntry.iconFile(size: $0, paths: paths).path) },
            "uninstalling needs no checkout once it has moved (\(movedAway ?? "removed"))"
        )

        // Pointing at an entry the command wrote, so only the link itself
        // can be what is refused.
        let elsewhere = "\(root)/work/elsewhere.desktop"
        try Data(installed.utf8).write(to: URL(fileURLWithPath: elsewhere))
        try FileManager.default.createSymbolicLink(atPath: paths.desktopFile.path, withDestinationPath: elsewhere)
        let symlink = refusal { try DesktopEntry.install(paths: paths, executable: "/opt/My Apps/terminal-linux") }
        expect(
            symlink?.contains("it is not a regular file") == true
                && (try? FileManager.default.destinationOfSymbolicLink(atPath: paths.desktopFile.path)) == elsewhere,
            "nor a symlink in the entry's place, even to an entry it wrote"
        )
        try removeCheckFile(paths.desktopFile.path)
    }

    /// The `Exec` arguments GLib reads from `entry`: the key file's string,
    /// split as GDesktopAppInfo splits it. Nil when GLib refuses either.
    static func glibExec(_ entry: String) -> [String]? {
        let keyFile = g_key_file_new()
        defer { g_key_file_free(keyFile) }
        guard g_key_file_load_from_data(keyFile, entry, gsize(entry.utf8.count), G_KEY_FILE_NONE, nil) != 0,
              let exec = g_key_file_get_string(keyFile, "Desktop Entry", "Exec", nil)
        else { return nil }
        defer { g_free(exec) }
        var count: Int32 = 0
        var argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
        guard g_shell_parse_argv(exec, &count, &argv, nil) != 0, let argv else { return nil }
        defer { g_strfreev(argv) }
        return (0..<Int(count)).compactMap { argv[$0].map { String(cString: $0) } }
    }

    // MARK: - The window's saved state

    /// `window-state.json` is read at every launch, so a damaged one must
    /// cost what it got wrong and no more — never the launch.
    func windowStateFile() async throws {
        let file = WindowState.file(in: paths)
        let original = try? Data(contentsOf: file)
        func load(_ json: String) throws -> WindowState {
            try Data(json.utf8).write(to: file)
            return WindowState.load(from: paths)
        }
        var expected = WindowState()
        expected.isMaximized = true
        expected.sidebarWidth = 300
        let huge = #"{"width": 9223372036854775807, "height": 5000000000, "isMaximized": true, "sidebarWidth": 300}"#
        expect(try load(huge) == expected, "a size too large falls back to the default, and the rest is kept")
        expect(
            try load(#"{"width": -5, "height": 1e300, "isMaximized": "yes", "sidebarWidth": 100000}"#) == WindowState(),
            "so does a negative size, a number past any integer, a string for a flag and a sidebar out of range"
        )
        expected = WindowState()
        expected.width = 1000
        expected.height = 700
        expect(
            try load(#"{"width": 1000, "height": 700, "sidebarWidth": null, "extra": [1]}"#) == expected,
            "a good size is kept beside a missing sidebar width"
        )
        expect(try load(#"{"width": "wide", "height": 700.5}"#) == WindowState(), "a fraction or text is not a size")
        expect(try load("[1, 2, 3]") == WindowState(), "and a file that is not an object is the defaults")

        // The trap the size once reached was in the window's own
        // conversion, so a window is built over the worst of them.
        _ = try load(huge)
        let throwaway = MainWindow(
            application: application, workspace: Workspace(), paths: paths, settings: AppSettings(paths: paths)
        )
        expect(
            defaultSize(of: throwaway.window) == WindowState.defaultSize && throwaway.sidebarWidth == 300,
            "a window opens over it at the default size"
        )
        throwaway.destroy()

        // Kept in a dotfiles checkout: the save goes through the link, to
        // a dangling one's target too, and leaves the file 0600.
        let dotfiles = "\(root)/work/dotfiles"
        try FileManager.default.createDirectory(atPath: dotfiles, withIntermediateDirectories: true)
        try removeCheckFile(file.path)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "\(dotfiles)/window-state.json")
        var saved = WindowState()
        saved.width = 1234
        saved.save(to: paths)
        let target = "\(dotfiles)/window-state.json"
        let mode = (try? FileManager.default.attributesOfItem(atPath: target))?[.posixPermissions] as? Int
        expect(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) == target
                && WindowState.load(from: paths) == saved && mode == 0o600,
            "the state is written through a symlink, which stays, and is private (\(mode.map { String($0, radix: 8) } ?? "none"))"
        )
        try removeCheckFile(file.path)
        if let original { try original.write(to: file) }
    }

    // MARK: - The command line

    /// Directories on the command line reach GApplication resolved and
    /// absolute (`TerminalApplication.launchArguments`), whatever they
    /// look like. The handoff to a running instance is GApplication's own;
    /// it is checked by hand on a private bus.
    func commandLine() async throws {
        let work = "\(root)/work"
        for name in ["--work", "with space"] {
            try FileManager.default.createDirectory(atPath: "\(work)/\(name)", withIntermediateDirectories: true)
        }
        let options = AppOptions(["terminal-linux", "--quit-after", "5", "--", "--work", "with space"])
        expect(options.directories == ["--work", "with space"], "`--` lets a directory named like a flag through")
        let home = (AppPaths.home() as NSString).standardizingPath
        let resolved = TerminalApplication.launchArguments(
            options.directories + ["~", "missing", "\(work)/../work/./with space"], currentDirectory: work
        )
        expect(
            resolved == ["\(work)/--work", "\(work)/with space", home, "\(work)/with space"],
            "each is resolved against the working directory, with ~ expanded and a missing one dropped (\(resolved))"
        )
        // What the running instance is handed: GApplication makes a GFile of
        // each argument, and the `open` handler reads its path back.
        let throughGFile = resolved.map { path -> String? in
            let file = g_file_new_for_commandline_arg(path)
            defer { g_object_unref(UnsafeMutableRawPointer(file)) }
            guard let back = g_file_get_path(file) else { return nil }
            defer { g_free(back) }
            return String(cString: back)
        }
        expect(throughGFile == resolved, "and each comes back from a GFile unchanged")
    }

    // MARK: - A failed save at quit

    /// The state directory made unwritable — inside the check's own
    /// directory — so the final save fails: a quit the user asked for asks
    /// back, with the reason, before anything ends; one nobody asked for
    /// logs it and quits.
    func failedSaveAtQuit() async throws {
        let state = paths.stateDirectory.path
        defer { chmod(state, 0o700) }

        // Nobody to ask: a signal, say.
        var shell = try unwrap(shell, "the shell")
        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        chmod(state, 0o500)
        shell.quit(.unattended)
        expect(
            quitHappened && window.isDestroyed && NestedDisplay.dialog(over: window.window) == nil,
            "an unattended quit whose save fails quits without asking"
        )
        chmod(state, 0o700)
        shell = try await relaunch()

        let session = try unwrap(workspace.focusedSession, "a focused terminal")
        try await untilPrompt(session)
        try await until("every terminal's shell", timeout: 10) { [self] in
            workspace.projects.flatMap(\.sessions).allSatisfy { surface($0)?.childPID != nil }
        }
        let shells = workspace.projects.flatMap(\.sessions).compactMap { surface($0)?.childPID }
        quitHappened = false
        shell.onQuit = { quitHappened = true }
        chmod(state, 0o500)
        activate("quit")
        var dialog = try await untilDialog()
        let labels = NestedDisplay.labels(in: dialog)
        expect(
            labels.contains(AppText.sessionNotSavedTitle) && labels.contains { $0.contains("Permission denied") },
            "Quit with the session unsaveable asks, saying why (\(labels.filter { !$0.isEmpty }))"
        )
        expect(
            !quitHappened && !window.isDestroyed && shells.allSatisfy(ProcessProbe.exists),
            "and nothing has ended while it asks"
        )
        // A second `terminal-linux DIR` while it asks.
        let kept = "\(root)/work/handed-over-kept"
        try FileManager.default.createDirectory(atPath: kept, withIntermediateDirectories: true)
        let projectCount = workspace.projects.count
        shell.open(handedOver: [kept])
        expect(workspace.projects.count == projectCount, "a second launch's directories wait while it asks")
        try await activatingBringsTheQuestionForward(shell, dialog: dialog)
        gtk_dialog_response(terminal_gtk_dialog(dialog), 0)
        try await until("the prompt to go") { [self] in NestedDisplay.dialog(over: window.window) == nil }
        try await run("echo STAYED-$((3*3))", in: session, expecting: "STAYED-9")
        expect(!shell.isQuitting && !quitHappened, "Keep Working leaves the window and every terminal running")
        expect(
            workspace.projects.contains { $0.customDirectory == kept },
            "and opens the directories handed over meanwhile"
        )

        // Staying, the session is autosaved again once it can be.
        chmod(state, 0o700)
        let snapshot = paths.sessionSnapshotFile.path
        func modified() -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: snapshot))?[.modificationDate] as? Date
        }
        let before = modified()
        try FileManager.default.createDirectory(atPath: "\(root)/work/stayed", withIntermediateDirectories: true)
        try await run("cd \(root)/work/stayed && echo MOVED", in: session, expecting: "MOVED")
        try await until("an autosave") { modified().map { date in before.map { date > $0 } ?? true } ?? false }
        expect(true, "and autosaving resumes")

        chmod(state, 0o500)
        gtk_window_close(window.window)
        dialog = try await untilDialog()
        let dropped = "\(root)/work/handed-over-dropped"
        let late = "\(root)/work/changed-while-asking"
        for directory in [dropped, late] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        shell.open(handedOver: [dropped])
        // Anything else that changes the session while it asks, and the
        // disk taking writes again by the answer.
        workspace.openDirectories([late])
        chmod(state, 0o700)
        gtk_dialog_response(terminal_gtk_dialog(dialog), 1)
        try await until("the quit") { quitHappened }
        expect(window.isDestroyed, "closing the window asks too, and Quit Anyway quits")
        let saved = (try? String(contentsOf: paths.sessionSnapshotFile, encoding: .utf8)) ?? ""
        expect(
            saved.contains("changed-while-asking") && !saved.contains("handed-over-dropped"),
            "and first saves what changed while it asked, now that it can, without what was handed over"
        )
        for pid in shells {
            expect(await ProcessProbe.waitForExit(pid, timeout: 5, waiter: waiter), "ending shell \(pid)")
        }
        chmod(state, 0o700)
    }

    // MARK: - Files kept aside

    /// A saved session with nothing to show, and a settings file that cannot
    /// be read, are moved aside rather than written over — and the user
    /// is told where they went.
    func damagedFilesKeptAside() async throws {
        // A newer build's window holding a pane this build has no kind
        // for: it does not decode, so it cannot be shown.
        let emptied = Data(#"""
            {"windows":[{"projects":[{"tabs":[{"layout":{"pane":{"_0":{"content":{"hologram":{"url":"https://example.com"}},"weight":1}}},"focusedPaneIndex":0}]}]}]}
            """#.utf8)
        try emptied.write(to: paths.sessionSnapshotFile)
        // Not UTF-8, which is what the settings reader cannot read; TOML it
        // reads leniently.
        let damagedSettings = Data([0x66, 0x6f, 0x6e, 0x74, 0x20, 0x3d, 0x20, 0xff, 0xfe, 0x0a])
        try damagedSettings.write(to: paths.settingsFile)

        let shell = try await relaunch()
        let aside = paths.unreadableSessionSnapshotFile
        expect(
            lastLoadOutcome == .unreadable(preservedAt: aside)
                && (try? Data(contentsOf: aside)) == emptied && workspace.projects.count == 1,
            "a session with nothing to show is kept aside, and a fresh project opens"
        )
        try await until("its toast") { [self] in
            widgetLabels(in: window.widget).contains(AppText.unreadableSession(preservedAt: aside.path))
        }
        expect(true, "the user is told where it was kept")

        // One toast at a time: the first is dismissed as a user would.
        // A toast with no button of its own shows only its close button.
        let toast = try unwrap(
            descendants(of: window.widget, type: g_type_from_name("AdwToastWidget")).first, "the toast"
        )
        let close = descendants(of: toast, type: gtk_button_get_type()).last { gtk_widget_get_visible($0) != 0 }
        gtk_widget_activate(try unwrap(close, "its close button"))
        shell.settings.sidebarFontSize += 1
        let settingsAside = paths.settingsFile.path + ".unreadable"
        try await until("the settings file moved aside") { FileManager.default.fileExists(atPath: settingsAside) }
        try await until("the settings toast") { [self] in
            widgetLabels(in: window.widget).contains(AppText.unreadableSettings(preservedAt: settingsAside))
        }
        expect(
            (try? Data(contentsOf: URL(fileURLWithPath: settingsAside))) == damagedSettings,
            "a settings file that cannot be read is kept aside at the first change, and the user is told"
        )

        // A change that cannot be written is told, with the reason: once
        // while the reason stays, and again after a write that worked.
        let configuration = paths.settingsFile.deletingLastPathComponent().path
        defer { chmod(configuration, 0o700) }
        // The reason is Foundation's words for the write it refused.
        let notSaved = AppText.settingsNotSaved(reason: "")
        func toldNotSaved() -> Int {
            recorder.toasts(in: window).filter { $0.hasPrefix(notSaved) && $0.lowercased().contains("permission") }.count
        }
        chmod(configuration, 0o500)
        shell.settings.sidebarFontSize -= 1
        try await until("the settings-not-saved toast") { toldNotSaved() == 1 }
        shell.settings.sidebarFontSize += 1
        await settle(0.3)
        expect(
            toldNotSaved() == 1,
            "a setting that cannot be saved is told once, with the reason (\(recorder.toasts(in: window).last ?? "no toast"))"
        )
        chmod(configuration, 0o700)
        shell.settings.sidebarFontSize -= 1
        await settle(0.3)
        chmod(configuration, 0o500)
        shell.settings.sidebarFontSize += 1
        try await until("the toast again") { toldNotSaved() == 2 }
        expect(true, "and again once a save in between has worked")
        chmod(configuration, 0o700)
    }

    /// A new shell over the saved session, shown and given the keyboard.
    func relaunch() async throws -> AppShell {
        self.shell = nil
        let shell = makeShell()
        lastLoadOutcome = shell.start(openingDirectories: [])
        shell.present()
        try await until("the window") { [self] in gtk_widget_get_mapped(window.widget) != 0 }
        try await placeAndFocusWindow()
        return shell
    }

    func untilDialog() async throws -> UnsafeMutablePointer<GtkWindow> {
        try await until("a prompt over the window") { [self] in NestedDisplay.dialog(over: window.window) != nil }
        return try unwrap(NestedDisplay.dialog(over: window.window), "the prompt")
    }

    // MARK: - The empty state

    func emptyStateQuits() async throws {
        let shell = try unwrap(shell, "the shell")
        let input = try unwrap(input, "the injector")
        for project in workspace.projects.dropLast() { workspace.close(project) }
        try await until("one project left") { [self] in workspace.projects.count == 1 }
        // The last through the palette, which leaves the keyboard for the
        // layout to place — and no pane is left to take it.
        try await placeAndFocusWindow()
        input.tap(UInt(Character("p").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("the palette") { [self] in paletteWindow() != nil }
        let palette = try unwrap(paletteWindow(), "the palette's window")
        input.focus(try unwrap(xid(of: palette), "the palette's X window"))
        try await until("the palette to be active") { gtk_window_is_active(palette) != 0 }
        // As a drop can leave it: only the palette's repair of the user time
        // gets the window activated again.
        setUserTimeAhead()
        input.type("close project")
        await settle(0.3)
        input.tap(Keysym.returnKey)
        try await until("no projects") { [self] in workspace.projects.isEmpty }
        try await until("the empty state") { [self] in
            gtk_stack_get_visible_child_name(terminal_gtk_stack(tabsStack())).map { String(cString: $0) } == "no-projects"
        }
        expect(true, "with no project the window shows the empty state")
        let emptyState = try unwrap(gtk_stack_get_visible_child(terminal_gtk_stack(tabsStack())), "the empty state")
        try await until("the keyboard in the empty state") { [self] in
            guard let focus = focusedWidget() else { return false }
            return gtk_window_is_active(window.window) != 0 && gtk_widget_is_ancestor(focus, emptyState) != 0
        }
        expect(true, "closed from the palette, the window is active and its New Project button has the keyboard")
        expect(sidebarRowCount() == 0, "and the sidebar lists nothing")
        try await shoot("empty-state")
        shell.actions.refresh()
        expect(isActionEnabled("close-pane"), "Close Pane stays enabled with no project")
        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        activate("close-pane")
        try await until("the quit") { quitHappened }
        expect(window.isDestroyed, "and with no project open it quits")
        self.shell = nil
    }
}

/// What the restore must bring back, read from the model before quit.
struct RestoreExpectation {
    var names: [String]
    var tabCounts: [Int]
    var panes: [[Int]]
    var selectedProject: Int?
    var directories: [String?]
    var reported: [String?]

    @MainActor
    init(workspace: Workspace) {
        names = workspace.projects.map(\.name)
        tabCounts = workspace.projects.map(\.tabs.count)
        panes = workspace.projects.map { $0.tabs.map(\.allPanes.count) }
        selectedProject = workspace.projects.firstIndex { $0.id == workspace.selectedProjectID }
        directories = workspace.projects.flatMap(\.sessions).map { $0.workingDirectory ?? $0.launch.workingDirectory }
        reported = directories
    }
}

extension ShellCheck {
    func unwrap<T>(_ value: T?, _ what: String) throws -> T {
        guard let value else { throw CheckFailure("no \(what)") }
        return value
    }

    func session(in pane: Pane) -> TerminalSession? {
        if case .session(let session) = pane.content { return session }
        return nil
    }

    /// GTK focus is in the focused pane's terminal.
    func untilGTKFocus(on tab: PaneTab) async throws {
        do {
            try await until("GTK focus to follow the model") { [self] in
                guard let pane = tab.focusedPane, let surface = surface(session(in: pane)) else { return false }
                return gtk_widget_has_focus(surface.pane.drawingArea) != 0
            }
        } catch {
            let focus = gtk_window_get_focus(window.window)
            let name = focus.map { String(cString: terminal_object_type_name(UnsafeMutableRawPointer($0))) } ?? "nothing"
            var owner = "no pane"
            for (p, project) in workspace.projects.enumerated() {
                for (t, tab) in project.tabs.enumerated() {
                    for (i, pane) in tab.allPanes.enumerated() {
                        if let surface = surface(session(in: pane)), UnsafeMutableRawPointer(surface.pane.drawingArea) == focus.map({ UnsafeMutableRawPointer($0) }) {
                            owner = "project \(p) tab \(t) pane \(i), mapped \(gtk_widget_get_mapped(surface.pane.drawingArea)), model focus \(tab.focusedPaneID == pane.id)"
                        }
                    }
                }
            }
            let selected = "selected project \(workspace.projects.firstIndex { $0 === workspace.selectedProject } ?? -1) tab \(workspace.selectedProject.flatMap { p in p.tabs.firstIndex { $0.id == p.selectedTabID } } ?? -1)"
            throw CheckFailure("\(error); the window's focus is on \(name) (\(owner)), active \(gtk_window_is_active(window.window)); \(selected)")
        }
    }

    func splitAxes(_ node: PaneNode) -> [PaneSplitAxis] {
        guard case .split(let split) = node else { return [] }
        return [split.axis] + splitAxes(split.first) + splitAxes(split.second)
    }

    func fractions(_ node: PaneNode) -> [CGFloat] {
        guard case .split(let split) = node else { return [] }
        return [split.fraction] + fractions(split.first) + fractions(split.second)
    }

    // MARK: Reading the widgets

    func xid(of window: UnsafeMutablePointer<GtkWindow>) -> UInt? {
        guard let surface = gtk_native_get_surface(OpaquePointer(window)), terminal_gdk_surface_is_x11(surface) != 0
        else { return nil }
        return gdk_x11_surface_get_xid(surface)
    }

    func descendants(of root: UnsafeMutablePointer<GtkWidget>, type: GType) -> [UnsafeMutablePointer<GtkWidget>] {
        var found: [UnsafeMutablePointer<GtkWidget>] = []
        func visit(_ widget: UnsafeMutablePointer<GtkWidget>) {
            if terminal_object_is_a(UnsafeMutableRawPointer(widget), type) != 0 { found.append(widget) }
            var child = gtk_widget_get_first_child(widget)
            while let current = child {
                visit(current)
                child = gtk_widget_get_next_sibling(current)
            }
        }
        visit(root)
        return found
    }

    func widgetLabels(in root: UnsafeMutablePointer<GtkWidget>) -> [String] {
        descendants(of: root, type: gtk_label_get_type()).map(Self.labelText)
    }

    static func labelText(_ label: UnsafeMutablePointer<GtkWidget>) -> String {
        gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) } ?? ""
    }

    private var sidebarSelection: OpaquePointer? {
        guard let list = descendants(of: window.sidebar.widget, type: gtk_list_view_get_type()).first else { return nil }
        return gtk_list_view_get_model(terminal_gtk_list_view(list))
    }

    func sidebarRowCount() -> Int {
        sidebarSelection.map { Int(g_list_model_get_n_items(terminal_g_list_model(UnsafeMutableRawPointer($0)))) } ?? -1
    }

    func sidebarSelectedIndex() -> Int? {
        guard let selection = sidebarSelection,
              terminal_object_is_a(UnsafeMutableRawPointer(selection), gtk_single_selection_get_type()) != 0
        else { return nil }
        let position = gtk_single_selection_get_selected(terminal_gtk_single_selection(UnsafeMutableRawPointer(selection)))
        return position == UInt32(GTK_INVALID_LIST_POSITION) ? nil : Int(position)
    }

    private var tabView: OpaquePointer? {
        adw_tab_bar_get_view(terminal_gtk_adw_tab_bar(UnsafeMutableRawPointer(window.tabs.tabBar)))
    }

    func tabBarPageCount() -> Int {
        tabView.map { Int(adw_tab_view_get_n_pages($0)) } ?? 0
    }

    func tabBarSelectedIndex() -> Int? {
        guard let tabView, let page = adw_tab_view_get_selected_page(tabView) else { return nil }
        return Int(adw_tab_view_get_page_position(tabView, page))
    }

    func adwFlapRevealed() -> Bool {
        adw_flap_get_reveal_flap(terminal_gtk_adw_flap(UnsafeMutableRawPointer(window.flapWidget))) != 0
    }

    /// The tabs view's stack: its first `GtkStack`.
    func tabsStack() -> UnsafeMutablePointer<GtkWidget> {
        descendants(of: window.tabs.widget, type: gtk_stack_get_type()).first ?? window.tabs.widget
    }

    func preferencesWindowCount() -> Int {
        let toplevels = gtk_window_list_toplevels()
        defer { g_list_free(toplevels) }
        var count = 0
        var node = toplevels
        while let current = node {
            if let data = current.pointee.data,
               terminal_object_is_a(data, adw_preferences_window_get_type()) != 0,
               gtk_widget_get_visible(terminal_gtk_widget(data)) != 0 {
                count += 1
            }
            node = current.pointee.next
        }
        return count
    }
}
