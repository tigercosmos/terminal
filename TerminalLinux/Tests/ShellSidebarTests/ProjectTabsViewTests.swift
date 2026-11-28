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

    /// Page order by tab ID, read back from the tab view itself.
    private func pageTabIDs(_ pages: ProjectPages) -> [UUID] {
        (0..<adw_tab_view_get_n_pages(pages.tabView)).compactMap {
            adw_tab_view_get_nth_page(pages.tabView, $0).flatMap(pages.tabID(for:))
        }
    }

    private func selectedTabID(_ pages: ProjectPages) -> UUID? {
        adw_tab_view_get_selected_page(pages.tabView).flatMap(pages.tabID(for:))
    }

    private func title(_ pages: ProjectPages, _ tabID: UUID) -> String? {
        pages.page(for: tabID).flatMap { adw_tab_page_get_title($0) }.map { String(cString: $0) }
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

        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
        #expect(pages.children == project.tabs.map { contents.widget(for: $0.id)! })

        // Create: next to the selected tab, selected.
        project.newSession()
        project.newSession()
        project.select(index: 0)
        project.newSession()
        drainMainLoop()
        #expect(project.tabs.count == 4)
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
        #expect(selectedTabID(pages) == project.selectedTabID)
        #expect(contents.made.count == 4, "one content per tab, made once")
        let childrenByTab = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, contents.widget(for: $0.id)!) })

        // Titles follow the model: the terminal's own title, then a name.
        let first = project.tabs[0]
        surfaces.setTitle("htop", of: first.sessions.first)
        drainMainLoop()
        #expect(title(pages, first.id) == "htop")
        first.rename(to: "Monitor")
        drainMainLoop()
        #expect(title(pages, first.id) == "Monitor")

        // Reorder, model to view: the same children move.
        project.moveTab(project.tabs[3].id, to: project.tabs[0].id)
        drainMainLoop()
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
        #expect(pages.children == project.tabs.map { childrenByTab[$0.id]! })

        // Reorder, view to model: what a drag in the bar (or its
        // Ctrl+Shift+arrows) does to the tab view.
        let moved = project.tabs[0].id
        #expect(adw_tab_view_reorder_page(pages.tabView, pages.page(for: moved), 2) != 0)
        #expect(project.tabs.map(\.id) == pageTabIDs(pages), "the model took the tab bar's order")
        #expect(project.tabs[2].id == moved)
        drainMainLoop()
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
        #expect(pages.children == project.tabs.map { childrenByTab[$0.id]! })

        // Select, both ways.
        adw_tab_view_set_selected_page(pages.tabView, pages.page(for: project.tabs[1].id))
        #expect(project.selectedTabID == project.tabs[1].id)
        project.select(index: 3)
        drainMainLoop()
        #expect(selectedTabID(pages) == project.tabs[3].id)

        // Close, model to view.
        let closing = project.tabs[3]
        let closingChild = try #require(contents.widget(for: closing.id))
        let watch = FinalizationWatch(closingChild)
        weak let closingContent = contents.content(for: closing.id)
        project.close(closing)
        drainMainLoop()
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
        #expect(selectedTabID(pages) == project.selectedTabID)
        #expect(watch.isFinalized, "the page's child goes with the page")
        #expect(closingContent == nil, "and the view it owned with it")
        #expect(pages.children == project.tabs.map { childrenByTab[$0.id]! })
    }

    /// The close button and middle-click ask the tab view to close a page;
    /// the view hands that to the model and removes nothing itself.
    @Test func closingFromTheBarGoesThroughTheModel() throws {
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

        adw_tab_view_close_page(pages.tabView, pages.page(for: target.id))
        #expect(!project.tabs.contains { $0 === target }, "the model closed it")
        #expect(adw_tab_view_get_n_pages(pages.tabView) == 3, "the page waits for the model's render")
        drainMainLoop()
        #expect(adw_tab_view_get_n_pages(pages.tabView) == 2)
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))

        // A page refused once can still be closed again: the tab view's
        // "closing" flag was cleared by the refusal.
        let next = project.tabs[0]
        adw_tab_view_close_page(pages.tabView, pages.page(for: next.id))
        #expect(!project.tabs.contains { $0 === next })
        drainMainLoop()
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))

        // The last tab closing leaves the project open and empty, as on
        // macOS, showing "No open sessions".
        project.closeAll()
        drainMainLoop()
        #expect(adw_tab_view_get_n_pages(pages.tabView) == 0)
        #expect(gtk_widget_get_visible(pages.emptyState) != 0)
        #expect(gtk_widget_get_visible(pages.tabViewWidget) == 0)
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
        #expect(adw_tab_bar_get_view(tabs.tabBarObject) == pagesTwo.tabView)

        for project in [one, two, one] {
            workspace.select(projectID: project.id)
            drainMainLoop()
            let pages = try self.pages(tabs, project)
            #expect(gtk_stack_get_visible_child(terminal_gtk_stack(tabs.stack)) == pages.container)
            #expect(adw_tab_bar_get_view(tabs.tabBarObject) == pages.tabView)
        }
        #expect(contents.made.count == made, "no tab content was made again")
        #expect(pagesOne.children == childrenOne)
        #expect(pagesTwo.children == childrenTwo)
        for child in childrenOne + childrenTwo {
            #expect(gtk_widget_get_parent(child) != nil, "never unparented")
        }

        // Closing a project drops its tab view and every child in it.
        let watches = childrenTwo.map { FinalizationWatch($0) }
        workspace.close(two)
        drainMainLoop()
        #expect(tabs.pages(for: two) == nil)
        #expect(watches.allSatisfy { $0.isFinalized })
        #expect(pagesOne.children == childrenOne)

        // No projects: the bar is empty and the content offers a new one.
        workspace.close(one)
        drainMainLoop()
        #expect(adw_tab_bar_get_view(tabs.tabBarObject) == nil)
        #expect(gtk_stack_get_visible_child(terminal_gtk_stack(tabs.stack)) == tabs.noProjects)
        #expect(gtk_widget_get_sensitive(tabs.newSessionButton) == 0)
    }

    /// libadwaita 1.1 binds Ctrl+Tab, Ctrl+PageUp/PageDown, Ctrl+Home/End,
    /// their Shift forms and Alt+0–9 on every tab view. None of them may be
    /// left: the command table owns those keys. A bare tab view in the same
    /// kind of window shows the check would see them.
    @Test func tabViewShortcutsAreGone() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let adwaitaDefaults = [
            "<Control>Tab", "<Control><Shift>Tab", "<Control>Page_Up", "<Control>Page_Down",
            "<Control>Home", "<Control>End", "<Control><Shift>Page_Up", "<Control><Shift>Page_Down",
            "<Control><Shift>Home", "<Control><Shift>End", "<Alt>1", "<Alt>9", "<Alt>0",
        ].compactMap(normalizedKey)
        func boundKeys(_ triggers: [String]) -> Set<String> {
            Set(triggers.flatMap { entry -> [String] in
                // "scope: <Control>Page_Down|<Control>KP_Page_Down"
                let trigger = entry.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
                return trigger.split(separator: "|").compactMap {
                    normalizedKey($0.trimmingCharacters(in: .whitespaces))
                }
            })
        }

        // The control: a tab view as libadwaita makes it, in a window.
        let bare = adw_tab_view_new()!
        let bareWidget = terminal_gtk_widget(UnsafeMutableRawPointer(bare))!
        let bareWindow = host(bareWidget)
        defer { gtk_window_destroy(terminal_gtk_window(bareWindow)) }
        let bareKeys = boundKeys(shortcutTriggers(under: bareWidget))
        #expect(adwaitaDefaults.allSatisfy(bareKeys.contains), "the check sees libadwaita's keys")

        // Ours, with pages, in a window: every project's tab view.
        let (workspace, _) = makeWorkspace(projects: 2)
        workspace.projects[0].newSession()
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        for project in workspace.projects {
            let pages = try pages(tabs, project)
            #expect(adw_tab_view_get_n_pages(pages.tabView) > 0)
            let keys = boundKeys(shortcutTriggers(under: pages.tabViewWidget))
            for key in adwaitaDefaults {
                #expect(!keys.contains(key), "\(key) is still bound: \(shortcutTriggers(under: pages.tabViewWidget))")
            }
        }
        // The strip keeps only keys local to a focused tab (moving focus
        // and reordering, which reach the model as a reorder) — nothing in
        // managed or global scope, which would fire with a terminal focused.
        let stripTriggers = shortcutTriggers(under: tabs.tabBar)
        let local = GTK_SHORTCUT_SCOPE_LOCAL.rawValue
        #expect(stripTriggers.allSatisfy { $0.hasPrefix("\(local):") }, "\(stripTriggers)")
        print("Tab bar keys (local to a focused tab):", stripTriggers.map { $0.dropFirst(3) }.joined(separator: ", "))

        // A project added later gets its tab view cleaned the same way.
        workspace.newProject()
        drainMainLoop()
        let later = try pages(tabs, try #require(workspace.selectedProject))
        #expect(ActionTable.removeShortcutControllers(from: later.tabViewWidget) == 0)
    }

    @Test func tabMenuItemsAndEnabledStates() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let pages = try pages(tabs, project)
        let only = project.tabs[0]

        // What the bar does before it shows a tab's menu.
        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: only.id))
        #expect(menuItems(pages.menu).map(\.label) == [
            "Rename…", "Close", "Close Others", "Close Tabs to the Right", "Close Files", "Close Diffs", "Close All",
        ])
        #expect(menuItems(pages.menu).map(\.action) == [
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
        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: only.id))
        #expect(menuItems(pages.menu).map(\.label).prefix(2) == ["Rename…", "Use Automatic Title"])
        #expect(actions.isEnabled("close-others"))
        #expect(actions.isEnabled("close-to-right"))
        #expect(actions.isEnabled("automatic-title"))

        // Activated the way the menu's items are: by name, from the bar.
        #expect(Widgets.activateAction(tabs.tabBar, "tab.automatic-title"))
        #expect(only.customName == nil)
        #expect(Widgets.activateAction(tabs.tabBar, "tab.close-to-right"))
        #expect(project.tabs.map(\.id) == [only.id])
        drainMainLoop()
        #expect(pageTabIDs(pages) == [only.id])

        project.newSession()
        project.newSession()
        drainMainLoop()
        let middle = project.tabs[1]
        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: middle.id))
        #expect(Widgets.activateAction(tabs.tabBar, "tab.close-others"))
        #expect(project.tabs.map(\.id) == [middle.id])
        drainMainLoop()
        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: middle.id))
        #expect(Widgets.activateAction(tabs.tabBar, "tab.close"))
        #expect(project.tabs.isEmpty)
        drainMainLoop()
        #expect(adw_tab_view_get_n_pages(pages.tabView) == 0)
    }

    @Test func renameFromTheMenu() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let pages = try pages(tabs, project)
        let tab = project.tabs[0]

        // Off screen — as every window here is — the field cannot show, and
        // nothing is left renaming that no field could end.
        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: tab.id))
        #expect(Widgets.activateAction(tabs.tabBar, "tab.rename"))
        #expect(tabs.renamingTabID == nil)
        tabs.endRename(apply: true)
        #expect(tab.customName == nil)

        // With the field standing in as shown.
        tabs.presentRenameField = { _, _ in true }
        #expect(Widgets.activateAction(tabs.tabBar, "tab.rename"))
        #expect(tabs.renamingTabID == tab.id)
        let entry = try #require(tabs.renameEntry)
        #expect(gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } == tab.displayTitle)

        gtk_editable_set_text(terminal_gtk_editable(entry), "Server")
        pressReturn(entry)
        #expect(tab.customName == "Server")
        #expect(tabs.renamingTabID == nil)
        drainMainLoop()
        #expect(title(pages, tab.id) == "Server")

        // Escape cancels.
        tabs.beginRename(of: tab)
        gtk_editable_set_text(terminal_gtk_editable(entry), "Other")
        tabs.endRename(apply: false)
        #expect(tab.customName == "Server")
    }

    /// Selecting another project while a tab's name is being typed takes
    /// the field away, and that commits, as losing the field any other way
    /// does — Ctrl+Alt+2 mid-rename must not throw the typing away.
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
        tabs.presentRenameField = { _, _ in true }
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
        gtk_editable_set_text(terminal_gtk_editable(entry), "Gone")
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
        #expect(selectedTabID(pages) == c.id)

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

    /// A terminal's title, or a file's path, is shown in the tab's tooltip,
    /// which libadwaita parses as markup: it must read back as the literal
    /// text, styled tags and broken markup alike.
    @Test func tabTooltipsShowTitlesLiterally() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let pages = try pages(tabs, project)
        let tab = project.tabs[0]

        for title in ["<b>x</b>", "<foo", "a & b", #"<span size="100000000">Alert</span>"#] {
            surfaces.setTitle(title, of: tab.sessions.first)
            drainMainLoop()
            #expect(self.title(pages, tab.id) == title, "the title property is plain text")
            let page = try #require(pages.page(for: tab.id))
            let markup = try #require(adw_tab_page_get_tooltip(page).map { String(cString: $0) })
            var text: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<GError>?
            let parsed = pango_parse_markup(markup, -1, 0, nil, &text, nil, &error) != 0
            #expect(parsed, "\(markup) does not parse")
            if let error { g_error_free(error) }
            #expect(text.map { String(cString: $0) } == title)
            g_free(text)
        }
    }

    /// A terminal title of fifty lines keeps the strip one line tall: the
    /// tab's title label is libadwaita's, not ours, so this checks it too
    /// stays single-line.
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
        let pages = try pages(tabs, project)
        let tab = project.tabs[0]
        let session = try #require(tab.sessions.first)
        func tooltipText() throws -> String? {
            let markup = try #require(pages.page(for: tab.id).flatMap { adw_tab_page_get_tooltip($0) })
            var text: UnsafeMutablePointer<CChar>?
            guard pango_parse_markup(markup, -1, 0, nil, &text, nil, nil) != 0 else { return nil }
            defer { g_free(text) }
            return text.map { String(cString: $0) }
        }

        surfaces.setTitle("ab\u{202E}cd", of: session)
        drainMainLoop()
        #expect(title(pages, tab.id) == "ab\u{FFFD}cd")
        #expect(try tooltipText() == "ab\u{FFFD}cd")
        #expect(TabCard(tab: tab, index: 0).title == "ab\u{FFFD}cd")
        let tile = PanePreview(content: try #require(tab.focusedContent), terminalText: nil)
        #expect(labels(in: tile.widget).map(labelText).contains("ab\u{FFFD}cd"))
        #expect(session.title == "ab\u{202E}cd" && tab.displayTitle == "ab\u{202E}cd", "the model keeps the real title")

        let emoji = "deploy ✔️ 👨‍👩‍👧 1️⃣"
        surfaces.setTitle(emoji, of: session)
        drainMainLoop()
        #expect(title(pages, tab.id) == emoji)

        surfaces.setTitle(String(repeating: "x", count: 1_000_000), of: session)
        drainMainLoop()
        let long = try #require(title(pages, tab.id))
        #expect(long.unicodeScalars.count == ShownTitle.maximumScalars && long.hasSuffix("…"))

        // Inside the name: a rename trims whitespace at its ends, which
        // can take a zero width space there.
        tab.rename(to: "mine\u{202E}\u{200B}tab")
        drainMainLoop()
        #expect(title(pages, tab.id) == "mine\u{FFFD}\u{FFFD}tab")
        tabs.presentRenameField = { _, _ in true }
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
        tabs.presentRenameField = { _, _ in true }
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
        #expect(selectedTabID(pages) == first.id)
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

    // MARK: - Tabs dragged off the strip

    /// What libadwaita 1.1's strip does once a tab is pulled out of it
    /// (`adw-tab-box.c`): the press selects the tab, then `begin_drag`
    /// takes its page out of the tab view for the length of the drag. The
    /// strip's own calls for that (`adw_tab_view_detach_page`, `…_attach_page`,
    /// `…_create_window`) are private to libadwaita 1.1, so the page is
    /// moved out into `hand`, a tab view standing in for the drag, with the
    /// public `adw_tab_view_transfer_page` — to the tab view it leaves, the
    /// same detach — and moved back from it the same way.
    private func pullOut(
        _ tab: PaneTab, _ tabs: ProjectTabsView, _ pages: ProjectPages, into hand: OpaquePointer
    ) throws -> OpaquePointer {
        let page = try #require(pages.page(for: tab.id))
        pages.selectionAtPress = pages.project?.selectedTabID
        adw_tab_view_set_selected_page(pages.tabView, page)
        adw_tab_view_transfer_page(pages.tabView, page, hand, 0)
        return page
    }

    /// A tab view out of any window, standing in for a drag in flight.
    private func makeHand() -> OpaquePointer {
        let hand = adw_tab_view_new()!
        g_object_ref_sink(UnsafeMutableRawPointer(hand))
        return hand
    }

    /// `AdwTabView::create-window`, as the strip emits it when a tab is
    /// dropped outside every tab bar: the tab view to put the page in.
    private func emitCreateWindow(_ view: OpaquePointer) -> OpaquePointer? {
        let instance = UnsafeMutableRawPointer(view)
        let id = g_signal_lookup("create-window", terminal_object_type(instance))
        precondition(id != 0, "no create-window signal")
        var parameters = [GValue()]
        g_value_init(&parameters[0], terminal_object_type(instance))
        g_value_set_object(&parameters[0], instance)
        var result = GValue()
        g_value_init(&result, adw_tab_view_get_type())
        g_signal_emitv(&parameters, id, 0, &result)
        // The signal's marshaller takes the handler's answer into `result`
        // without a reference of its own (the answer is transfer none);
        // `g_signal_emit`, as libadwaita calls it, copies one out before
        // letting go of it, which this does the same.
        let view = g_value_get_object(&result)
        if let view { g_object_ref(view) }
        g_value_unset(&result)
        g_value_unset(&parameters[0])
        return view.map(OpaquePointer.init)
    }

    /// Dropped on a pane: the pane's tab takes the dragged tab into its
    /// split while the page is out, then libadwaita asks for a window to
    /// tear the page off into. The page goes, with its child, and is never
    /// shown again; nothing logs.
    @Test func aTabMergedWhileOffTheStripIsDroppedWhenItComesBack() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        project.newSession()
        project.newSession()
        let (a, b, c) = (project.tabs[0], project.tabs[1], project.tabs[2])
        project.select(tabID: a.id)
        drainMainLoop()
        let pages = try pages(tabs, project)
        let hand = makeHand()
        defer { g_object_unref(UnsafeMutableRawPointer(hand)) }
        let childB = try #require(contents.widget(for: b.id))
        let watch = FinalizationWatch(childB)

        let page = try pullOut(b, tabs, pages, into: hand)
        #expect(pages.detached == [page])
        #expect(project.selectedTabID == a.id, "the tab showing before the press shows again, to drop on")
        #expect(selectedTabID(pages) == a.id)
        drainMainLoop()
        #expect(pageTabIDs(pages) == [a.id, c.id])

        // The model changes while the page is out: a new tab, then the
        // merge the drop makes. Neither asks the tab view about the page.
        project.newSession()
        drainMainLoop()
        #expect(pageTabIDs(pages) == project.tabs.filter { $0.id != b.id }.map(\.id))
        project.select(tabID: a.id)
        #expect(project.moveTab(b.id, into: a.id, toward: .right, beside: a.allPanes[0].id))
        drainMainLoop()
        #expect(pages.page(for: b.id) == nil)
        #expect(pages.orphans == [page])
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))

        // The drag ends: dropped outside every tab bar, as far as the strip
        // knows. Not nil — that is a critical — and not this tab view.
        let parking = try #require(emitCreateWindow(pages.tabView))
        #expect(parking != pages.tabView)
        adw_tab_view_transfer_page(hand, page, parking, 0)
        drainMainLoop()
        #expect(adw_tab_view_get_n_pages(parking) == 0)
        #expect(pages.orphans.isEmpty && pages.detached.isEmpty)
        #expect(watch.isFinalized, "the merged tab's page and child are gone")
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
        #expect(project.selectedTabID == a.id && selectedTabID(pages) == a.id)
        #expect(a.allPanes.count == 2)
    }

    /// Merged, and then the strip puts the page back itself (as it does
    /// for a drop it counts as its own): the page goes all the same.
    @Test func aMergedTabsPageBackInTheTabViewGoes() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        project.newSession()
        let (a, b) = (project.tabs[0], project.tabs[1])
        project.select(tabID: a.id)
        drainMainLoop()
        let pages = try pages(tabs, project)
        let hand = makeHand()
        defer { g_object_unref(UnsafeMutableRawPointer(hand)) }
        let page = try pullOut(b, tabs, pages, into: hand)
        #expect(project.moveTab(b.id, into: a.id, toward: .bottom, beside: a.allPanes[0].id))
        drainMainLoop()
        adw_tab_view_transfer_page(hand, page, pages.tabView, 1)
        drainMainLoop()
        #expect(pageTabIDs(pages) == [a.id])
        #expect(adw_tab_view_get_n_pages(pages.tabView) == 1)
        #expect(project.selectedTabID == a.id && selectedTabID(pages) == a.id)
    }

    /// Dropped where nothing takes it — the desktop, the sidebar — or the
    /// drag cancelled: the tab comes back where the model has it, once.
    @Test func aTabDroppedNowhereComesBackWhereItWas() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        project.newSession()
        project.newSession()
        let (a, b, c) = (project.tabs[0], project.tabs[1], project.tabs[2])
        drainMainLoop()
        let pages = try pages(tabs, project)
        let hand = makeHand()
        defer { g_object_unref(UnsafeMutableRawPointer(hand)) }
        let childB = try #require(contents.widget(for: b.id))

        // Nowhere: through `create-window`.
        var page = try pullOut(b, tabs, pages, into: hand)
        let parking = try #require(emitCreateWindow(pages.tabView))
        adw_tab_view_transfer_page(hand, page, parking, 0)
        drainMainLoop()
        #expect(pageTabIDs(pages) == [a.id, b.id, c.id])
        #expect(pages.page(for: b.id) == page && adw_tab_page_get_child(page) == childB)
        #expect(project.tabs.map(\.id) == [a.id, b.id, c.id])
        #expect(pages.detached.isEmpty)
        #expect(contents.made.count == 3, "the same page and child, not a new one")

        // Cancelled: the strip puts the page back at its old place itself.
        // A tab added meanwhile is ordered around it.
        page = try pullOut(c, tabs, pages, into: hand)
        project.select(tabID: a.id)
        project.newSession()
        drainMainLoop()
        adw_tab_view_transfer_page(hand, page, pages.tabView, 2)
        drainMainLoop()
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
        #expect(project.tabs.count == 4)
    }

    /// A drag within the strip while a page is out reorders the model by
    /// the tabs the tab view holds.
    @Test func aReorderWhileATabIsOutCountsOnlyThePagesIn() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let (tabs, window) = makeTabs(workspace, contents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        for _ in 0..<3 { project.newSession() }
        let (a, b, c, d) = (project.tabs[0], project.tabs[1], project.tabs[2], project.tabs[3])
        drainMainLoop()
        let pages = try pages(tabs, project)
        let hand = makeHand()
        defer { g_object_unref(UnsafeMutableRawPointer(hand)) }
        let page = try pullOut(a, tabs, pages, into: hand)
        // The view holds b, c, d; d moves to the front.
        #expect(adw_tab_view_reorder_page(pages.tabView, pages.page(for: d.id), 0) != 0)
        #expect(project.tabs.map(\.id) == [a.id, d.id, b.id, c.id])
        adw_tab_view_transfer_page(hand, page, pages.tabView, 0)
        drainMainLoop()
        #expect(pageTabIDs(pages) == project.tabs.map(\.id))
    }

    /// A tab in flight reaches the tab view, not the page's child — libadwaita
    /// takes pointer input from those for the drag — so the tab view's own
    /// target hands each motion and the drop to the shown tab's content,
    /// naming the dragged tab by its page.
    @Test func theTabViewHandsATabDropToTheShownContent() throws {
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
        let project = try #require(workspace.selectedProject)
        project.newSession()
        let (a, b) = (project.tabs[0], project.tabs[1])
        project.select(tabID: a.id)
        drainMainLoop()
        let pages = try pages(tabs, project)
        let hand = makeHand()
        defer { g_object_unref(UnsafeMutableRawPointer(hand)) }
        let page = try pullOut(b, tabs, pages, into: hand)
        drainMainLoop()
        let target = try #require(tabPageTarget(on: pages.tabViewWidget), "a target for tab pages on the tab view")
        let shown = try #require(made[a.id])

        #expect(pages.tabDragMoved(to: CGPoint(x: 120, y: 80), from: b.id))
        #expect(shown.moves.last?.tabID == b.id)
        #expect(shown.moves.last?.point == CGPoint(x: 120, y: 80), "the tab view's point, in the content's coordinates")

        // A page of another tab view names nothing here.
        let stranger = try #require(adw_tab_view_append(hand, gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)))
        var strangerValue = pageValue(stranger)
        #expect(terminal_drop_target_emit_drop(target, &strangerValue, 120, 80) == 0)
        g_value_unset(&strangerValue)
        #expect(shown.drops.isEmpty && project.tabs.count == 2)

        var value = pageValue(page)
        #expect(terminal_drop_target_emit_drop(target, &value, 120, 80) != 0)
        g_value_unset(&value)
        #expect(shown.drops.map(\.tabID) == [b.id])
        #expect(project.tabs.map(\.id) == [a.id] && a.allPanes.count == 2)
        #expect(shown.clears > 0, "the drop clears what the content showed")

        // The strip then gives the page back, and it goes.
        let parking = try #require(emitCreateWindow(pages.tabView))
        adw_tab_view_transfer_page(hand, page, parking, 0)
        drainMainLoop()
        #expect(pageTabIDs(pages) == [a.id])
    }

    private func tabPageTarget(on widget: UnsafeMutablePointer<GtkWidget>) -> OpaquePointer? {
        let controllers = gtk_widget_observe_controllers(widget)!
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        for index in 0..<g_list_model_get_n_items(controllers) {
            guard let item = g_list_model_get_item(controllers, index) else { continue }
            defer { g_object_unref(item) }
            // Ours is in the capture phase; libadwaita's tab bar puts one of
            // its own on the tab view, in the bubble phase.
            guard terminal_is_drop_target(item) != 0,
                  gtk_event_controller_get_propagation_phase(OpaquePointer(item)) == GTK_PHASE_CAPTURE else { continue }
            var count: Int = 0
            if let types = gtk_drop_target_get_gtypes(OpaquePointer(item), &count), count == 1,
               types[0] == adw_tab_page_get_type() {
                return OpaquePointer(item)
            }
        }
        return nil
    }

    private func pageValue(_ page: OpaquePointer) -> GValue {
        var value = GValue()
        g_value_init(&value, adw_tab_page_get_type())
        g_value_set_object(&value, UnsafeMutableRawPointer(page))
        return value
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
        let pages = try pages(tabs, project)
        let tab = project.tabs[0]
        _ = surfaces
        tab.rename(to: "zsh")
        drainMainLoop()
        let page = try #require(pages.page(for: tab.id))
        func tooltip() -> String { adw_tab_page_get_tooltip(page).map { String(cString: $0) } ?? "" }
        #expect(title(pages, tab.id) == "zsh", "one pane: no count")
        #expect(tooltip() == "zsh")

        project.split(toward: .right)
        drainMainLoop()
        #expect(title(pages, tab.id) == "zsh  \u{25EB}\u{2009}2")
        #expect(tooltip() == "zsh\n2 panes")
        project.split(toward: .bottom)
        drainMainLoop()
        #expect(title(pages, tab.id) == "zsh  \u{25EB}\u{2009}3")

        // A long title is cut short so the count stays in sight.
        let long = String(repeating: "x", count: 60)
        tab.rename(to: long)
        drainMainLoop()
        let shown = try #require(title(pages, tab.id))
        #expect(shown == String(repeating: "x", count: 21) + "…  \u{25EB}\u{2009}3")
        #expect(tooltip().hasPrefix(long + "\n3 panes"), "the full title stays in the tooltip")

        project.closeContent(tab.allPanes[2].content)
        project.closeContent(tab.allPanes[1].content)
        drainMainLoop()
        #expect(title(pages, tab.id) == long)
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
        let pages = try pages(tabs, project)
        let terminal = project.tabs[0]
        let path = "/nonexistent-\(UUID().uuidString)/notes.md"
        project.openFile(path)
        drainMainLoop()
        let fileTab = try #require(project.selectedTab)
        let revealed = Log<String>()
        let copied = Log<String>()
        tabs.copyText = { copied.append($0) }

        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: terminal.id))
        #expect(!menuItems(pages.menu).map(\.action).contains("tab.reveal-file"), "a terminal has no file items")

        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: fileTab.id))
        #expect(menuItems(pages.menu).map(\.label).prefix(3) == ["Rename…", "Reveal in File Manager", "Copy Absolute Path"])
        #expect(menuItems(pages.menu).map(\.action).prefix(3) == ["tab.rename", "tab.reveal-file", "tab.copy-path"])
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
        terminal_tab_view_emit_setup_menu(pages.tabView, pages.page(for: terminal.id))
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
