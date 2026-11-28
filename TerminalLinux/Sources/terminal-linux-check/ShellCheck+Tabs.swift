//
//  ShellCheck+Tabs.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import WorkspaceModel

nonisolated(unsafe) private var lastPress: (x: Int, y: Int)?

extension ShellCheck {
    /// The tab strip's macOS features, by real input in a project of the
    /// step's own, closed at the end so the steps after find the workspace
    /// as before: a split tab's pane count, a tab dragged off the strip and
    /// dropped on a pane to merge into its split — its terminal still
    /// running — and the drags that must change nothing; a file tab's
    /// Reveal in File Manager and Copy Absolute Path; and the Ctrl+Tab
    /// switcher's cards, with a live terminal's text on its tile.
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

        // A split tab: its strip title carries the count.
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
            stripTitle(of: second, in: project)?.hasSuffix("\u{25EB}\u{2009}2") == true
        }
        expect(
            stripTitle(of: first, in: project)?.contains("\u{25EB}") == false,
            "a split tab's strip title ends with the pane count (\(stripTitle(of: second, in: project) ?? "")); a single pane's has none"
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

        activate("select-tab-2")
        try await until("the split tab") { project.selectedTabID == second.id }
        try await untilGTKFocus(on: second)
        try await shoot("tab-pane-count")

        // Where the drags go: the right half of the split's right pane, and
        // the sidebar, where nothing takes a tab.
        try await placeAndFocusWindow()
        let targetWidget = try unwrap(surface(session(in: target))?.pane.drawingArea, "the right pane's terminal")
        let width = Double(gtk_widget_get_width(targetWidget))
        let height = Double(gtk_widget_get_height(targetWidget))
        let drop = try unwrap(rootPoint(targetWidget, width * 0.85, height / 2), "a point on the right pane's right edge")
        let sidebarPoint = try unwrap(rootCenter(of: window.sidebar.widget), "a point on the sidebar")
        let order = project.tabs.map(\.id)

        // Dropped where nothing takes it: the sidebar. (Escape is not tried:
        // XTest's key does not reach GTK's drag here — the strip's own
        // return of a cancelled drag is the unit tests'.)
        let again = try unwrap(rootCenter(of: try unwrap(stripLabel(of: first, in: project), "the first tab")), "it")
        try await dragTab(from: again, to: sidebarPoint, input: input) {
            try await self.untilPulledOut(2)
        }
        try await until("the tab to come back") { [self] in tabBarPageCount() == 3 }
        await settle(0.3)
        expect(
            project.tabs.map(\.id) == order && second.allPanes.count == 2 && stripMatchesModel(project),
            "a tab dropped where nothing takes it comes back where it was, once"
        )

        // Press on the third tab, pull it down out of the strip, and over
        // the right half of the split's right pane.
        activate("select-tab-2")
        try await until("the split tab") { project.selectedTabID == second.id }
        try await placeAndFocusWindow()
        let start = try unwrap(rootCenter(of: try unwrap(stripLabel(of: third, in: project), "the third tab")), "it")
        try await dragTab(from: start, to: drop, input: input) {
            try await self.untilPulledOut(2)
            self.expect(
                project.selectedTabID == second.id,
                "while a tab is pulled out of the strip, the tab that was showing shows, to drop it on"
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
            tabBarPageCount() == 2 && stripTitle(of: second, in: project)?.hasSuffix("\u{25EB}\u{2009}3") == true
        }
        expect(
            surface(dragged)?.pane.drawingArea == draggedWidget && surface(dragged)?.childPID == draggedPID
                && kill(draggedPID, 0) == 0,
            "the same terminal widget moved across, its shell still running (pid \(draggedPID))"
        )
        // libadwaita still asks for a window for the dragged page, which is
        // parked and unparked a turn later (`ProjectPages`): the terminal
        // must still draw once that has run, not only hold its text.
        await settle(0.3)
        let framesBefore = surface(dragged)?.pane.statistics.framesDrawn ?? 0
        try await run("echo STILL-$((6*7))", in: dragged, expecting: "STILL-42")
        expect(true, "and it still answers")
        try await until("the merged terminal to draw its answer") { [self] in
            (surface(dragged)?.pane.statistics.framesDrawn ?? 0) > framesBefore
        }
        expect(
            surface(dragged)?.childPID == draggedPID && gtk_widget_get_mapped(draggedWidget) != 0,
            "and draws it, mapped in its new tab, with the same shell (pid \(draggedPID)) after the parked page went"
        )
        try await shoot("tab-merged")

        // The strip still answers the pointer after the drop.
        let firstLabel = try unwrap(stripLabel(of: first, in: project), "the first tab in the strip")
        let firstCenter = try unwrap(rootCenter(of: firstLabel), "a point on the first tab")
        input.move(toRootX: firstCenter.x, y: firstCenter.y)
        await settle(0.1)
        input.click(1)
        try await until("a click to select the first tab") { project.selectedTabID == first.id }
        expect(true, "after the merge, a click on a tab selects it")

        try await fileTabMenu(in: project, input: input)
        try await switcherCards(in: project, merged: second, input: input)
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

    /// Waits for a tab to have left the strip, saying where things stand
    /// when it does not.
    private func untilPulledOut(_ pages: Int) async throws {
        do {
            try await until("the tab to leave the strip") { [self] in tabBarPageCount() == pages }
        } catch {
            let position = xid(of: window.window).flatMap { xid in input.map { $0.rootPosition(of: xid) } }
            var chain: [String] = []
            var picked = lastPress.flatMap { gtk_widget_pick(window.widget, Double($0.x), Double($0.y), GTK_PICK_DEFAULT) }
            while let widget = picked, chain.count < 6 {
                chain.append(String(cString: terminal_object_type_name(UnsafeMutableRawPointer(widget))))
                picked = gtk_widget_get_parent(widget)
            }
            throw CheckFailure(
                "\(error); the strip shows \(tabBarPageCount()) pages, selected \(String(describing: tabBarSelectedIndex())), "
                    + "the window is at \(String(describing: position)), the press at \(String(describing: lastPress)) on \(chain)"
            )
        }
    }

    /// Presses at `start`, pulls the pointer down out of the strip and on
    /// to `end` in steps, as a hand would, runs `during` with the tab in
    /// flight, and lets go unless `release` is false.
    private func dragTab(
        from start: (x: Int, y: Int), to end: (x: Int, y: Int), input: NestedInput, release: Bool = true,
        during: () async throws -> Void
    ) async throws {
        lastPress = start
        input.move(toRootX: start.x, y: start.y)
        await settle(0.1)
        input.button(1, down: true)
        await settle(0.1)
        // Down first, past libadwaita's threshold, which starts the drag.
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
        if release {
            input.button(1, down: false)
            await settle(0.3)
            await recrossWindow(input)
        }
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

    /// The strip title of `tab`'s page, read from the tab view.
    func stripTitle(of tab: PaneTab, in project: Project) -> String? {
        guard let view = adw_tab_bar_get_view(terminal_gtk_adw_tab_bar(UnsafeMutableRawPointer(window.tabs.tabBar))),
              let index = project.tabs.firstIndex(where: { $0 === tab }), index < adw_tab_view_get_n_pages(view),
              let page = adw_tab_view_get_nth_page(view, Int32(index)) else { return nil }
        return adw_tab_page_get_title(page).map { String(cString: $0) }
    }

    /// Whether the strip shows exactly the project's tabs, in its order:
    /// a page per tab, each once, titled as the model names it.
    private func stripMatchesModel(_ project: Project) -> Bool {
        guard let view = adw_tab_bar_get_view(terminal_gtk_adw_tab_bar(UnsafeMutableRawPointer(window.tabs.tabBar)))
        else { return false }
        let titles = (0..<adw_tab_view_get_n_pages(view)).compactMap {
            adw_tab_view_get_nth_page(view, $0).flatMap { adw_tab_page_get_title($0) }.map { String(cString: $0) }
        }
        let names = project.tabs.map { $0.customName ?? "" }
        return titles.count == names.count && zip(titles, names).allSatisfy { $0.hasPrefix($1) }
    }

    /// The label showing `tab`'s title in the strip.
    private func stripLabel(of tab: PaneTab, in project: Project) -> UnsafeMutablePointer<GtkWidget>? {
        guard let title = stripTitle(of: tab, in: project) else { return nil }
        return descendants(of: window.tabs.tabBar, type: gtk_label_get_type()).first {
            Self.labelText($0) == title && gtk_widget_get_mapped($0) != 0
        }
    }

    private func dropHighlightShown() -> Bool {
        descendants(of: window.tabs.widget, type: gtk_widget_get_type()).contains {
            gtk_widget_has_css_class($0, "terminal-pane-drop") != 0 && gtk_widget_get_mapped($0) != 0
        }
    }

    /// A shown menu item labelled `label`, in any of the app's windows.
    private func menuItem(_ label: String) -> UnsafeMutablePointer<GtkWidget>? {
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
