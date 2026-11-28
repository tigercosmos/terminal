//
//  ProjectTabsView.swift
//  TerminalLinux
//
//  Ported from the tab strip and empty states of terminal/ContentView.swift
//  at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// The selected project's tabs: the content area (`widget`) showing the
/// selected tab, and the tab strip (`tabBar`) for the header bar.
///
/// One `AdwTabView` per project (`ProjectPages`), all kept in a `GtkStack`
/// for as long as their project is open. Switching projects switches the
/// stack's visible child, so no terminal is unparented by it — a GL pane
/// would otherwise unrealize and realize again on every switch.
///
/// The strip is one `AdwTabBar`, re-pointed at the selected project's tab
/// view (`adw_tab_bar_set_view`) rather than one bar per project in a second
/// stack: the header holds one widget the app places once, and a bar costs
/// nothing to re-point — it rebuilds only its tab buttons, never the pages.
///
/// The model decides everything; the tab views show it (see
/// `ProjectPages`). The tab context menu has the macOS items the model
/// supports — Rename…, Use Automatic Title, Reveal in File Manager and Copy
/// Absolute Path for a file, Open in Default Browser and Copy Address for a
/// browser, Close, Close Others, Close Tabs to the Right,
/// Close Files, Close Diffs, Close All — with the same enabled rules. A tab
/// pulled out of the strip and dropped on a pane merges into that tab's
/// split (`ProjectPages`, `PaneLayoutView.performTabDrop`). libadwaita's own
/// tab keys are removed from every tab view, so the
/// only tab keys are the command table's; Ctrl+Tab is `TabSwitcher`, run
/// through the workspace hooks this view installs.
///
/// Ownership: `widget` owns this view (attached at init, as `ShellView`
/// asks; attaching again is harmless). `tabBar` does not: the app parents it
/// in the header bar, and it stops following the projects once the view is
/// gone. The workspace is held strongly — it never refers back but through
/// the switcher hooks, which hold the view weakly.
public final class ProjectTabsView: ShellView {
    public let widget: UnsafeMutablePointer<GtkWidget>
    /// The tab strip, for the window's header bar. Floating until parented.
    public let tabBar: UnsafeMutablePointer<GtkWidget>
    public let workspace: Workspace
    /// Where each tab's agent indicator comes from.
    public let agentStatus: AgentStatusSource

    let tabBarObject: OpaquePointer
    let stack: UnsafeMutablePointer<GtkWidget>
    let noProjects: UnsafeMutablePointer<GtkWidget>
    let newSessionButton: UnsafeMutablePointer<GtkWidget>
    private(set) var projectPages: [UUID: ProjectPages] = [:]
    private let makeTabContent: TabContentFactory
    private(set) var tabActions: ActionTable!
    let switcher: TabSwitcher

    /// The tab whose name is being edited, and the field it is edited in.
    private(set) var renamingTabID: UUID?
    private(set) var renamePopover: UnsafeMutablePointer<GtkWidget>?
    private(set) var renameEntry: UnsafeMutablePointer<GtkWidget>?
    private var renameFinished = false
    /// The field's text as the rename began, read back from the field: a
    /// commit of the same text changes nothing (`endRename`).
    private var renameStartText: String?
    /// Where the last right-click on the strip landed, in `tabBar`'s
    /// coordinates: where the rename field points, since libadwaita 1.1
    /// gives no way to find a tab's own widget.
    private var lastMenuPoint: (x: Double, y: Double)?

    /// Shows a file in the desktop's file manager, for the file tab menu's
    /// Reveal in File Manager: the app's, which selects it in its folder
    /// and hands it to no application. The item is greyed until it is set,
    /// and for a file that is not on this machine, which has no `LocalFile`.
    public var revealFile: (@MainActor (_ file: LocalFile) -> Void)?
    /// Opens a browser tab's page in the desktop's browser, for its menu's
    /// Open in Default Browser: the app's. Only an http or https page goes
    /// (`BrowserTab.shareURL`); the item is greyed until this is set.
    public var openInDefaultBrowser: (@MainActor (_ url: URL) -> Void)?
    /// Puts text on the clipboard, for Copy Absolute Path: the display's
    /// clipboard, as every other Copy Path in the window. A test, keeping
    /// off the clipboard, stands in for it.
    var copyText: @MainActor (_ text: String) -> Void = { _ in }

