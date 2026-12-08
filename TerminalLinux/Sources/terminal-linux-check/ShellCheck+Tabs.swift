//
//  ShellCheck+Tabs.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import WorkspaceModel

extension ShellCheck {
    /// The tab strip's macOS features, by real input in a project of the
    /// step's own, closed at the end so the steps after find the workspace
    /// as before: a split tab's pane count; a click selecting a tab; a tab
    /// dragged along the strip reordering it; Rename… from its menu, typed
    /// into the field in the tab; a tab dragged off the strip and dropped
    /// on a pane to merge into its split — its terminal still running — and
    /// the drop that must change nothing; a file tab's Reveal in File
    /// Manager and Copy Absolute Path; and the Ctrl+Tab switcher's cards,
    /// with a live terminal's text on its tile.
    func tabFeatures() async throws {
        let input = try unwrap(input, "the injector")
        let home = try unwrap(workspace.selectedProject, "the selected project")
        let projects = workspace.projects.count
        activate("new-project")
        try await until("a project for the tab steps") { [self] in workspace.projects.count == projects + 1 }
        let project = try unwrap(workspace.selectedProject, "the new project")
        project.rename(to: "tabs")
        try await untilPrompt(project.selectedSession, "its first prompt")
        do {
            try await tabSteps(in: project, input: input)
        } catch {
            // Whatever was in flight is let go of, and the project goes, so
            // the steps after start where they expect.
            input.button(1, down: false)
            input.key(Keysym.controlL, down: false)
            input.tap(Keysym.escape)
            await settle(0.5)
            await recrossWindow(input)
            workspace.close(project)
            workspace.select(projectID: home.id)
            throw error
        }
        workspace.close(project)
        workspace.select(projectID: home.id)
        try await until("the project before") { [self] in workspace.selectedProject === home }
    }

