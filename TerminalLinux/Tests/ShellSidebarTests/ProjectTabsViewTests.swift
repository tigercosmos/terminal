//
//  ProjectTabsViewTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellInterfaces
import TestScratch
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellSidebar

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct ProjectTabsViewTests {
    /// The tabs view in an unshown window, the tab bar above its content as
    /// the app's header would hold it.
    private func makeTabs(
        _ workspace: Workspace, _ contents: FakeContentFactory
    ) -> (ProjectTabsView, UnsafeMutablePointer<GtkWidget>) {
        let tabs = ProjectTabsView(workspace: workspace, makeTabContent: contents.factory)
        let column = Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.tabBar, tabs.widget])
        let window = host(column)
        drainMainLoop()
        return (tabs, window)
    }

    private func pages(_ tabs: ProjectTabsView, _ project: Project) throws -> ProjectPages {
        try #require(tabs.pages(for: project))
    }

    /// Tab order, read back from the strip.
    private func stripTabIDs(_ tabs: ProjectTabsView) -> [UUID] {
        tabs.stripTabs.map(\.tabID)
    }

    /// The tab the strip marks selected, when the page shown is its.
    private func selectedTabID(_ tabs: ProjectTabsView, _ pages: ProjectPages) -> UUID? {
        guard let selected = tabs.stripTabs.first(where: \.isSelected)?.tabID,
              pages.shownPage == pages.page(for: selected) else { return nil }
        return selected
    }

    private func title(_ tabs: ProjectTabsView, _ tabID: UUID) -> String? {
        tabs.stripTab(tabID)?.title
    }

    @Test func pagesFollowCreateCloseReorderRenameAndSelect() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let pages = try pages(tabs, project)

        #expect(stripTabIDs(tabs) == project.tabs.map(\.id))
        #expect(pages.children == project.tabs.map { contents.widget(for: $0.id)! })

        // Create: next to the selected tab, selected.
        project.newSession()
        project.newSession()
        project.select(index: 0)
        project.newSession()
        drainMainLoop()
        #expect(project.tabs.count == 4)
        #expect(stripTabIDs(tabs) == project.tabs.map(\.id))
        #expect(selectedTabID(tabs, pages) == project.selectedTabID)
        #expect(contents.made.count == 4, "one content per tab, made once")
        let childrenByTab = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, contents.widget(for: $0.id)!) })

        // Titles follow the model: the terminal's own title, then a name.
        let first = project.tabs[0]
        surfaces.setTitle("htop", of: first.sessions.first)
        drainMainLoop()
        #expect(title(tabs, first.id) == "htop")
        first.rename(to: "Monitor")
        drainMainLoop()
        #expect(title(tabs, first.id) == "Monitor")

        // Reorder: the strip follows, its tab widgets moved rather than
        // made again, and no page child is touched.
        let itemsBefore = Dictionary(uniqueKeysWithValues: tabs.stripTabs.map { ($0.tabID, $0.widget) })
        project.moveTab(project.tabs[3].id, to: project.tabs[0].id)
        drainMainLoop()
        #expect(stripTabIDs(tabs) == project.tabs.map(\.id))
        #expect(tabs.stripTabs.allSatisfy { itemsBefore[$0.tabID] == $0.widget })
        #expect(pages.children == project.tabs.map { childrenByTab[$0.id]! })

        // Select: the strip marks it and the stack shows its page.
        project.select(index: 3)
        drainMainLoop()
        #expect(selectedTabID(tabs, pages) == project.tabs[3].id)
        #expect(tabs.stripTabs.filter(\.isSelected).count == 1)

        // Close, model to view.
        let closing = project.tabs[3]
        let closingChild = try #require(contents.widget(for: closing.id))
        let watch = FinalizationWatch(closingChild)
        weak let closingContent = contents.content(for: closing.id)
        project.close(closing)
        drainMainLoop()
        #expect(stripTabIDs(tabs) == project.tabs.map(\.id))
        #expect(selectedTabID(tabs, pages) == project.selectedTabID)
        #expect(watch.isFinalized, "the page's child goes with the page")
        #expect(closingContent == nil, "and the view it owned with it")
        #expect(pages.children == project.tabs.map { childrenByTab[$0.id]! })
    }

    /// A tab's close button asks the model to close it; the strip and the
    /// pages remove nothing themselves, and follow once the model has.
    @Test func closingFromTheStripGoesThroughTheModel() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        project.newSession()
        project.newSession()
        drainMainLoop()
        let pages = try pages(tabs, project)
        let target = project.tabs[1]

        let item = try #require(tabs.strip.items[target.id])
        // What a click on it ends in.
        terminal_button_emit_clicked(terminal_gtk_button(item.closeButton))
        #expect(!project.tabs.contains { $0 === target }, "the model closed it")
        #expect(pages.children.count == 2 && pages.page(for: target.id) != nil, "the page waits for the model's render")
        drainMainLoop()
        #expect(pages.page(for: target.id) == nil)
        #expect(stripTabIDs(tabs) == project.tabs.map(\.id))

        // The last tab closing leaves the project open and empty, as on
        // macOS, showing "No open sessions".
        project.closeAll()
        drainMainLoop()
        #expect(tabs.stripTabs.isEmpty)
        #expect(gtk_widget_get_visible(pages.emptyState) != 0)
        #expect(gtk_widget_get_visible(pages.stack) == 0)
        #expect(workspace.projects.count == 1)
    }

    @Test func switchingProjectsKeepsEveryPageAndChild() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let (one, two) = (workspace.projects[0], workspace.projects[1])
        one.newSession()
        two.newSession()
        drainMainLoop()
        let pagesOne = try pages(tabs, one)
        let pagesTwo = try pages(tabs, two)
        let childrenOne = pagesOne.children
        let childrenTwo = pagesTwo.children
        let made = contents.made.count

        #expect(gtk_stack_get_visible_child(terminal_gtk_stack(tabs.stack)) == pagesTwo.container)
        #expect(stripTabIDs(tabs) == two.tabs.map(\.id))

        for project in [one, two, one] {
            workspace.select(projectID: project.id)
            drainMainLoop()
            let pages = try self.pages(tabs, project)
            #expect(gtk_stack_get_visible_child(terminal_gtk_stack(tabs.stack)) == pages.container)
            #expect(stripTabIDs(tabs) == project.tabs.map(\.id))
        }
        #expect(contents.made.count == made, "no tab content was made again")
        #expect(pagesOne.children == childrenOne)
        #expect(pagesTwo.children == childrenTwo)
        for child in childrenOne + childrenTwo {
            #expect(gtk_widget_get_parent(child) != nil, "never unparented")
        }

        // Closing a project drops its pages and every child in them.
        let watches = childrenTwo.map { FinalizationWatch($0) }
        workspace.close(two)
        drainMainLoop()
        #expect(tabs.pages(for: two) == nil)
        #expect(watches.allSatisfy { $0.isFinalized })
        #expect(pagesOne.children == childrenOne)

        // No projects: the strip is empty and the content offers a new one.
        workspace.close(one)
        drainMainLoop()
        #expect(tabs.stripTabs.isEmpty)
        #expect(gtk_stack_get_visible_child(terminal_gtk_stack(tabs.stack)) == tabs.noProjects)
        #expect(gtk_widget_get_sensitive(tabs.newSessionButton) == 0)
    }

    /// Neither the strip nor the pages bind a key of their own in managed
    /// or global scope, which would fire with a terminal focused: the
    /// command table owns the tab keys, and libadwaita's tab view would
    /// otherwise have bound its own: Ctrl+Tab, Ctrl+PageUp/PageDown and
    /// Alt+digits.
    @Test func theStripAndPagesBindNoKeys() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        workspace.projects[0].newSession()
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        // The fake contents bind nothing, so whatever is found is ours.
        let local = GTK_SHORTCUT_SCOPE_LOCAL.rawValue
        for project in workspace.projects {
            let pages = try pages(tabs, project)
            #expect(shortcutTriggers(under: pages.container).allSatisfy { $0.hasPrefix("\(local):") })
        }
        let stripTriggers = shortcutTriggers(under: tabs.tabBar)
        #expect(stripTriggers.allSatisfy { $0.hasPrefix("\(local):") }, "\(stripTriggers)")
    }

    // MARK: - Dragging along the strip

    /// The tab the dragged one takes the place of, from the tabs' widths in
    /// the model's order: the one under the pointer, but only once the
    /// pointer would still be over the dragged tab after the move — so a
    /// narrow tab and a wide one never trade places on every motion.
    @Test func aDraggedTabTakesThePlaceOfTheTabUnderThePointer() {
        let (a, b, c) = (UUID(), UUID(), UUID())
        let widths: [UUID: CGFloat] = [a: 60, b: 200, c: 80]
        let spacing = CGFloat(TabStripStyle.spacing)
        func target(_ id: UUID, at x: CGFloat, in ids: [UUID]) -> UUID? {
            TabStrip.reorderTarget(for: id, at: x, in: ids, width: { widths[$0]! })
        }
        #expect(TabStrip.index(at: 10, in: [a, b, c], width: { widths[$0]! }) == 0)
        #expect(TabStrip.index(at: 60 + spacing + 5, in: [a, b, c], width: { widths[$0]! }) == 1)
        #expect(TabStrip.index(at: 60 + spacing / 2, in: [a, b, c], width: { widths[$0]! }) == nil, "the gap is no tab")

        // Narrow a over wide b: the pointer has entered b, but after a swap
        // it would be over b again — wait.
        #expect(target(a, at: 60 + spacing + 10, in: [a, b, c]) == nil)
        // Far enough into b that a, moved there, would be under it.
        #expect(target(a, at: 200 + spacing + 10, in: [a, b, c]) == b)
        // Wide b over narrow c: c's place, once b would cover the pointer.
        #expect(target(b, at: 60 + spacing + 200 + spacing + 40, in: [a, b, c]) == c)
        // Over itself, or past the end: nothing.
        #expect(target(b, at: 60 + spacing + 50, in: [a, b, c]) == nil)
        #expect(target(a, at: 5_000, in: [a, b, c]) == nil)
    }

    @Test func tabMenuItemsAndEnabledStates() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let only = project.tabs[0]
        func menu(_ tab: PaneTab) -> [(label: String, action: String)] {
            let model = Menus.make(tabs.tabMenuItems(for: tab))
            defer { g_object_unref(UnsafeMutableRawPointer(model)) }
            return menuItems(model)
        }

        // What the strip does before it shows a tab's menu.
        tabs.prepareMenu(for: only.id)
        #expect(menu(only).map(\.label) == [
            "Rename…", "Close", "Close Others", "Close Tabs to the Right", "Close Files", "Close Diffs", "Close All",
        ])
        #expect(menu(only).map(\.action) == [
            "tab.rename", "tab.close", "tab.close-others", "tab.close-to-right", "tab.close-files",
            "tab.close-diffs", "tab.close-all",
        ])
        let actions = tabs.tabActions!
        #expect(actions.isEnabled("close"))
        #expect(!actions.isEnabled("close-others"), "one tab: nothing else to close")
        #expect(!actions.isEnabled("close-to-right"), "the last tab has nothing to its right")
        #expect(!actions.isEnabled("close-files"))
        #expect(!actions.isEnabled("close-diffs"))
        #expect(actions.isEnabled("close-all"))

        project.newSession()
        project.newSession()
        only.rename(to: "First")
        drainMainLoop()
        tabs.prepareMenu(for: only.id)
        #expect(menu(only).map(\.label).prefix(2) == ["Rename…", "Use Automatic Title"])
        #expect(actions.isEnabled("close-others"))
        #expect(actions.isEnabled("close-to-right"))
        #expect(actions.isEnabled("automatic-title"))

        // Activated the way the menu's items are: by name, from the bar.
        #expect(Widgets.activateAction(tabs.tabBar, "tab.automatic-title"))
        #expect(only.customName == nil)
        #expect(Widgets.activateAction(tabs.tabBar, "tab.close-to-right"))
        #expect(project.tabs.map(\.id) == [only.id])
        drainMainLoop()
        #expect(stripTabIDs(tabs) == [only.id])

        project.newSession()
        project.newSession()
        drainMainLoop()
        let middle = project.tabs[1]
        tabs.prepareMenu(for: middle.id)
        #expect(Widgets.activateAction(tabs.tabBar, "tab.close-others"))
        #expect(project.tabs.map(\.id) == [middle.id])
        drainMainLoop()
        tabs.prepareMenu(for: middle.id)
        #expect(Widgets.activateAction(tabs.tabBar, "tab.close"))
        #expect(project.tabs.isEmpty)
        drainMainLoop()
        #expect(tabs.stripTabs.isEmpty)
    }

    @Test func renameFromTheMenu() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let tab = project.tabs[0]

        // From the menu: the field opens in the tab once the menu has gone —
        // on the next turn, after GTK gives the keyboard back from the menu.
        tabs.prepareMenu(for: tab.id)
        #expect(Widgets.activateAction(tabs.tabBar, "tab.rename"))
        #expect(tabs.renamingTabID == nil, "not while the menu is closing")
        drainMainLoop()
        #expect(tabs.renamingTabID == tab.id)
        #expect(tabs.stripTab(tab.id)?.isRenaming == true, "the field stands in the tab, in the title's place")
        let entry = try #require(tabs.renameEntry)
        #expect(gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } == tab.displayTitle)

        gtk_editable_set_text(terminal_gtk_editable(entry), "Server")
        pressReturn(entry)
        #expect(tab.customName == "Server")
        #expect(tabs.renamingTabID == nil)
        #expect(tabs.stripTab(tab.id)?.isRenaming == false)
        drainMainLoop()
        #expect(title(tabs, tab.id) == "Server")

        // Escape cancels.
        tabs.beginRename(of: tab)
        gtk_editable_set_text(terminal_gtk_editable(entry), "Other")
        tabs.endRename(apply: false)
        #expect(tab.customName == "Server")
    }

    /// Selecting another project while a tab's name is being typed takes
    /// the field away, and that commits, as losing the field any other way
    /// does — Alt+2 mid-rename must not throw the typing away.
    @Test func switchingProjectsMidRenameCommitsIt() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let (one, two) = (workspace.projects[0], workspace.projects[1])
        one.newSession()
        workspace.select(projectID: one.id)
        drainMainLoop()
        tabs.beginRename(of: one.tabs[0])
        let entry = try #require(tabs.renameEntry)
        #expect(tabs.renamingTabID == one.tabs[0].id)

        gtk_editable_set_text(terminal_gtk_editable(entry), "Typed")
        workspace.select(projectID: two.id)
        drainMainLoop()
        #expect(tabs.renamingTabID == nil)
        #expect(one.tabs[0].customName == "Typed")

        // The tab closing mid-rename ends it, applying to nothing.
        let closing = one.tabs[1]
        workspace.select(projectID: one.id)
        drainMainLoop()
        tabs.beginRename(of: closing)
        gtk_editable_set_text(terminal_gtk_editable(try #require(tabs.renameEntry)), "Gone")
        one.close(closing)
        drainMainLoop()
        #expect(tabs.renamingTabID == nil)
        #expect(one.tabs.allSatisfy { $0.customName != "Gone" })
    }

    @Test func ctrlTabWalksTabsByRecencyAndCommitsOnRelease() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        project.newSession()
        project.newSession()
        let (a, b, c) = (project.tabs[0], project.tabs[1], project.tabs[2])
        for (tab, name) in [(a, "a"), (b, "b"), (c, "c")] { surfaces.setTitle(name, of: tab.sessions.first) }
        // Used in the order c, a, b: recency is b, a, c.
        project.select(tabID: a.id)
        project.select(tabID: b.id)
        drainMainLoop()
        #expect(project.tabsByRecency.map(\.id) == [b.id, a.id, c.id])

        let switcher = tabs.switcher
        var controlHeld = true
        switcher.isControlHeld = { controlHeld }
        let ctrlTab = try #require(Command.named(.tabSwitcher))
        let ctrlShiftTab = try #require(Command.named(.tabSwitcherPrevious))
        #expect(ctrlTab.isEnabled(in: workspace), "the view installed the hook")

        // First press opens on the previously used tab, listing by recency.
        ctrlTab.run(in: workspace)
        #expect(switcher.isOpen)
        #expect(switcher.highlightedTabID == a.id)
        #expect(switcher.cardTitles == ["b", "a", "c"])
        #expect(switcher.selectedCard == 1)
        #expect(project.selectedTabID == b.id, "nothing switches until Control is let go")

        // More presses walk on, wrapping; Shift walks back.
        ctrlTab.run(in: workspace)
        #expect(switcher.highlightedTabID == c.id)
        ctrlTab.run(in: workspace)
        #expect(switcher.highlightedTabID == b.id)
        ctrlShiftTab.run(in: workspace)
        #expect(switcher.highlightedTabID == c.id)
        #expect(switcher.selectedCard == 2)

        // Letting go of Control commits; the poll sees it.
        controlHeld = false
        try waitUntil { !switcher.isOpen }
        #expect(project.selectedTabID == c.id)
        drainMainLoop()
        let pages = try pages(tabs, project)
        #expect(selectedTabID(tabs, pages) == c.id)

        // Escape (or the window losing focus) cancels.
        controlHeld = true
        ctrlTab.run(in: workspace)
        #expect(switcher.highlightedTabID == b.id)
        switcher.cancel()
        #expect(!switcher.isOpen)
        #expect(project.selectedTabID == c.id)

        // Ctrl+Shift+Tab opens on the least recent tab.
        ctrlShiftTab.run(in: workspace)
        #expect(switcher.highlightedTabID == a.id)
        switcher.commit()
        #expect(project.selectedTabID == a.id)

        // A card click switches at once.
        ctrlTab.run(in: workspace)
        let flowBox = try #require(switcher.flowBox)
        let card = try #require(gtk_flow_box_get_child_at_index(terminal_gtk_flow_box(flowBox), 2))
        gtk_flow_box_select_child(terminal_gtk_flow_box(flowBox), card)
        emitChildActivated(flowBox, card)
        #expect(!switcher.isOpen)
        #expect(project.selectedTabID == project.tabsByRecency[0].id)

        // Without Control held — a tap, the palette — it toggles at once to
        // the previous tab, as one Ctrl+Tab does on macOS.
        controlHeld = false
        let before = project.selectedTabID
        let previous = project.tabsByRecency[1].id
        ctrlTab.run(in: workspace)
        #expect(!switcher.isOpen)
        #expect(project.selectedTabID == previous)
        ctrlTab.run(in: workspace)
        #expect(project.selectedTabID == before)

        // One tab: nothing to switch to, and the command is off with no tabs.
        project.closeOthers(project.tabs[0])
        controlHeld = true
        ctrlTab.run(in: workspace)
        #expect(!switcher.isOpen)
        project.closeAll()
        #expect(!ctrlTab.isEnabled(in: workspace))
    }

    /// A tab closing while the switcher is open leaves its list; the
    /// highlight never rests on a tab that is gone, and too few tabs left
    /// to switch between ends the switcher.
    @Test func theSwitcherFollowsTabsClosingWhileOpen() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        for _ in 0..<3 { project.newSession() }
        let (a, b, c, d) = (project.tabs[0], project.tabs[1], project.tabs[2], project.tabs[3])
        for (tab, name) in [(a, "a"), (b, "b"), (c, "c"), (d, "d")] { surfaces.setTitle(name, of: tab.sessions.first) }
        for tab in [d, c, b, a] { project.select(tabID: tab.id) }
        drainMainLoop()
        #expect(project.tabsByRecency.map(\.id) == [a.id, b.id, c.id, d.id])

        let switcher = tabs.switcher
        switcher.isControlHeld = { true }
        let ctrlTab = try #require(Command.named(.tabSwitcher))
        ctrlTab.run(in: workspace)
        #expect(switcher.cardTitles == ["a", "b", "c", "d"])
        #expect(switcher.highlightedTabID == b.id)

        // A tab other than the highlighted one closes: its row goes.
        project.close(d)
        drainMainLoop()
        #expect(switcher.isOpen)
        #expect(switcher.orderedTabIDs == [a.id, b.id, c.id])
        #expect(switcher.cardTitles == ["a", "b", "c"])
        #expect(switcher.highlightedTabID == b.id)
        #expect(switcher.selectedCard == 1)

        // The highlighted tab closes: the highlight takes the tab that took
        // its row, and a click on any row still names a live tab.
        project.close(b)
        drainMainLoop()
        #expect(switcher.cardTitles == ["a", "c"])
        #expect(switcher.highlightedTabID == c.id)
        #expect(switcher.selectedCard == 1)
        ctrlTab.run(in: workspace)
        #expect(switcher.highlightedTabID == a.id, "stepping walks the live tabs, without cancelling")
        ctrlTab.run(in: workspace)
        #expect(switcher.highlightedTabID == c.id)
        switcher.commit()
        #expect(project.selectedTabID == c.id)

        // Down to one tab: nothing to switch between.
        ctrlTab.run(in: workspace)
        #expect(switcher.isOpen)
        project.close(a)
        drainMainLoop()
        #expect(!switcher.isOpen)
        #expect(project.selectedTabID == c.id)
    }

    /// With both Control keys down, letting go of one keeps the switcher
    /// open: it commits once Control is no longer held at all.
    @Test func theSwitcherWaitsForEveryControlKey() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        project.newSession()
        drainMainLoop()
        let (first, second) = (project.tabs[0], project.tabs[1])
        #expect(project.selectedTabID == second.id)

        let switcher = tabs.switcher
        var controlHeld = true
        switcher.isControlHeld = { controlHeld }
        Command.named(.tabSwitcher)?.run(in: workspace)
        #expect(switcher.isOpen)
        let keys = try #require(switcher.windowKeys)
        // Held here too: a commit takes the controller off the window.
        g_object_ref(UnsafeMutableRawPointer(keys))
        defer { g_object_unref(UnsafeMutableRawPointer(keys)) }

        // Left Control goes up; right Control is still down.
        emitKeyReleased(keys, keyval: UInt32(GDK_KEY_Control_L), state: GDK_CONTROL_MASK)
        drainMainLoop()
        #expect(switcher.isOpen, "Control is still held")
        #expect(project.selectedTabID == second.id)

        // Right Control goes up too.
        controlHeld = false
        emitKeyReleased(keys, keyval: UInt32(GDK_KEY_Control_R), state: GDK_CONTROL_MASK)
        #expect(!switcher.isOpen)
        #expect(project.selectedTabID == first.id)
    }

    /// The tabs view going while the switcher is open, the window staying:
    /// the switcher takes its key controller back off the window.
    @Test func theSwitcherLeavesNothingOnTheWindow() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        workspace.selectedProject?.newSession()
        let contents = FakeContentFactory()
        let window = gtk_window_new()!
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        func controllerCount() -> UInt32 {
            let controllers = gtk_widget_observe_controllers(window)!
            defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
            return g_list_model_get_n_items(controllers)
        }
        let before = controllerCount()
        weak var weakTabs: ProjectTabsView?
        do {
            let tabs = ProjectTabsView(workspace: workspace, makeTabContent: contents.factory)
            weakTabs = tabs
            let column = Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.tabBar, tabs.widget])
            gtk_window_set_child(terminal_gtk_window(window), column)
            allocate(window, column)
            drainMainLoop()
            tabs.switcher.isControlHeld = { true }
            Command.named(.tabSwitcher)?.run(in: workspace)
            #expect(tabs.switcher.isOpen)
            #expect(controllerCount() == before + 1, "the switcher watches the window's keys")
        }
        gtk_window_set_child(terminal_gtk_window(window), nil)
        drainMainLoop()
        #expect(weakTabs == nil)
        #expect(controllerCount() == before)
    }

    /// A terminal's title, or a file's path, is shown in the tab's tooltip
    /// as plain text: styled tags and broken markup read back literally.
    @Test func tabTooltipsShowTitlesLiterally() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let tab = project.tabs[0]

        for title in ["<b>x</b>", "<foo", "a & b", #"<span size="100000000">Alert</span>"#] {
            surfaces.setTitle(title, of: tab.sessions.first)
            drainMainLoop()
            #expect(self.title(tabs, tab.id) == title, "the title is plain text")
            #expect(tabs.stripTab(tab.id)?.tooltip == title, "and so is the tooltip")
        }
    }

    /// A terminal title of fifty lines keeps the strip one line tall.
    @Test func aManyLineTitleKeepsTheStripOneLineTall() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let tab = try #require(workspace.selectedProject?.tabs.first)
        func height() -> Int32 {
            var minimum: Int32 = 0
            var natural: Int32 = 0
            gtk_widget_measure(tabs.tabBar, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
            return natural
        }
        surfaces.setTitle("one line", of: tab.sessions.first)
        drainMainLoop()
        let oneLine = height()

        for separator in ["\n", "\u{2028}", "\u{2029}", "\r"] {
            surfaces.setTitle((1...50).map { "line \($0)" }.joined(separator: separator), of: tab.sessions.first)
            drainMainLoop()
            #expect(tab.displayTitle?.contains("line 50") == true)
            #expect(height() == oneLine, "\(separator.unicodeScalars.map(\.value))")
        }
    }

    /// A program's title and the user's name for a tab reach the strip, its
    /// tooltip, the switcher's card and its terminal tile as every label
    /// shows a title (`ShownTitle`): a bidirectional override is a visible
    /// U+FFFD, an emoji keeps its joiners and selectors, and a title of
    /// megabytes is cut to a line. The model, and the rename field that
    /// edits it, keep the real string.
    @Test func titlesAreShownNeverRaw() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let tab = project.tabs[0]
        let session = try #require(tab.sessions.first)
        func tooltipText() -> String? { tabs.stripTab(tab.id)?.tooltip }

        surfaces.setTitle("ab\u{202E}cd", of: session)
        drainMainLoop()
        #expect(title(tabs, tab.id) == "ab\u{FFFD}cd")
        #expect(tooltipText() == "ab\u{FFFD}cd")
        #expect(TabCard(tab: tab, index: 0).title == "ab\u{FFFD}cd")
        let tile = PanePreview(content: try #require(tab.focusedContent), terminalText: nil)
        #expect(labels(in: tile.widget).map(labelText).contains("ab\u{FFFD}cd"))
        #expect(session.title == "ab\u{202E}cd" && tab.displayTitle == "ab\u{202E}cd", "the model keeps the real title")

        let emoji = "deploy ✔️ 👨‍👩‍👧 1️⃣"
        surfaces.setTitle(emoji, of: session)
        drainMainLoop()
        #expect(title(tabs, tab.id) == emoji)

        surfaces.setTitle(String(repeating: "x", count: 1_000_000), of: session)
        drainMainLoop()
        let long = try #require(title(tabs, tab.id))
        #expect(long.unicodeScalars.count == ShownTitle.maximumScalars && long.hasSuffix("…"))

        // Inside the name: a rename trims whitespace at its ends, which
        // can take a zero width space there.
        tab.rename(to: "mine\u{202E}\u{200B}tab")
        drainMainLoop()
        #expect(title(tabs, tab.id) == "mine\u{FFFD}\u{FFFD}tab")
        tabs.beginRename(of: tab)
        let entry = try #require(tabs.renameEntry)
        #expect(
            gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } == "mine\u{202E}\u{200B}tab",
            "the rename field edits the real name"
        )
        tabs.endRename(apply: false)
    }

    /// The rename field starts with the whole real name, and a commit of the
    /// field as it began changes nothing: a long name stays whole, and an
    /// automatic title stays automatic.
    @Test func aRenameLeftAsItBeganChangesNothing() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let tab = try #require(workspace.selectedProject?.tabs.first)
        func fieldText() -> String? {
            tabs.renameEntry.flatMap { gtk_editable_get_text(terminal_gtk_editable($0)) }.map { String(cString: $0) }
        }

        let long = String(repeating: "n", count: 3_000)
        tab.rename(to: long)
        tabs.beginRename(of: tab)
        #expect(fieldText() == long, "the field holds the whole name")
        tabs.endRename(apply: true)
        #expect(tab.customName == long, "and clicking away keeps it whole")

        tab.rename(to: nil)
        surfaces.setTitle(String(repeating: "t", count: 3_000), of: tab.sessions.first)
        tabs.beginRename(of: tab)
        tabs.endRename(apply: true)
        #expect(tab.customName == nil, "an automatic title stays automatic")

        tabs.beginRename(of: tab)
        gtk_editable_set_text(terminal_gtk_editable(try #require(tabs.renameEntry)), "edited")
        tabs.endRename(apply: true)
        #expect(tab.customName == "edited", "an edited field still renames")
    }

    /// Selecting a project and another of its tabs in one turn — what a
    /// notification click does — ends on that tab. The stack would hand the
    /// keyboard back to the pane that last had it in the project, and a
    /// pane taking focus selects its tab, as a terminal reports focus to the
    /// model; nothing may take it there.
    @Test func aProjectAndATabSelectedInOneTurnStaySelected() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 2)
        var buttons: [UUID: UnsafeMutablePointer<GtkWidget>] = [:]
        // Each tab holds a focusable stand-in for its terminal that, like
        // one, reports focus to the model.
        let factory: TabContentFactory = { tab, _ in
            let content = FakeTabContent(tabID: tab.id)
            let button = gtk_button_new()!
            gtk_box_append(terminal_gtk_box(content.widget), button)
            let sessionID = tab.sessions.first?.id
            let focus = gtk_event_controller_focus_new()!
            GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") {
                guard let sessionID else { return }
                surfaces.surfaces[sessionID]?.report(.focusChanged(true))
            }
            gtk_widget_add_controller(button, focus)
            buttons[tab.id] = button
            return content
        }
        let tabs = ProjectTabsView(workspace: workspace, makeTabContent: factory)
        let window = host(Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.tabBar, tabs.widget]))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let (one, two) = (workspace.projects[0], workspace.projects[1])
        one.newSession()
        workspace.select(projectID: one.id)
        drainMainLoop()
        let (first, second) = (one.tabs[0], one.tabs[1])
        #expect(one.selectedTabID == second.id)

        // The keyboard is in project one's second tab; then project two.
        let secondButton = try #require(buttons[second.id])
        #expect(gtk_widget_grab_focus(secondButton) != 0)
        workspace.select(projectID: two.id)
        drainMainLoop()
        #expect(workspace.selectedProjectID == two.id)
        // Project two's terminal takes the keyboard, as its split layout
        // focuses it once shown.
        let twoButton = try #require(two.selectedTabID.flatMap { buttons[$0] })
        #expect(gtk_widget_grab_focus(twoButton) != 0)

        // Back to project one and its first tab, in the same turn.
        workspace.select(projectID: one.id)
        one.select(tabID: first.id)
        drainMainLoop()
        #expect(workspace.selectedProjectID == one.id)
        #expect(one.selectedTabID == first.id, "the second tab took the selection back")
        let pages = try pages(tabs, one)
        #expect(selectedTabID(tabs, pages) == first.id)
    }

    /// A window left focusing nothing — what a command run from the palette
    /// leaves, for the layout to place the keyboard — has no pane to take
    /// it once the last tab, then the last project, is closed: the empty
    /// state's first control does, or keys would go nowhere until a click.
    @Test func theEmptyStateTakesTheKeyboardFromAWindowFocusingNothing() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        // Shown, unlike the others: GTK moves focus only among mapped
        // widgets, so an unmapped window can never give a control the
        // keyboard. It is the test's own display (`TestDisplay`).
        gtk_window_present(terminal_gtk_window(window))
        drainMainLoop()
        let root = terminal_gtk_root(window)
        let project = try #require(workspace.selectedProject)
        let pages = try pages(tabs, project)

        gtk_root_set_focus(root, nil)
        project.closeAll()
        drainMainLoop()
        #expect(project.tabs.isEmpty)
        let inProject = try #require(gtk_root_get_focus(root), "nothing has the keyboard in the empty project")
        #expect(gtk_widget_is_ancestor(inProject, pages.container) != 0)

        gtk_root_set_focus(root, nil)
        workspace.close(project)
        drainMainLoop()
        #expect(workspace.projects.isEmpty)
        let none = try #require(gtk_root_get_focus(root), "nothing has the keyboard with no project open")
        #expect(gtk_widget_is_ancestor(none, tabs.noProjects) != 0)

        // Something else holding the keyboard keeps it: only a window that
        // focuses nothing is given a control.
        let other = gtk_button_new()!
        gtk_box_append(terminal_gtk_box(gtk_widget_get_parent(tabs.widget)), other)
        #expect(gtk_widget_grab_focus(other) != 0)
        let next = workspace.newProject()
        drainMainLoop()
        next.closeAll()
        drainMainLoop()
        #expect(next.tabs.isEmpty)
        #expect(gtk_root_get_focus(root) == other)
    }

    @Test func theViewGoesWithItsWidget() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        weak var weakTabs: ProjectTabsView?
        let window: UnsafeMutablePointer<GtkWidget>
        do {
            let (tabs, hosting) = makeTabs(workspace, contents)
            weakTabs = tabs
            window = hosting
        }
        #expect(weakTabs != nil, "the widget owns the view")
        let child = try #require(contents.made.first?.widget)
        let watch = FinalizationWatch(child)
        gtk_window_destroy(terminal_gtk_window(window))
        drainMainLoop()
        #expect(weakTabs == nil)
        #expect(watch.isFinalized)
        // The hooks it installed hold it weakly and now do nothing.
        Command.named(.tabSwitcher)?.run(in: workspace)
        workspace.newProject()
        drainMainLoop()
    }

    // MARK: - Presses on the strip

    /// The middle of `tabID`'s item, in the strip's box's coordinates.
    private func center(of tabID: UUID, in tabs: ProjectTabsView) throws -> CGPoint {
        let item = try #require(tabs.strip.items[tabID])
        var x = 0.0
        var y = 0.0
        let width = Double(gtk_widget_get_width(item.root))
        let height = Double(gtk_widget_get_height(item.root))
        try #require(width > 0 && gtk_widget_translate_coordinates(item.root, tabs.strip.box, width / 2, height / 2, &x, &y) != 0)
        return CGPoint(x: x, y: y)
    }

    /// A press and release selects; one that strays past the threshold but
    /// comes back up on its tab, having moved nothing, still does; a drag
    /// across the strip reorders and selects nothing; a press on the close
    /// button is the button's.
    @Test func pressesOnTheStripSelectReorderAndLeaveTheCloseButtonAlone() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        // Shown: a press finds a tab by what is on screen.
        gtk_window_present(terminal_gtk_window(window))
        let project = try #require(workspace.selectedProject)
        project.newSession()
        project.newSession()
        let (a, b, c) = (project.tabs[0], project.tabs[1], project.tabs[2])
        drainMainLoop(forMilliseconds: 200)
        let strip = tabs.strip
        #expect(project.selectedTabID == c.id)
        // The reorder's arithmetic places the tabs where GTK laid them out.
        for (index, tab) in project.tabs.enumerated() {
            let ids = project.tabs.map(\.id)
            let point = try center(of: tab.id, in: tabs)
            #expect(TabStrip.index(at: point.x, in: ids, width: { id in
                var bounds = graphene_rect_t()
                _ = gtk_widget_compute_bounds(strip.items[id]!.root, strip.box, &bounds)
                return CGFloat(bounds.size.width)
            }) == index)
        }

        // A click.
        #expect(strip.pressBegan(at: try center(of: a.id, in: tabs)))
        strip.pressEnded()
        #expect(project.selectedTabID == a.id)

        // A click from an unsteady hand.
        var point = try center(of: b.id, in: tabs)
        #expect(strip.pressBegan(at: point))
        point.x += TabStrip.dragThreshold + 1
        strip.pressMoved(to: point)
        #expect(strip.press?.isDragging == true)
        strip.pressEnded()
        #expect(project.selectedTabID == b.id)
        #expect(project.tabs.map(\.id) == [a.id, b.id, c.id])

        // A drag of a to c's place: the order changes, the selection not.
        point = try center(of: a.id, in: tabs)
        #expect(strip.pressBegan(at: point))
        let end = try center(of: c.id, in: tabs).x + 10
        while point.x < end {
            point.x = min(end, point.x + 6)
            strip.pressMoved(to: point)
        }
        strip.pressEnded()
        #expect(project.tabs.map(\.id) == [b.id, c.id, a.id])
        #expect(project.selectedTabID == b.id)
        drainMainLoop(forMilliseconds: 100)
        #expect(stripTabIDs(tabs) == [b.id, c.id, a.id])
        #expect(tabs.stripTabs.allSatisfy { gtk_widget_has_css_class($0.widget, TabStripStyle.dragging) == 0 })

        // On the close button the press is not the strip's.
        let close = try #require(strip.items[c.id]?.closeButton)
        strip.items[c.id]?.setHovering(true)
        drainMainLoop(forMilliseconds: 100)
        var x = 0.0
        var y = 0.0
        try #require(gtk_widget_translate_coordinates(close, strip.box, 4, 4, &x, &y) != 0)
        #expect(!strip.pressBegan(at: CGPoint(x: x, y: y)))
        #expect(strip.press == nil)
    }

    /// In a strip too narrow for its tabs the selected one is kept in view
    /// — selected, moved — and a tab held at an edge while dragged scrolls
    /// the strip on, the pointer still.
    @Test func theSelectedTabStaysInViewAndADragScrollsTheStrip() async throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        gtk_window_set_default_size(terminal_gtk_window(window), 360, 300)
        gtk_window_present(terminal_gtk_window(window))
        let project = try #require(workspace.selectedProject)
        for _ in 0..<11 { project.newSession() }
        let strip = tabs.strip
        let adjustment = try #require(gtk_scrolled_window_get_hadjustment(terminal_gtk_scrolled_window(strip.scroller)))
        func inView(_ tabID: UUID) -> Bool {
            var bounds = graphene_rect_t()
            guard let item = strip.items[tabID], gtk_widget_compute_bounds(item.root, strip.box, &bounds) != 0 else { return false }
            let value = gtk_adjustment_get_value(adjustment)
            let page = gtk_adjustment_get_page_size(adjustment)
            return Double(bounds.origin.x) >= value - 0.5 && Double(bounds.origin.x + bounds.size.width) <= value + page + 0.5
        }
        let overflowing = await GtkTestSupport.waitUntil(seconds: 5) {
            gtk_adjustment_get_upper(adjustment) > gtk_adjustment_get_page_size(adjustment) + 50
        }
        try #require(overflowing, "the strip overflows")

        #expect(await GtkTestSupport.waitUntil(seconds: 5) { inView(project.tabs[11].id) }, "a new tab, selected, is shown")
        project.select(index: 0)
        #expect(await GtkTestSupport.waitUntil(seconds: 5) { inView(project.tabs[0].id) }, "the first, selected")
        let selected = project.tabs[0].id
        project.moveTab(selected, to: project.tabs[11].id)
        #expect(await GtkTestSupport.waitUntil(seconds: 5) { inView(selected) }, "moved to the end, still shown")

        // A click on a tab under the trailing fade, from an unsteady hand:
        // it selects, and nothing scrolls or moves.
        await spin(100)
        let edge = gtk_adjustment_get_value(adjustment) + gtk_adjustment_get_page_size(adjustment) - 6
        let order = project.tabs.map(\.id)
        let underFade = try #require(strip.tabID(at: CGPoint(x: edge, y: 12)))
        let scrolled = gtk_adjustment_get_value(adjustment)
        #expect(strip.pressBegan(at: CGPoint(x: edge - 3, y: 12)))
        strip.pressMoved(to: CGPoint(x: edge + 2, y: 12))
        await spin(150)
        strip.pressEnded()
        #expect(project.tabs.map(\.id) == order)
        #expect(gtk_adjustment_get_value(adjustment) == scrolled)
        #expect(project.selectedTabID == underFade)
        project.select(tabID: selected)

        // A drag held at the leading edge: the strip scrolls back to its
        // start, and the tab moves with it, with no motion after the first.
        await spin(100)
        let dragged = project.tabs[11].id
        var bounds = graphene_rect_t()
        try #require(gtk_widget_compute_bounds(strip.items[dragged]!.root, strip.box, &bounds) != 0)
        var point = CGPoint(x: Double(bounds.origin.x + bounds.size.width / 2), y: Double(bounds.origin.y + bounds.size.height / 2))
        #expect(strip.pressBegan(at: point))
        point.x = gtk_adjustment_get_value(adjustment) + 2
        strip.pressMoved(to: point)
        #expect(await GtkTestSupport.waitUntil(seconds: 5) { gtk_adjustment_get_value(adjustment) == 0 }, "scrolled to the start")
        #expect(project.tabs.first?.id == dragged, "the tab carried to the front")
        strip.pressEnded()
        #expect(project.selectedTabID == selected)
    }

    /// The tabs view keeps its strip past the window's end: what reaches
    /// the strip then — an appearance change, a render — touches no widget
    /// that has gone.
    @Test func theStripOutlivesItsWidgetsQuietly() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        let project = try #require(workspace.selectedProject)
        project.openFile("/nowhere/main.rs")
        drainMainLoop()
        #expect(tabs.stripTabs.count == 2)

        gtk_window_destroy(terminal_gtk_window(window))
        drainMainLoop()
        tabs.strip.redrawIcons()
        tabs.strip.show(project)
        tabs.strip.reveal(project.tabs[0].id)
        #expect(tabs.strip.items.isEmpty)
        #expect(!tabs.strip.beginRename(of: project.tabs[0]))
    }

    // MARK: - A tab dragged onto the panes

    /// A tab dragged off the strip is offered to the shown tab's content at
    /// the pointer, in the content's coordinates; dropped there, it merges.
    @Test func thePagesHandATabDropToTheShownContent() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        var made: [UUID: FakeDropContent] = [:]
        let tabs = ProjectTabsView(workspace: workspace) { tab, project in
            let content = FakeDropContent(tab: tab, project: project)
            made[tab.id] = content
            return content
        }
        let window = host(Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.tabBar, tabs.widget]))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        // Shown: a point is offered only to content on screen.
        gtk_window_present(terminal_gtk_window(window))
        let project = try #require(workspace.selectedProject)
        project.newSession()
        let (a, b) = (project.tabs[0], project.tabs[1])
        project.select(tabID: a.id)
        drainMainLoop()
        let pages = try pages(tabs, project)
        let shown = try #require(made[a.id])
        let page = try #require(pages.page(for: a.id))

        // From the strip, as the drag gives it: in the strip's box's
        // coordinates, the pointer below it.
        drainMainLoop(forMilliseconds: 100)
        var boxX = 0.0
        var boxY = 0.0
        try #require(gtk_widget_translate_coordinates(page, tabs.strip.box, 120, 80, &boxX, &boxY) != 0)
        #expect(boxY > Double(gtk_widget_get_height(tabs.strip.box)), "below the strip")
        #expect(pages.tabDragMoved(to: CGPoint(x: boxX, y: boxY), of: tabs.strip.box, from: b.id))
        let fromBox = try #require(shown.moves.last?.point)
        #expect(abs(fromBox.x - 120) < 0.5 && abs(fromBox.y - 80) < 0.5, "\(fromBox)")

        #expect(pages.tabDragMoved(to: CGPoint(x: 120, y: 80), of: page, from: b.id))
        #expect(shown.moves.last?.tabID == b.id)
        #expect(shown.moves.last?.point == CGPoint(x: 120, y: 80), "the point, in the content's coordinates")

        #expect(pages.performTabDrop(b.id, at: CGPoint(x: 120, y: 80), of: page))
        #expect(shown.drops.map(\.tabID) == [b.id])
        #expect(project.tabs.map(\.id) == [a.id] && a.allPanes.count == 2)
        #expect(shown.clears > 0, "the drop clears what the content showed")
        drainMainLoop()
        #expect(stripTabIDs(tabs) == [a.id])
        #expect(pages.page(for: b.id) == nil)
    }

    // MARK: - The pane count

    @Test func aSplitTabShowsItsPaneCount() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let tab = project.tabs[0]
        _ = surfaces
        tab.rename(to: "zsh")
        drainMainLoop()
        func shown() -> ProjectTabsView.StripTab? { tabs.stripTab(tab.id) }
        #expect(shown()?.paneCount == 1, "one pane: no count")
        #expect(shown()?.tooltip == "zsh")

        project.split(toward: .right)
        drainMainLoop()
        #expect(shown()?.paneCount == 2 && shown()?.title == "zsh", "the count beside the title, not in it")
        #expect(shown()?.tooltip == "zsh\n2 panes")
        project.split(toward: .bottom)
        drainMainLoop()
        #expect(shown()?.paneCount == 3)

        // A long title is ellipsized by the label; the count beside it
        // stays in sight, and the full title is in the tooltip.
        let long = String(repeating: "x", count: 60)
        tab.rename(to: long)
        drainMainLoop()
        #expect(shown()?.title == long)
        #expect(shown()?.tooltip?.hasPrefix(long + "\n3 panes") == true)

        project.closeContent(tab.allPanes[2].content)
        project.closeContent(tab.allPanes[1].content)
        drainMainLoop()
        #expect(shown()?.paneCount == 1)
    }

    // MARK: - File tab items

    @Test func aFileTabsMenuRevealsAndCopiesItsPath() async throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let terminal = project.tabs[0]
        let path = "/nonexistent-\(UUID().uuidString)/notes.md"
        project.openFile(path)
        drainMainLoop()
        let fileTab = try #require(project.selectedTab)
        let revealed = Log<String>()
        let copied = Log<String>()
        tabs.copyText = { copied.append($0) }

        func menu(_ tab: PaneTab) -> [(label: String, action: String)] {
            let model = Menus.make(tabs.tabMenuItems(for: tab))
            defer { g_object_unref(UnsafeMutableRawPointer(model)) }
            return menuItems(model)
        }
        tabs.prepareMenu(for: terminal.id)
        #expect(!menu(terminal).map(\.action).contains("tab.reveal-file"), "a terminal has no file items")

        tabs.prepareMenu(for: fileTab.id)
        #expect(menu(fileTab).map(\.label).prefix(3) == ["Rename…", "Reveal in File Manager", "Copy Absolute Path"])
        #expect(menu(fileTab).map(\.action).prefix(3) == ["tab.rename", "tab.reveal-file", "tab.copy-path"])
        let actions = tabs.tabActions!
        #expect(!actions.isEnabled("reveal-file"), "nothing to reveal with until the app says how")
        #expect(actions.isEnabled("copy-path"))
        tabs.revealFile = { revealed.append($0.path) }
        actions.refresh()
        #expect(actions.isEnabled("reveal-file"))

        #expect(Widgets.activateAction(tabs.tabBar, "tab.reveal-file"))
        #expect(Widgets.activateAction(tabs.tabBar, "tab.copy-path"))
        #expect(revealed.entries == [path])
        #expect(copied.entries == [path])

        // On a terminal's menu the actions do nothing.
        tabs.prepareMenu(for: terminal.id)
        #expect(!actions.isEnabled("reveal-file") && !actions.isEnabled("copy-path"))
        _ = Widgets.activateAction(tabs.tabBar, "tab.copy-path")
        #expect(copied.entries == [path])
    }

    // MARK: - Switcher cards

    /// Each card is the tab's split layout in miniature, each tile showing
    /// its pane: a terminal's last lines, read one per turn after the cards
    /// are up, plain and bounded.
    @Test func switcherCardsDrawEachTabsLayoutAndText() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let single = project.tabs[0]
        project.newSession()
        let splitTab = try #require(project.selectedTab)
        project.split(toward: .right)
        project.split(toward: .bottom)
        surfaces.setTitle("one", of: single.sessions.first)
        drainMainLoop()

        let switcher = tabs.switcher
        switcher.isControlHeld = { true }
        var texts: [UUID: String] = [:]
        for (index, session) in splitTab.sessions.enumerated() { texts[session.id] = "pane \(index)\n$" }
        let hostile = (1...60).map { "line \($0) " + String(repeating: "y", count: 300) }.joined(separator: "\r\n")
            + "\n\u{1b}]0;title\u{07}<b>bold</b> \u{202E}evil\n\n\n"
        let singleID = try #require(single.sessions.first).id
        texts[singleID] = hostile
        var reads: [UUID] = []
        switcher.readPaneText = { session in
            reads.append(session.id)
            return texts[session.id]
        }
        Command.named(.tabSwitcher)?.run(in: workspace)
        #expect(switcher.isOpen)
        #expect(switcher.cardTitles == [splitTab.displayTitle ?? "Tab 2", "one"])
        #expect(reads.isEmpty, "nothing read before the cards are up")

        let splitCard = try #require(switcher.cards.first)
        let geometry = splitTab.layout.geometry(in: CGRect(x: 0, y: 0, width: 174, height: 117), gap: 2)
        #expect(splitCard.card.tiles.map(\.contentID) == geometry.panes.map(\.pane.content.id))
        #expect(splitCard.card.tiles.map(\.frame) == geometry.panes.map(\.frame))
        #expect(Container.children(of: splitCard.thumbnail).count == 3)

        drainMainLoop()
        #expect(Set(reads) == Set(project.tabs.flatMap(\.sessions).map(\.id)))
        #expect(reads.count == 4, "each terminal once")
        for (index, session) in splitTab.sessions.enumerated() {
            #expect(previewText(splitCard, session.id) == "pane \(index)\n$")
        }
        let singleCard = switcher.cards[1]
        let singleSession = try #require(single.sessions.first)
        let shown = try #require(previewText(singleCard, singleSession.id))
        let lines = shown.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 28, "the last 28 lines")
        #expect(lines.allSatisfy { $0.count <= 140 })
        #expect(lines.first?.hasPrefix("line 34 ") == true)
        #expect(
            lines.last == " ]0;title <b>bold</b> evil",
            "plain text, controls made spaces, the override removed (`UntrustedText.plainLine`), blank lines dropped"
        )
        #expect(!shown.unicodeScalars.contains { ($0.value < 0x20 && $0 != "\n") || $0.value == 0x202E })
        switcher.cancel()

        // Opened again, the last text shows at once; a zoomed tab is its
        // focused pane alone.
        splitTab.toggleZoom()
        project.select(tabID: splitTab.id)
        Command.named(.tabSwitcher)?.run(in: workspace)
        let zoomed = try #require(switcher.cards.first { $0.card.tabID == splitTab.id })
        #expect(zoomed.card.tiles.map(\.contentID) == [try #require(splitTab.focusedPane).content.id])
        #expect(zoomed.card.tiles.first?.frame == CGRect(x: 0, y: 0, width: 174, height: 117))
        let focusedSession = try #require(splitTab.sessions.first { $0.id == splitTab.focusedPane?.content.id })
        #expect(previewText(zoomed, focusedSession.id) == texts[focusedSession.id])
        switcher.cancel()
    }

    @Test func aFileCardShowsItsNameIconTextAndUnsavedDot() async throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let path = ScratchDirectory.make(prefix: "shell-sidebar").appendingPathComponent("main.swift").path
        try Data("import Foundation\n<b>not markup</b>\nlet x = 1\n".utf8).write(to: URL(fileURLWithPath: path))
        let file = project.openFile(path)
        await file.document.loadIfNeeded()?.value
        drainMainLoop()
        file.document.setText(file.document.text + "// edited\n")
        drainMainLoop()

        let switcher = tabs.switcher
        switcher.isControlHeld = { true }
        switcher.readPaneText = { _ in nil }
        Command.named(.tabSwitcher)?.run(in: workspace)
        let card = try #require(switcher.cards.first)
        #expect(switcher.cardTitles.first == "main.swift")
        #expect(card.card.icon == .file(path: path))
        #expect(card.card.isDirty)
        let tile = try #require(Container.children(of: card.thumbnail).first)
        let label = try #require(labels(in: tile).first)
        #expect(labelText(label) == "import Foundation\n<b>not markup</b>\nlet x = 1\n// edited\n")
        // The terminal with nothing read shows its icon and title instead.
        let terminalCard = switcher.cards[1]
        let terminalTile = try #require(Container.children(of: terminalCard.thumbnail).first)
        #expect(labels(in: terminalTile).map(labelText).first == project.tabs[0].sessions.first?.title)
        switcher.cancel()
    }

    private func previewText(_ card: TabSwitcherCard, _ sessionID: UUID) -> String? {
        card.terminals[sessionID]?.textLabel.map(labelText)
    }

    private func labels(in widget: UnsafeMutablePointer<GtkWidget>) -> [UnsafeMutablePointer<GtkWidget>] {
        var found: [UnsafeMutablePointer<GtkWidget>] = []
        var stack = [widget]
        while let current = stack.popLast() {
            if terminal_object_is_a(UnsafeMutableRawPointer(current), gtk_label_get_type()) != 0 { found.append(current) }
            var child = gtk_widget_get_last_child(current)
            while let next = child {
                stack.append(next)
                child = gtk_widget_get_prev_sibling(next)
            }
        }
        return found
    }

    @Test func logWatchSeesCriticals() {
        let before = LogWatch.problems.count
        let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        g_object_ref_sink(box)
        defer { g_object_unref(box) }
        // A box is not a label: the checked cast warns, and GTK's
        // precondition check logs a critical.
        _ = gtk_label_get_text(terminal_gtk_label(box))
        #expect(LogWatch.problems.count > before)
    }

    /// Polls the main loop until `condition` holds, failing after a second.
    /// Synchronous, unlike `waitUntil(seconds:)`: no other suite's test runs
    /// on the main actor in between.
    private func waitUntil(_ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(1)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("timed out")
                return
            }
            g_main_context_iteration(nil, 0)
            usleep(5_000)
        }
    }
}

