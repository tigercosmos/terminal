//
//  ProjectTabsView.swift
//  TerminalLinux
//
//  Ported from the tab strip and empty states of terminal/ContentView.swift
//  at 776b0ae.
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// The selected project's tabs: the content area (`widget`) showing the
/// selected tab, and the tab strip (`tabBar`) for the header bar.
///
/// One page stack per project (`ProjectPages`), all kept in a `GtkStack`
/// for as long as their project is open. Switching projects switches the
/// stack's visible child, so no terminal is unparented by it — a GL pane
/// would otherwise unrealize and realize again on every switch.
///
/// The strip is one `TabStrip`, the macOS strip's look and gestures, shown
/// for the selected project: the header holds one widget the app places
/// once, and showing another project rebuilds only its small tab items,
/// never the pages.
///
/// The model decides everything; the strip and the pages show it. The tab
/// context menu has the macOS items the model supports — Rename…, Use
/// Automatic Title, Reveal in File Manager and Copy Absolute Path for a
/// file, Open in Default Browser and Copy Address for a browser, Close,
/// Close Others, Close Tabs to the Right, Close Files, Close Diffs, Close
/// All — with the same enabled rules. A tab dragged off the strip and
/// dropped on a pane merges into that tab's split (`TabStrip`,
/// `ProjectPages`, `PaneLayoutView.performTabDrop`). Ctrl+Tab is
/// `TabSwitcher`, run through the workspace hooks this view installs.
///
/// Ownership: `widget` owns this view (attached at init, as `ShellView`
/// asks; attaching again is harmless). `tabBar` is the strip's widget,
/// which owns the strip: the app parents it in the header bar. The
/// workspace is held strongly — it never refers back but through the
/// switcher hooks, which hold the view weakly.
public final class ProjectTabsView: ShellView {
    public let widget: UnsafeMutablePointer<GtkWidget>
    /// The tab strip, for the window's header bar. Floating until parented.
    public let tabBar: UnsafeMutablePointer<GtkWidget>
    public let workspace: Workspace
    /// Where each tab's agent indicator comes from.
    public let agentStatus: AgentStatusSource

    let strip: TabStrip
    let stack: UnsafeMutablePointer<GtkWidget>
    let noProjects: UnsafeMutablePointer<GtkWidget>
    var newSessionButton: UnsafeMutablePointer<GtkWidget> { strip.newSessionButton }
    private(set) var projectPages: [UUID: ProjectPages] = [:]
    private let makeTabContent: TabContentFactory
    private(set) var tabActions: ActionTable!
    let switcher: TabSwitcher

    /// The tab whose name is being edited, and the field it is edited in.
    var renamingTabID: UUID? { strip.renamingTabID }
    var renameEntry: UnsafeMutablePointer<GtkWidget>? { strip.renameEntry }
    /// The tab the context menu was last opened on.
    private(set) var menuTabID: UUID?
    /// The menu open on a tab, while it is.
    private(set) var tabMenu: UnsafeMutablePointer<GtkWidget>?
    /// The pages a dragged tab was last offered to: the ones to clear when
    /// the drag leaves, though another project is shown by then.
    private weak var dragPages: ProjectPages?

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

        strip = TabStrip(agentStatus: agentStatus) { [workspace] in
            Command.named(.newSession)?.run(in: workspace)
        }
        tabBar = strip.widget

        stack = gtk_stack_new()!
        gtk_stack_set_transition_type(terminal_gtk_stack(stack), GTK_STACK_TRANSITION_TYPE_NONE)
        gtk_widget_set_vexpand(stack, 1)
        gtk_widget_set_hexpand(stack, 1)
        noProjects = EmptyState.make(
            title: SidebarText.noOpenProjects, buttonLabel: SidebarText.newProject, command: .newProject
        ) { [workspace] in Command.named(.newProject)?.run(in: workspace) }
        gtk_stack_add_named(terminal_gtk_stack(stack), noProjects, "no-projects")