    public init(
        workspace: Workspace, agentStatus: AgentStatusSource = AgentStatusSource(), makeTabContent: @escaping TabContentFactory
    ) {
        self.workspace = workspace
        self.agentStatus = agentStatus
        self.makeTabContent = makeTabContent

        tabBarObject = adw_tab_bar_new()!
        tabBar = terminal_gtk_widget(UnsafeMutableRawPointer(tabBarObject))
        // macOS always shows the strip, even for one tab, and sizes tabs to
        // their titles rather than stretching them across the header.
        adw_tab_bar_set_autohide(tabBarObject, 0)
        adw_tab_bar_set_expand_tabs(tabBarObject, 0)
        gtk_widget_set_hexpand(tabBar, 1)
        Widgets.setAccessibleLabel(tabBar, SidebarText.tabs)
        newSessionButton = Widgets.button(
            icon: "tab-new-symbolic", tooltip: SidebarText.newSession, accessibleLabel: SidebarText.newSession
        ) {}
        adw_tab_bar_set_end_action_widget(tabBarObject, newSessionButton)

        stack = gtk_stack_new()!
        gtk_stack_set_transition_type(terminal_gtk_stack(stack), GTK_STACK_TRANSITION_TYPE_NONE)
        gtk_widget_set_vexpand(stack, 1)
        gtk_widget_set_hexpand(stack, 1)
        noProjects = EmptyState.make(
            title: SidebarText.noOpenProjects, buttonLabel: SidebarText.newProject, command: .newProject
        ) { [workspace] in Command.named(.newProject)?.run(in: workspace) }
        gtk_stack_add_named(terminal_gtk_stack(stack), noProjects, "no-projects")

        // A box rather than the stack itself, so the switcher and rename
        // popovers have a parent that unparents them when it goes.
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [stack])
        switcher = TabSwitcher(workspace: workspace, anchor: widget)