/// `GtkEventControllerKey::key-released` on `controller`, as a key going up
/// emits it. Through `g_signal_emitv`, the variadic emit being out of reach.
private func emitKeyReleased(_ controller: OpaquePointer, keyval: UInt32, state: GdkModifierType) {
    let instance = UnsafeMutableRawPointer(controller)
    let id = g_signal_lookup("key-released", terminal_object_type(instance))
    precondition(id != 0, "no key-released signal")
    let uint = g_type_from_name("guint")
    var parameters = [GValue(), GValue(), GValue(), GValue()]
    g_value_init(&parameters[0], terminal_object_type(instance))
    g_value_set_object(&parameters[0], instance)
    g_value_init(&parameters[1], uint)
    g_value_set_uint(&parameters[1], keyval)
    g_value_init(&parameters[2], uint)
    g_value_set_uint(&parameters[2], 0)
    g_value_init(&parameters[3], gdk_modifier_type_get_type())
    g_value_set_flags(&parameters[3], state.rawValue)
    g_signal_emitv(&parameters, id, 0, nil)
    for index in parameters.indices { g_value_unset(&parameters[index]) }
}

/// `GtkFlowBox::child-activated`, as a click on a card emits it.
private func emitChildActivated(_ flowBox: UnsafeMutablePointer<GtkWidget>, _ child: UnsafeMutablePointer<GtkFlowBoxChild>) {
    let id = g_signal_lookup("child-activated", terminal_object_type(flowBox))
    var parameters = [GValue(), GValue()]
    g_value_init(&parameters[0], terminal_object_type(flowBox))
    g_value_set_object(&parameters[0], flowBox)
    g_value_init(&parameters[1], terminal_object_type(child))
    g_value_set_object(&parameters[1], child)
    g_signal_emitv(&parameters, id, 0, nil)
    g_value_unset(&parameters[0])
    g_value_unset(&parameters[1])
}