    private func tabSteps(in project: Project, input: NestedInput) async throws {
        let first = try unwrap(project.selectedTab, "its first tab")
        // Named, so each tab's label in the strip is its own: terminals in
        // the same directory share a title.
        first.rename(to: "alpha")

        // A split tab: its strip tab carries the count.
        activate("new-session")
        try await until("a second tab") { project.tabs.count == 2 }
        let second = try unwrap(project.selectedTab, "the second tab")
        second.rename(to: "beta")
        try await untilPrompt(project.selectedSession, "the second tab's prompt")
        try await run("echo LEFT-$((20+1))", in: project.selectedSession, expecting: "LEFT-21")
        activate("split-right")
        try await until("a split") { second.allPanes.count == 2 }
        let target = try unwrap(second.allPanes.last, "the right pane")
        try await untilPrompt(session(in: target), "the right pane's prompt")
        try await until("the strip to count the split's panes") { [self] in
            window.tabs.stripTab(second.id)?.paneCount == 2
        }
        expect(
            window.tabs.stripTab(first.id)?.paneCount == 1 && stripTitle(of: second, in: project) == "beta",
            "a split tab shows its pane count beside its title; a single pane's shows none"
        )

        // A third tab to drag, its terminal in the middle of something.
        activate("new-session")
        try await until("a third tab") { project.tabs.count == 3 }
        let third = try unwrap(project.selectedTab, "the third tab")
        third.rename(to: "gamma")
        let dragged = try unwrap(project.selectedSession, "its terminal")
        try await untilPrompt(dragged, "the third tab's prompt")
        try await run("echo DRAGGED-$((40+2))", in: dragged, expecting: "DRAGGED-42")
        let draggedPID = try unwrap(surface(dragged)?.childPID, "its shell")
        let draggedWidget = try unwrap(surface(dragged)?.pane.drawingArea, "its terminal widget")
        try await until("the strip to show the three") { [self] in stripMatchesModel(project) }
        try await shoot("tab-strip")

        // A click on a tab selects it.
        try await placeAndFocusWindow()
        try await clickTab(second, in: project, input: input)
        try await until("a click to select the split tab") { project.selectedTabID == second.id }
        try await untilGTKFocus(on: second)
        expect(true, "a click on a tab selects it")
        try await shoot("tab-pane-count")

        // Dragged along the strip, a tab takes the place of each tab the
        // pointer crosses; the selection stays where it was.
        let alphaStart = try unwrap(rootCenter(of: try unwrap(stripLabel(of: first, in: project), "alpha")), "alpha")
        let gammaCenter = try unwrap(rootCenter(of: try unwrap(stripLabel(of: third, in: project), "gamma")), "gamma")
        try await dragAlongStrip(from: alphaStart, to: (gammaCenter.x + 30, gammaCenter.y), input: input)
        try await until("alpha to move to the end") { project.tabs.map(\.id) == [second.id, third.id, first.id] }
        try await until("the strip to follow") { [self] in stripMatchesModel(project) }
        expect(project.selectedTabID == second.id, "a tab dragged along the strip reorders it, and the selection stays")
        let alphaNow = try unwrap(rootCenter(of: try unwrap(stripLabel(of: first, in: project), "alpha")), "alpha")
        let betaNow = try unwrap(rootCenter(of: try unwrap(stripLabel(of: second, in: project), "beta")), "beta")
        try await dragAlongStrip(from: alphaNow, to: (betaNow.x - 40, betaNow.y), input: input)
        try await until("alpha back at the start") { project.tabs.map(\.id) == [first.id, second.id, third.id] }
        try await until("the strip to follow") { [self] in stripMatchesModel(project) }
        expect(true, "and dragged back, it returns to the start")

        // Rename… from the tab's menu: the field takes the title's place in
        // the tab, holding the name, and the keyboard.
        try await openTabMenu(on: third, in: project, input: input)
        try await chooseMenuItem("Rename…", input: input)
        try await until("the rename field in the tab") { [self] in window.tabs.stripTab(third.id)?.isRenaming == true }
        do {
            try await until("the keyboard in the field") { [self] in
                window.tabs.stripTab(third.id).map { isFocus(inside: $0.renameField) } == true
            }
        } catch {
            let focus = focusedWidget().map { String(cString: terminal_object_type_name(UnsafeMutableRawPointer($0))) }
            throw CheckFailure("\(error); the focus is on \(focus ?? "nothing"), the window active: \(gtk_window_is_active(window.window))")
        }
        expect(true, "Rename… puts a field holding the keyboard in the tab itself")
        try await shoot("tab-rename-field", focus: false)
        input.type("delta")
        input.tap(Keysym.returnKey)
        try await until("the new name") { third.customName == "delta" }
        try await until("the strip to show it") { [self] in
            stripTitle(of: third, in: project) == "delta" && window.tabs.stripTab(third.id)?.isRenaming == false
        }
        expect(true, "typing a name and Return renames the tab")
        // The content area, below the header the strip sits in.
        try await until("the keyboard back in the terminal") { [self] in isFocus(inside: window.tabs.widget) }
        expect(true, "and the keyboard goes back to the shown tab")
        // Escape leaves the name as it was.
        try await openTabMenu(on: third, in: project, input: input)
        try await chooseMenuItem("Rename…", input: input)
        try await until("the rename field again") { [self] in window.tabs.stripTab(third.id)?.isRenaming == true }
        input.type("nope")
        input.tap(Keysym.escape)
        try await until("the field to go") { [self] in window.tabs.stripTab(third.id)?.isRenaming == false }
        expect(third.customName == "delta", "Escape leaves the name as it was")
        third.rename(to: "gamma")

        try await projectRowRename(of: project, input: input)

        // Where the drags go: the right half of the split's right pane, and
        // the sidebar, where nothing takes a tab.
        try await placeAndFocusWindow()
        let targetWidget = try unwrap(surface(session(in: target))?.pane.drawingArea, "the right pane's terminal")
        let width = Double(gtk_widget_get_width(targetWidget))
        let height = Double(gtk_widget_get_height(targetWidget))
        let drop = try unwrap(rootPoint(targetWidget, width * 0.85, height / 2), "a point on the right pane's right edge")
        let sidebarPoint = try unwrap(rootCenter(of: window.sidebar.widget), "a point on the sidebar")
        let order = project.tabs.map(\.id)

        // Dropped where nothing takes it: the sidebar.
        let again = try unwrap(rootCenter(of: try unwrap(stripLabel(of: first, in: project), "the first tab")), "it")
        try await dragTab(from: again, to: sidebarPoint, input: input) {
            self.expect(
                self.window.tabs.stripTab(first.id).map { gtk_widget_has_css_class($0.widget, "dragging") != 0 } == true,
                "a tab being dragged dims in the strip"
            )
        }
        await settle(0.3)
        expect(
            project.tabs.map(\.id) == order && second.allPanes.count == 2 && stripMatchesModel(project)
                && project.selectedTabID == second.id,
            "a tab dropped where nothing takes it stays where it was"
        )

        // Press on the third tab, pull it down out of the strip, and over
        // the right half of the split's right pane.
        try await placeAndFocusWindow()
        let start = try unwrap(rootCenter(of: try unwrap(stripLabel(of: third, in: project), "the third tab")), "it")
        try await dragTab(from: start, to: drop, input: input) {
            self.expect(
                project.selectedTabID == second.id,
                "while a tab is dragged, the tab that was showing shows, to drop it on"
            )
            try await self.until("the drop zone to highlight") { [self] in dropHighlightShown() }
            self.expect(true, "over a pane, the half it would split highlights")
            try await self.shoot("tab-merge-drop-zone", focus: false)
        }
        try await until("the tab to merge") { project.tabs.count == 2 && second.allPanes.count == 3 }
        expect(
            !project.tabs.contains { $0.id == third.id } && project.selectedTabID == second.id,
            "dropped on a pane, the tab merges into that tab's split and leaves the strip"
        )
        let placed = second.layout.geometry(in: CGRect(x: 0, y: 0, width: 1000, height: 1000), gap: 0).panes
        let droppedFrame = placed.first { session(in: $0.pane) === dragged }?.frame
        let targetFrame = placed.first { $0.pane.id == target.id }?.frame
        expect(
            droppedFrame != nil && targetFrame != nil && droppedFrame!.minX >= targetFrame!.maxX - 0.5,
            "on the right of the pane it was dropped on, the edge the pointer was nearest"
        )
        try await until("the strip to follow") { [self] in
            tabBarPageCount() == 2 && window.tabs.stripTab(second.id)?.paneCount == 3
        }
        expect(
            surface(dragged)?.pane.drawingArea == draggedWidget && surface(dragged)?.childPID == draggedPID
                && kill(draggedPID, 0) == 0,
            "the same terminal widget moved across, its shell still running (pid \(draggedPID))"
        )
        await settle(0.3)
        let framesBefore = surface(dragged)?.pane.statistics.framesDrawn ?? 0
        try await run("echo STILL-$((6*7))", in: dragged, expecting: "STILL-42")
        expect(true, "and it still answers")
        try await until("the merged terminal to draw its answer") { [self] in
            (surface(dragged)?.pane.statistics.framesDrawn ?? 0) > framesBefore
        }
        expect(
            surface(dragged)?.childPID == draggedPID && gtk_widget_get_mapped(draggedWidget) != 0,
            "and draws it, mapped in its new tab, with the same shell (pid \(draggedPID))"
        )
        try await shoot("tab-merged")

        // The strip still answers the pointer after the drop.
        try await clickTab(first, in: project, input: input)
        try await until("a click to select the first tab") { project.selectedTabID == first.id }
        expect(true, "after the merge, a click on a tab selects it")

        try await fileTabMenu(in: project, input: input)
        try await switcherCards(in: project, merged: second, input: input)
    }