        Ownership.attach(self, to: widget)
        connectSignals()
        tabActions = ActionTable.installLocal(makeTabActions(), on: tabBar, prefix: Self.tabActionPrefix)
        installSwitcherHooks()
        presentRenameField = { [weak self] popover, entry in
            self?.popUpRenameField(popover, entry) ?? false
        }
        copyText = { [weak self] text in
            guard let self, let clipboard = gtk_widget_get_clipboard(widget) else { return }
            gdk_clipboard_set_text(clipboard, text)
        }
        // Agent states change without the workspace changing; a turn that
        // changes both renders once, in full.
        workspace.observe(alongside: agentStatus, owner: widget) { [weak self] change in
            guard let self else { return }
            switch change {
            case .model:
                render()
            case .otherOnly:
                for pages in projectPages.values { pages.reconcile() }
            }
        }
    }

    private func connectSignals() {
        GObjectSignal.connect(newSessionButton, "clicked") { [weak self] in
            guard let self else { return }
            Command.named(.newSession)?.run(in: self.workspace)
        }
        // Capture phase on the bar, so it sees the press before the tab
        // claims it for the menu; it never claims anything itself.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_SECONDARY))
        gtk_event_controller_set_propagation_phase(
            terminal_gtk_event_controller(UnsafeMutableRawPointer(click)), GTK_PHASE_CAPTURE
        )
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, x, y in
            self?.lastMenuPoint = (x, y)
        }
        gtk_widget_add_controller(tabBar, terminal_gtk_event_controller(UnsafeMutableRawPointer(click)))

        // The same for the primary button, before the press selects the tab
        // it lands on: which tab was showing, for a drag that pulls a tab
        // out of the strip to merge it there (`ProjectPages.pageDetached`).
        let press = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(press)), guint(GDK_BUTTON_PRIMARY))
        gtk_event_controller_set_propagation_phase(
            terminal_gtk_event_controller(UnsafeMutableRawPointer(press)), GTK_PHASE_CAPTURE
        )
        GObjectSignal.onPress(UnsafeMutableRawPointer(press), "pressed") { [weak self] _, _, _ in
            guard let self, let id = boundProjectID, let pages = projectPages[id] else { return }
            pages.selectionAtPress = pages.project?.selectedTabID
        }
        gtk_widget_add_controller(tabBar, terminal_gtk_event_controller(UnsafeMutableRawPointer(press)))

        GObjectSignal.connect(tabBar, "realize") { [weak self] in self?.keepTabPressesFromMovingTheWindow() }
    }

    /// The header bar's window handle that holds the strip, once found.
    private var windowHandleDrag: UnsafeMutableRawPointer?

    /// A press on a tab never moves the window.
    ///
    /// The strip sits in the header bar, inside its `GtkWindowHandle`,
    /// whose drag gesture moves the window once a press travels past the
    /// threshold and no other gesture holds it. libadwaita's tab bar holds
    /// the press while it reorders, but lets go of it the moment the tab
    /// leaves the strip to start the drag that merges it into a split
    /// (`adw-tab-box.c`, `begin_drag`) — and the handle takes it then: the
    /// window would follow the pointer, and under a window manager its move
    /// would break the drag. macOS meets the same: its strip avoids a drag
    /// session the title bar would claim as a window move. So the handle's
    /// drag is refused for a press that lands on a tab; one on the strip's
    /// empty end still moves the window, as a title bar does.
    private func keepTabPressesFromMovingTheWindow() {
        guard windowHandleDrag == nil else { return }
        var ancestor = gtk_widget_get_parent(tabBar)
        while let widget = ancestor, terminal_object_is_a(UnsafeMutableRawPointer(widget), gtk_window_handle_get_type()) == 0 {
            ancestor = gtk_widget_get_parent(widget)
        }
        guard let handle = ancestor else { return }
        let controllers = gtk_widget_observe_controllers(handle)!
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        for index in 0..<g_list_model_get_n_items(controllers) {
            guard let controller = g_list_model_get_item(controllers, index) else { continue }
            defer { g_object_unref(controller) }
            guard terminal_object_is_a(controller, gtk_gesture_drag_get_type()) != 0 else { continue }
            windowHandleDrag = controller
            GObjectSignal.onPoint(controller, "drag-begin") { [weak self] x, y in
                guard let self, self.pressLandsOnATab(handle, x, y) else { return }
                gtk_gesture_set_state(terminal_gtk_gesture(controller), GTK_EVENT_SEQUENCE_DENIED)
            }
            return
        }
    }

    /// Clears the strip's gestures once a tab dragged off it is down.
    ///
    /// The press that started the drag never ends for them: its release
    /// goes to the drag, which holds the pointer from the moment the tab
    /// leaves the strip. Left as they are, they still count that button as
    /// held, take no new press, and the strip no longer answers a click.
    /// Reset, they start again from nothing — what the release would have
    /// done.
    func resetStripGestures() {
        var widgets = [tabBar]
        while let widget = widgets.popLast() {
            let controllers = gtk_widget_observe_controllers(widget)!
            for index in 0..<g_list_model_get_n_items(controllers) {
                guard let controller = g_list_model_get_item(controllers, index) else { continue }
                if terminal_object_is_a(controller, gtk_gesture_get_type()) != 0 {
                    gtk_event_controller_reset(OpaquePointer(controller))
                }
                g_object_unref(controller)
            }
            g_object_unref(UnsafeMutableRawPointer(controllers))
            var child = gtk_widget_get_first_child(widget)
            while let next = child {
                widgets.append(next)
                child = gtk_widget_get_next_sibling(next)
            }
        }
    }

    /// Whether a point of `handle` is on one of the strip's tabs.
    func pressLandsOnATab(_ handle: UnsafeMutablePointer<GtkWidget>, _ x: Double, _ y: Double) -> Bool {
        var stripX = 0.0
        var stripY = 0.0
        guard gtk_widget_translate_coordinates(handle, tabBar, x, y, &stripX, &stripY) != 0,
              var picked = gtk_widget_pick(tabBar, stripX, stripY, GTK_PICK_DEFAULT) else { return false }
        let tabType = g_type_from_name("AdwTab")
        while picked != tabBar {
            if tabType != 0, terminal_object_is_a(UnsafeMutableRawPointer(picked), tabType) != 0 { return true }
            guard let parent = gtk_widget_get_parent(picked) else { return false }
            picked = parent
        }
        return false
    }

    private func installSwitcherHooks() {
        workspace.setHook({ [weak self] _ in self?.switcher.step(reverse: false) }, for: .tabSwitcher)
        workspace.setHook({ [weak self] _ in self?.switcher.step(reverse: true) }, for: .tabSwitcherPrevious)
    }

    // MARK: - Rendering the model

    /// Adds a tab view for each new project and drops the closed ones', has
    /// each match its project's tabs, and shows the selected one. Runs once
    /// per main-loop turn after any burst of model changes (`observe`).
    func render() {
        let projects = workspace.projects
        let live = Set(projects.map(\.id))
        let selected = workspace.selectedProject

        for (id, pages) in projectPages where !live.contains(id) {
            // Unhooked from the bar first: the bar must never point at a
            // tab view that is about to go.
            if boundProjectID == id { bindTabBar(to: nil) }
            gtk_stack_remove(terminal_gtk_stack(stack), pages.container)
            projectPages[id] = nil
        }
        for project in projects {
            let pages = projectPages[project.id] ?? addPages(for: project)
            pages.reconcile()
        }

        if let selected, let pages = projectPages[selected.id] {
            showInStack(pages.container, showsTab: !selected.tabs.isEmpty)
            bindTabBar(to: pages)
        } else {
            showInStack(noProjects, showsTab: false)
            bindTabBar(to: nil)
        }
        gtk_widget_set_sensitive(newSessionButton, selected == nil ? 0 : 1)
        // Another project shown, or the tab gone: the field goes, and like
        // any other way of leaving it, that commits what was typed — the
        // rename applies to the tab wherever it now is, and to nothing once
        // it has closed.
        if let renamingTabID, selected?.tabs.contains(where: { $0.id == renamingTabID }) != true {
            endRename(apply: true)
        }
        // The switcher is about one project's tabs; another project ends it,
        // and its list follows that project's tabs closing.
        if switcher.isOpen {
            if switcher.project !== selected {
                switcher.cancel()
            } else {
                switcher.tabsChanged()
            }
        }
        tabActions.refresh()
    }

    /// `render()` now rather than on the next turn: for the app's keyboard
    /// hand-off after a close (`AppWindow.handOffKeyboard`), whose next pane
    /// must be on screen before the keys queued behind the close are
    /// delivered — GTK gives none to an unmapped widget.
    package func renderNow() {
        render()
    }

    /// Makes `child` the stack's visible child — without the focus restore
    /// `GtkStack` does on a switch.
    ///
    /// When the outgoing child holds the keyboard, the stack hands focus to
    /// whatever last had it inside the incoming one: in a project, the pane
    /// of the tab that was showing when the project was left. A pane taking
    /// focus selects its tab in the model, so when a project and another of
    /// its tabs are selected in the same turn — a notification click, two
    /// shortcuts — that restore selects the old tab again over the new one.
    /// Clearing the focus first leaves the stack nothing to restore; the
    /// shown tab's split layout then focuses the model's pane once it is
    /// mapped (`PaneLayoutView.mapped`). With no tab to do that — an empty
    /// project, no projects — the keyboard goes to the child's first control
    /// (its New Session button), as the stack's own fallback would. macOS
    /// has no counterpart: its view for a project is built for the selected
    /// tab, never restored.
    ///
    /// The same goes for a window that focuses nothing at all: a command
    /// run from the palette leaves it so, for the layout to place the
    /// keyboard (`CommandPalette.run`), and closing the last project or the
    /// last tab from there leaves no pane to do it. Without the first
    /// control taking it, keys would go nowhere until a click.
    private func showInStack(_ child: UnsafeMutablePointer<GtkWidget>, showsTab: Bool) {
        let gtkStack = terminal_gtk_stack(stack)
        let root = gtk_widget_get_root(widget)
        if let current = gtk_stack_get_visible_child(gtkStack), current != child,
           let root, let focus = gtk_root_get_focus(root), gtk_widget_is_ancestor(focus, current) != 0 {
            gtk_root_set_focus(root, nil)
        }
        gtk_stack_set_visible_child(gtkStack, child)
        if !showsTab, let root, gtk_root_get_focus(root) == nil {
            gtk_widget_child_focus(child, GTK_DIR_TAB_FORWARD)
        }
    }

    private func addPages(for project: Project) -> ProjectPages {
        let pages = ProjectPages(project: project, makeTabContent: makeTabContent, agentStatus: agentStatus) { [weak project] in
            project?.newSession()
        }
        pages.onSetupMenu = { [weak self] pages, tab in self?.setupMenu(pages, for: tab) }
        pages.onTabDragEnded = { [weak self] in self?.resetStripGestures() }
        gtk_stack_add_named(terminal_gtk_stack(stack), pages.container, project.id.uuidString)
        projectPages[project.id] = pages
        return pages
    }

    /// The project whose tab view the strip shows.
    private(set) var boundProjectID: UUID?

    private func bindTabBar(to pages: ProjectPages?) {
        guard pages?.projectID != boundProjectID else { return }
        boundProjectID = pages?.projectID
        // Re-pointed while unmapped: libadwaita 1.1's tab box frees its tabs
        // in `set_view` with their appear animations still ticking, which
        // crashes on the next frame (switching projects within ~200 ms);
        // unmapping skips those animations and starts none. (Window shell.)
        let shown = gtk_widget_get_visible(tabBar)
        gtk_widget_set_visible(tabBar, 0)
        adw_tab_bar_set_view(tabBarObject, pages?.tabView)
        gtk_widget_set_visible(tabBar, shown)
    }

    /// The tab view of `project`, for the app's checks and the tests.
    func pages(for project: Project) -> ProjectPages? { projectPages[project.id] }

    // MARK: - Tab context menu

    static let tabActionPrefix = "tab"

    /// The tab the menu was opened on, in the selected project.
    var menuTab: (project: Project, tab: PaneTab)? {
        guard let project = workspace.selectedProject, let pages = projectPages[project.id],
              let tabID = pages.menuTabID, let tab = project.tabs.first(where: { $0.id == tabID })
        else { return nil }
        return (project, tab)
    }

    /// The items for `tab`'s menu, as macOS builds it: Use Automatic Title
    /// appears only for a renamed tab, Reveal in File Manager and Copy
    /// Absolute Path only for a tab showing a file, and Open in Default
    /// Browser and Copy Address only for a browser showing a page; the rest
    /// are always there and greyed when they would do nothing (see
    /// `makeTabActions`).
    func tabMenuItems(for tab: PaneTab) -> [MenuItem] {
        func item(_ label: String, _ name: String) -> MenuItem {
            .action(label, "\(Self.tabActionPrefix).\(name)")
        }
        var naming = [item(SidebarText.renameEllipsis, "rename")]
        if tab.customName != nil { naming.append(item(SidebarText.useAutomaticTitle, "automatic-title")) }
        var sections: [MenuItem] = [.section(naming)]
        if case .file = tab.focusedContent {
            sections.append(.section([
                item(SidebarText.revealInFileManager, "reveal-file"),
                item(SidebarText.copyAbsolutePath, "copy-path"),
            ]))
        }
        if let browser = Self.browser(of: tab), !browser.urlString.isEmpty {
            sections.append(.section([
                item(SidebarText.openInDefaultBrowser, "open-in-default-browser"),
                item(SidebarText.copyAddress, "copy-address"),
            ]))
        }
        return sections + [
            .section([
                item(SidebarText.close, "close"),
                item(SidebarText.closeOthers, "close-others"),
                item(SidebarText.closeTabsToTheRight, "close-to-right"),
            ]),
            .section([item(SidebarText.closeFiles, "close-files"), item(SidebarText.closeDiffs, "close-diffs")]),
            .section([item(SidebarText.closeAll, "close-all")]),
        ]
    }

    /// The file a tab shows, for its file items.
    private static func file(of tab: PaneTab) -> FileTab? {
        if case .file(let file) = tab.focusedContent { return file }
        return nil
    }

    /// The browser a tab shows, for its browser items.
    private static func browser(of tab: PaneTab) -> BrowserTab? {
        if case .browser(let browser) = tab.focusedContent { return browser }
        return nil
    }

    /// The tab bar is about to show `tab`'s menu: fill the menu for it and
    /// grey what does not apply.
    private func setupMenu(_ pages: ProjectPages, for tab: PaneTab) {
        let menu = pages.menu
        g_menu_remove_all(terminal_g_menu(UnsafeMutableRawPointer(menu)))
        for case let .section(items, label) in tabMenuItems(for: tab) {
            let section = Menus.make(items)
            g_menu_append_section(
                terminal_g_menu(UnsafeMutableRawPointer(menu)), label,
                terminal_g_menu_model(UnsafeMutableRawPointer(section))
            )
            g_object_unref(UnsafeMutableRawPointer(section))
        }
        tabActions.refresh()
    }

    private func makeTabActions() -> [ActionCommand] {
        func command(
            _ name: String, isEnabled: @escaping @MainActor (Project, PaneTab) -> Bool = { _, _ in true },
            run: @escaping @MainActor (ProjectTabsView, Project, PaneTab) -> Void
        ) -> ActionCommand {
            ActionCommand(
                name: name,
                isEnabled: { [weak self] in
                    guard let target = self?.menuTab else { return false }
                    return isEnabled(target.project, target.tab)
                },
                run: { [weak self] in
                    guard let self, let target = self.menuTab else { return }
                    run(self, target.project, target.tab)
                }
            )
        }
        return [
            command("rename") { view, _, tab in view.beginRename(of: tab) },
            command("automatic-title", isEnabled: { _, tab in tab.customName != nil }) { _, _, tab in
                tab.rename(to: nil)
            },
            // A file on another host, or Git's bytes, has no folder here to
            // show it in.
            command("reveal-file", isEnabled: { [weak self] _, tab in
                self?.revealFile != nil && Self.file(of: tab)?.file.localFile != nil
            }) { view, _, tab in
                guard let file = Self.file(of: tab)?.file.localFile else { return }
                view.revealFile?(file)
            },
            command("copy-path", isEnabled: { _, tab in Self.file(of: tab) != nil }) { view, _, tab in
                guard let file = Self.file(of: tab) else { return }
                view.copyText(file.path)
            },
            // macOS greys it for a page another browser cannot open: only
            // http and https go.
            command("open-in-default-browser", isEnabled: { [weak self] _, tab in
                self?.openInDefaultBrowser != nil && Self.browser(of: tab)?.shareURL != nil
            }) { view, _, tab in
                guard let url = Self.browser(of: tab)?.shareURL else { return }
                view.openInDefaultBrowser?(url)
            },
            command("copy-address", isEnabled: { _, tab in Self.browser(of: tab)?.isBlank == false }) { view, _, tab in
                guard let address = Self.browser(of: tab)?.urlString, !address.isEmpty else { return }
                view.copyText(address)
            },
            command("close") { _, project, tab in project.close(tab) },
            command("close-others", isEnabled: { project, _ in project.tabs.count > 1 }) { _, project, tab in
                project.closeOthers(tab)
            },
            command("close-to-right", isEnabled: { project, tab in project.tabs.last?.id != tab.id }) { _, project, tab in
                project.closeToRight(of: tab)
            },
            command("close-files", isEnabled: { project, _ in project.hasFiles }) { _, project, _ in
                project.closeFiles()
            },
            command("close-diffs", isEnabled: { project, _ in project.hasDiffs }) { _, project, _ in
                project.closeDiffs()
            },
            command("close-all") { _, project, _ in project.closeAll() },
        ]
    }

    // MARK: - Renaming a tab

    /// Opens a field over the strip, filled with the tab's title: Return
    /// commits, Escape cancels, and closing it any other way commits, as
    /// macOS's inline field commits on losing focus. libadwaita 1.1 tabs
    /// cannot hold an entry, so the field is a popover pointing where the
    /// menu was opened.
    ///
    /// Nothing is renaming unless the field is up: with the tabs off screen
    /// the request is dropped, rather than leaving a rename no field can end.
    func beginRename(of tab: PaneTab) {
        endRename(apply: false)
        let (popover, entry) = makeRenamePopoverIfNeeded()
        // The real title, whole, which the field edits — not the one shown,
        // and not a prefix of it, which a commit would make the name.
        gtk_editable_set_text(terminal_gtk_editable(entry), tab.displayTitle ?? "")
        renameStartText = gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } ?? ""
        guard presentRenameField(popover, entry) else { return }
        renamingTabID = tab.id
        renameFinished = false
    }

    /// Pops the rename field up over the strip, focused with its text
    /// selected; false, showing nothing, while the tabs are not on screen.
    /// A test, having no screen, stands in for it.
    var presentRenameField: @MainActor (
        _ popover: UnsafeMutablePointer<GtkWidget>, _ entry: UnsafeMutablePointer<GtkWidget>
    ) -> Bool = { _, _ in false }

    private func popUpRenameField(
        _ popover: UnsafeMutablePointer<GtkWidget>, _ entry: UnsafeMutablePointer<GtkWidget>
    ) -> Bool {
        guard gtk_widget_get_mapped(widget) != 0 else { return false }
        var rect = GdkRectangle(x: 0, y: 0, width: 1, height: 1)
        var x = 0.0
        var y = 0.0
        let point = lastMenuPoint ?? (Double(gtk_widget_get_width(tabBar)) / 2, Double(gtk_widget_get_height(tabBar)))
        if gtk_widget_translate_coordinates(tabBar, widget, point.x, point.y, &x, &y) != 0 {
            rect.x = Int32(x)
            rect.y = Int32(y)
        }
        gtk_popover_set_pointing_to(terminal_gtk_popover(popover), &rect)
        gtk_popover_set_position(terminal_gtk_popover(popover), GTK_POS_BOTTOM)
        gtk_popover_popup(terminal_gtk_popover(popover))
        gtk_widget_grab_focus(entry)
        gtk_editable_select_region(terminal_gtk_editable(entry), 0, -1)
        return true
    }

    /// Ends the rename: applies the field's text (empty means automatic)
    /// when `apply`, and closes the field.
    ///
    /// A field left as it began changes nothing: reopening Rename and
    /// clicking away must not fix an automatic title as the tab's name, nor
    /// replace a name with what the field could hold of it. (macOS's field
    /// commits whatever it holds, so there the same clicks do fix an
    /// automatic title.)
    func endRename(apply: Bool) {
        guard let tabID = renamingTabID, !renameFinished else { return }
        renameFinished = true
        renamingTabID = nil
        if apply, let entry = renameEntry,
           let tab = workspace.projects.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }) {
            let text = gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } ?? ""
            if text != renameStartText { tab.rename(to: text) }
        }
        if let renamePopover, gtk_widget_get_visible(renamePopover) != 0 {
            gtk_popover_popdown(terminal_gtk_popover(renamePopover))
        }
    }

    private func makeRenamePopoverIfNeeded() -> (UnsafeMutablePointer<GtkWidget>, UnsafeMutablePointer<GtkWidget>) {
        if let renamePopover, let renameEntry { return (renamePopover, renameEntry) }
        let entry = gtk_entry_new()!
        Widgets.setAccessibleLabel(entry, SidebarText.rename)
        gtk_editable_set_width_chars(terminal_gtk_editable(entry), 24)
        GObjectSignal.connect(entry, "activate") { [weak self] in self?.endRename(apply: true) }
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard keyval == UInt32(GDK_KEY_Escape) else { return false }
            self?.endRename(apply: false)
            return true
        }
        gtk_widget_add_controller(entry, keys)

        let popover = gtk_popover_new()!
        gtk_popover_set_child(terminal_gtk_popover(popover), entry)
        gtk_widget_set_parent(popover, widget)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            // A click outside, or focus leaving: commit, as macOS does.
            self?.endRename(apply: true)
        }
        renamePopover = popover
        renameEntry = entry
        return (popover, entry)
    }
}