        // A box rather than the stack itself, so the switcher's popover has
        // a parent that unparents it when it goes.
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [stack])
        switcher = TabSwitcher(workspace: workspace, anchor: widget)

        Ownership.attach(self, to: widget)
        connectSignals()
        tabActions = ActionTable.installLocal(makeTabActions(), on: tabBar, prefix: Self.tabActionPrefix)
        installSwitcherHooks()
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
                strip.show(workspace.selectedProject)
            }
        }
    }

    private func connectSignals() {
        strip.onMenu = { [weak self] tabID, point in self?.showMenu(for: tabID, at: point) }
        strip.onTabDragMoved = { [weak self] point, widget, tabID in
            guard let self, let pages = selectedPages else { return false }
            if dragPages !== pages { dragPages?.clearTabDrop() }
            dragPages = pages
            return pages.tabDragMoved(to: point, of: widget, from: tabID)
        }
        strip.onTabDrop = { [weak self] point, widget, tabID in
            guard let self, let pages = selectedPages else { return false }
            return pages.performTabDrop(tabID, at: point, of: widget)
        }
        strip.onTabDragCleared = { [weak self] in
            self?.dragPages?.clearTabDrop()
            self?.dragPages = nil
        }
        // The keyboard goes back to the shown tab, which puts it in its
        // focused pane (`PaneLayoutView`), as after closing a macOS field.
        strip.onRenameEnded = { [weak self] in
            guard let self, let page = selectedPages?.shownPage else { return }
            gtk_widget_child_focus(page, GTK_DIR_TAB_FORWARD)
        }
        // A few file icons are drawn differently on a light background, and
        // every one is a texture for the display's scale.
        FileTypeIconImage.whenAppearanceChanges(strip) { [weak strip] in strip?.redrawIcons() }
        GObjectSignal.onNotify(UnsafeMutableRawPointer(tabBar), property: "scale-factor") { [weak strip] in
            strip?.redrawIcons()
        }
    }

    /// The selected project's pages.
    private var selectedPages: ProjectPages? {
        workspace.selectedProject.flatMap { projectPages[$0.id] }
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
            gtk_stack_remove(terminal_gtk_stack(stack), pages.container)
            projectPages[id] = nil
        }
        for project in projects {
            let pages = projectPages[project.id] ?? addPages(for: project)
            pages.reconcile()
        }

        if let selected, let pages = projectPages[selected.id] {
            showInStack(pages.container, showsTab: !selected.tabs.isEmpty)
        } else {
            showInStack(noProjects, showsTab: false)
        }
        // Another project shown, or the tab gone, ends a rename: like any
        // other way of leaving the field, that commits what was typed.
        strip.show(selected)
        if let menuTabID, selected?.tabs.contains(where: { $0.id == menuTabID }) != true {
            closeMenu()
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
        let pages = ProjectPages(project: project, makeTabContent: makeTabContent) { [weak project] in
            project?.newSession()
        }
        gtk_stack_add_named(terminal_gtk_stack(stack), pages.container, project.id.uuidString)
        projectPages[project.id] = pages
        return pages
    }

    /// The pages of `project`, for the app's checks and the tests.
    func pages(for project: Project) -> ProjectPages? { projectPages[project.id] }

    // MARK: - What the strip shows

    /// One tab as the strip shows it, for the app's checks: what a person
    /// sees, read from the widgets rather than the model.
    public struct StripTab {
        public let tabID: UUID
        public let title: String
        public let tooltip: String?
        /// The split's pane count, 1 for a single pane (no count shown).
        public let paneCount: Int
        public let isSelected: Bool
        /// The unsaved dot, where the close button is not over it.
        public let isDirty: Bool
        public let agent: AgentBadgeState?
        public let isRenaming: Bool
        public let widget: UnsafeMutablePointer<GtkWidget>
        public let icon: UnsafeMutablePointer<GtkWidget>
        public let titleWidget: UnsafeMutablePointer<GtkWidget>
        public let renameField: UnsafeMutablePointer<GtkWidget>
    }

    /// The selected project's tabs, in the strip's order.
    public var stripTabs: [StripTab] {
        var tabs: [StripTab] = []
        var child = gtk_widget_get_first_child(strip.box)
        while let widget = child {
            if let item = strip.items.values.first(where: { $0.root == widget }) {
                tabs.append(StripTab(
                    tabID: item.tabID, title: item.title, tooltip: item.tooltip, paneCount: item.paneCountShown,
                    isSelected: item.isSelected, isDirty: item.isDirty, agent: item.agentBadge.state,
                    isRenaming: item.isRenaming, widget: item.root, icon: item.icon, titleWidget: item.titleLabel,
                    renameField: item.renameEntry
                ))
            }
            child = gtk_widget_get_next_sibling(widget)
        }
        return tabs
    }

    public func stripTab(_ tabID: UUID) -> StripTab? {
        stripTabs.first { $0.tabID == tabID }
    }

    // MARK: - Tab context menu

    static let tabActionPrefix = "tab"

    /// The tab the menu was opened on, in the selected project.
    var menuTab: (project: Project, tab: PaneTab)? {
        guard let project = workspace.selectedProject, let tabID = menuTabID,
              let tab = project.tabs.first(where: { $0.id == tabID })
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

    /// Opens `tabID`'s menu at `point` of the strip's tabs, with what does
    /// not apply greyed. Its items' actions are the strip's (`tab.…`).
    func showMenu(for tabID: UUID, at point: CGPoint) {
        guard let tab = prepareMenu(for: tabID) else { return }
        let model = Menus.make(tabMenuItems(for: tab))
        defer { g_object_unref(UnsafeMutableRawPointer(model)) }
        let popover = Menus.popover(model, at: (point.x, point.y), in: strip.box)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            guard let self, tabMenu == popover else { return }
            tabMenu = nil
        }
        tabMenu = popover
    }

    /// Makes the menu's actions act on `tabID`, and greys what does not
    /// apply to it: the tab, or nil for one not in the selected project.
    @discardableResult
    func prepareMenu(for tabID: UUID) -> PaneTab? {
        guard let tab = workspace.selectedProject?.tabs.first(where: { $0.id == tabID }) else { return nil }
        closeMenu()
        menuTabID = tabID
        tabActions.refresh()
        return tab
    }

    func closeMenu() {
        guard let tabMenu else { return }
        gtk_popover_popdown(terminal_gtk_popover(tabMenu))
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
            command("rename") { view, _, tab in view.beginRenameAfterMenu(of: tab) },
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

    /// Swaps the tab's title in the strip for a field holding it: Return
    /// commits, Escape cancels, and leaving it any other way commits, as
    /// macOS's inline field does. With the tab not in the strip the request
    /// is dropped, rather than leaving a rename no field can end.
    func beginRename(of tab: PaneTab) {
        strip.beginRename(of: tab)
    }

    /// Rename… from the tab's menu: the field opens once the menu has gone.
    /// GTK runs the item while the menu is closing, and the menu's going
    /// gives the keyboard back to where it was before — the terminal —
    /// which, were the field already open, would take the keyboard from it
    /// and so end the rename the moment it began. Another menu opened in
    /// between drops the request: the field would open under it.
    func beginRenameAfterMenu(of tab: PaneTab) {
        let tabID = tab.id
        GLibTimeout.once(after: 0) { [weak self] in
            guard let self, tabMenu == nil, let tab = workspace.selectedProject?.tabs.first(where: { $0.id == tabID }) else { return }
            beginRename(of: tab)
        }
    }

    /// Ends the rename: applies the field's text (empty means automatic)
    /// when `apply`, and puts the title back.
    func endRename(apply: Bool) {
        strip.endRename(apply: apply)
    }
}