    private func clickTab(_ tab: PaneTab, in project: Project, input: NestedInput) async throws {
        let label = try unwrap(stripLabel(of: tab, in: project), "\(tab.customName ?? "the") tab in the strip")
        let point = try unwrap(rootCenter(of: label), "a point on it")
        input.move(toRootX: point.x, y: point.y)
        await settle(0.1)
        input.click(1)
    }

    private func openTabMenu(on tab: PaneTab, in project: Project, input: NestedInput) async throws {
        try await placeAndFocusWindow()
        let label = try unwrap(stripLabel(of: tab, in: project), "the tab in the strip")
        let point = try unwrap(rootCenter(of: label), "a point on it")
        input.move(toRootX: point.x, y: point.y)
        await settle(0.1)
        input.click(3)
    }

    func chooseMenuItem(_ item: String, input: NestedInput) async throws {
        try await until("the menu") { [self] in menuItem(item) != nil }
        let entry = try unwrap(menuItem(item), "\(item) in the menu")
        let at = try unwrap(rootCenter(of: entry), "a point on it")
        input.move(toRootX: at.x, y: at.y)
        await settle(0.1)
        input.click(1)
    }

    /// Rename… from a project row's menu in the sidebar: the field takes the
    /// name's place and holds the keyboard once the menu has gone, and what
    /// is typed there names the project.
    private func projectRowRename(of project: Project, input: NestedInput) async throws {
        try await placeAndFocusWindow()
        let name = try unwrap(sidebarLabel(project.name), "the project's row in the sidebar")
        let point = try unwrap(rootCenter(of: name), "a point on it")
        input.move(toRootX: point.x, y: point.y)
        await settle(0.1)
        input.click(3)
        try await chooseMenuItem("Rename…", input: input)
        try await renameField(in: window.sidebar.widget, "the project's row")
        expect(true, "Rename… on a project row puts a field holding the keyboard in the row")
        input.type("renamed")
        input.tap(Keysym.returnKey)
        try await until("the project's new name") { project.customName == "renamed" }
        expect(true, "typing a name and Return renames the project")
        project.rename(to: "tabs")
    }

    private func sidebarLabel(_ text: String) -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: window.sidebar.widget, type: gtk_label_get_type()).first {
            Self.labelText($0) == text && gtk_widget_get_mapped($0) != 0
                && gtk_widget_is_ancestor($0, window.sidebar.agentsWidget) == 0
        }
    }

    /// Waits for a rename field shown under `root` and holding the
    /// keyboard, and for it to still be there a moment later: a field that
    /// opens while its menu closes loses the keyboard and goes at once.
    func renameField(in root: UnsafeMutablePointer<GtkWidget>, _ what: String) async throws {
        func field() -> UnsafeMutablePointer<GtkWidget>? {
            descendants(of: root, type: gtk_entry_get_type()).first { gtk_widget_get_mapped($0) != 0 }
        }
        try await until("the rename field in \(what)") { field() != nil }
        await settle(0.3)
        do {
            try await until("the keyboard in the rename field in \(what)") { [self] in
                field().map { isFocus(inside: $0) } == true
            }
        } catch {
            let focus = focusedWidget().map { String(cString: terminal_object_type_name(UnsafeMutableRawPointer($0))) }
            throw CheckFailure("\(error); the field is \(field() == nil ? "gone" : "shown"), the focus on \(focus ?? "nothing")")
        }
    }

    /// Right-click on a file tab: Reveal in File Manager selects it in its
    /// folder (the recorder here), Copy Absolute Path puts its path on the
    /// nested server's clipboard.
    private func fileTabMenu(in project: Project, input: NestedInput) async throws {
        let path = "\(root)/work/tab-notes.txt"
        FileManager.default.createFile(atPath: path, contents: Data("notes\n".utf8))
        _ = project.openFile(path)
        try await until("the file's tab") { project.selectedTab?.focusedContent?.isFile == true }
        let fileTab = try unwrap(project.selectedTab, "the file's tab")
        try await until("the file's tab in the strip") { [self] in stripLabel(of: fileTab, in: project) != nil }

        for (item, check) in [
            // The menu's English labels: the check runs in English.
            ("Copy Absolute Path", { [self] in clipboardText() == path }),
            ("Reveal in File Manager", { [self] in recorder.revealedFiles.last?.path == path }),
        ] as [(String, () -> Bool)] {
            try await placeAndFocusWindow()
            let label = try unwrap(stripLabel(of: fileTab, in: project), "the file's tab in the strip")
            let point = try unwrap(rootCenter(of: label), "a point on it")
            input.move(toRootX: point.x, y: point.y)
            await settle(0.1)
            input.click(3)
            try await until("the tab menu") { [self] in menuItem(item) != nil }
            if item == "Copy Absolute Path" { try await shoot("tab-file-menu", focus: false) }
            let entry = try unwrap(menuItem(item), "\(item) in the menu")
            let at = try unwrap(rootCenter(of: entry), "a point on it")
            input.move(toRootX: at.x, y: at.y)
            await settle(0.1)
            input.click(1)
            try await until("\(item) to act", check)
            expect(true, "a file tab's menu: \(item)")
        }
        project.close(fileTab)
        try await until("the file's tab to close") { !project.tabs.contains { $0 === fileTab } }
    }

    /// Hold Control and press Tab: cards, each with its tab's layout and a
    /// live terminal's last lines; let go and it switches.
    private func switcherCards(in project: Project, merged: PaneTab, input: NestedInput) async throws {
        try await placeAndFocusWindow()
        activate("select-tab-1")
        try await until("the first tab") { project.selectedTabID == project.tabs.first?.id }
        try await untilGTKFocus(on: try unwrap(project.selectedTab, "the first tab"))
        input.key(Keysym.controlL, down: true)
        input.tap(Keysym.tab)
        do {
            try await until("the switcher's cards") { [self] in switcherCardCount() == 2 }
            try await until("a terminal's text on its tile") { [self] in
                switcherLabels().contains { $0.contains("STILL-42") }
            }
            expect(true, "Ctrl+Tab shows a card per tab, a terminal's tile showing its screen's last lines")
            try await shoot("tab-switcher-cards", focus: false)
        } catch {
            input.key(Keysym.controlL, down: false)
            throw error
        }
        input.key(Keysym.controlL, down: false)
        try await until("the switch") { project.selectedTabID == merged.id }
        expect(switcherCardCount() == 0, "letting go of Control switches to the highlighted card's tab")
    }

    // MARK: - Driving a tab drag

    /// Presses at `start`, pulls the pointer down out of the strip and on
    /// to `end` in steps, as a hand would, runs `during` with the tab in
    /// flight, and lets go.
    private func dragTab(
        from start: (x: Int, y: Int), to end: (x: Int, y: Int), input: NestedInput,
        during: () async throws -> Void
    ) async throws {
        input.move(toRootX: start.x, y: start.y)
        await settle(0.1)
        input.button(1, down: true)
        await settle(0.1)
        for step in 1...6 {
            input.move(toRootX: start.x + step, y: start.y + step * 25)
            await settle(0.05)
        }
        let from = (x: start.x + 6, y: start.y + 150)
        for step in 1...10 {
            input.move(toRootX: from.x + (end.x - from.x) * step / 10, y: from.y + (end.y - from.y) * step / 10)
            await settle(0.05)
        }
        await settle(0.3)
        do {
            try await during()
        } catch {
            input.button(1, down: false)
            throw error
        }
        input.button(1, down: false)
        await settle(0.3)
    }

    /// Presses at `start` and moves along the strip to `end` in small
    /// steps, then lets go.
    private func dragAlongStrip(from start: (x: Int, y: Int), to end: (x: Int, y: Int), input: NestedInput) async throws {
        input.move(toRootX: start.x, y: start.y)
        await settle(0.1)
        input.button(1, down: true)
        await settle(0.1)
        let steps = max(8, abs(end.x - start.x) / 8)
        for step in 1...steps {
            input.move(toRootX: start.x + (end.x - start.x) * step / steps, y: start.y + (end.y - start.y) * step / steps)
            await settle(0.03)
        }
        await settle(0.2)
        input.button(1, down: false)
        await settle(0.3)
    }

    /// Takes the pointer out of the window and back in. A drag holds the
    /// pointer, and GDK on X11 counts the pointer as gone from the window
    /// from the grab's crossing until an ordinary one: with no window
    /// manager, where a window whose keyboard focus reverted to the root is
    /// active only while it has the pointer, the steps after would find it
    /// inactive. A desktop's window manager gives the keyboard explicitly.
    func recrossWindow(_ input: NestedInput) async {
        input.move(toRootX: Int(gtk_widget_get_width(window.widget)) + 200, y: Int(gtk_widget_get_height(window.widget)) + 200)
        await settle(0.1)
        input.move(toRootX: 600, y: 400)
        await settle(0.1)
    }

    // MARK: - Reading the tab widgets

    /// The title `tab`'s tab shows in the strip.
    func stripTitle(of tab: PaneTab, in project: Project) -> String? {
        guard workspace.selectedProject === project else { return nil }
        return window.tabs.stripTab(tab.id)?.title
    }

    /// Whether the strip shows exactly the project's tabs, in its order:
    /// a tab each, once, titled as the model names it.
    private func stripMatchesModel(_ project: Project) -> Bool {
        let shown = window.tabs.stripTabs
        return shown.map(\.tabID) == project.tabs.map(\.id)
            && zip(shown, project.tabs).allSatisfy { shown, tab in
                // The title the model shows — a name, or the program's or
                // the file's — or none yet, "Untitled".
                tab.shownTitle.map { shown.title == $0 } ?? !shown.title.isEmpty
            }
    }

    /// The label showing `tab`'s title in the strip.
    private func stripLabel(of tab: PaneTab, in project: Project) -> UnsafeMutablePointer<GtkWidget>? {
        guard workspace.selectedProject === project, let shown = window.tabs.stripTab(tab.id),
              gtk_widget_get_mapped(shown.titleWidget) != 0 else { return nil }
        return shown.titleWidget
    }

    private func dropHighlightShown() -> Bool {
        descendants(of: window.tabs.widget, type: gtk_widget_get_type()).contains {
            gtk_widget_has_css_class($0, "terminal-pane-drop") != 0 && gtk_widget_get_mapped($0) != 0
        }
    }

    /// A shown menu item labelled `label`, in any of the app's windows.
    func menuItem(_ label: String) -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: window.widget, type: gtk_popover_menu_get_type())
            .filter { gtk_widget_get_mapped($0) != 0 }
            .flatMap { descendants(of: $0, type: gtk_label_get_type()) }
            .first { Self.labelText($0) == label && gtk_widget_get_mapped($0) != 0 }
    }

    private func switcherFlowBox() -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: window.tabs.widget, type: gtk_flow_box_get_type()).first {
            gtk_widget_has_css_class($0, "terminal-tab-switcher") != 0 && gtk_widget_get_mapped($0) != 0
        }
    }

    private func switcherCardCount() -> Int {
        switcherFlowBox().map { descendants(of: $0, type: gtk_flow_box_child_get_type()).count } ?? 0
    }

    private func switcherLabels() -> [String] {
        switcherFlowBox().map(widgetLabels(in:)) ?? []
    }

    /// The nested server's clipboard, when this process set it: its text.
    private func clipboardText() -> String? {
        guard let display = gtk_widget_get_display(window.widget),
              let provider = gdk_clipboard_get_content(gdk_display_get_clipboard(display)) else { return nil }
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        defer { g_value_unset(&value) }
        guard gdk_content_provider_get_value(provider, &value, nil) != 0, let text = g_value_get_string(&value)
        else { return nil }
        return String(cString: text)
    }
}
