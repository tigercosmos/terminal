//
//  ProjectSidebarView.swift
//  TerminalLinux
//
//  Ported from terminal/SidebarView.swift at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// The projects list: one row per project in workspace order, the selected
/// one highlighted, with a footer to open a new project.
///
/// Port of the macOS `SidebarView`. What it does, and where:
/// - **Selection** follows `workspace.selectedProjectID` and drives it: a
///   click or the arrow keys select, the model selecting from anywhere else
///   (Alt+N, a notification) moves the highlight.
/// - **Reorder** by dragging a row onto another, or Ctrl+Shift+Up/Down on the
///   selected row; both call `Workspace.moveProject`.
/// - **Rename** inline (the context menu, or F2), as on macOS: Return
///   commits, Escape cancels, leaving the field commits.
/// - **Context menu** (right-click, Menu or Shift+F10): the macOS items the
///   model supports — New Session, Rename…, Use Automatic Title, Set Project
///   Directory…, Use Automatic Directory, Close Project.
/// - **Close** with the hover button, the menu, or Alt+W from the
///   command table; never confirmed, as on macOS.
/// - **Agents**: each row's badge, and the Agents section below the list
///   (`AgentsSection`), from `agentStatus`.
///
/// The list is a `GtkListView` over a `ListStore` of the workspace's
/// projects. A model change re-splices only what moved, and refreshes the
/// visible rows' text in place, so a streaming title never rebuilds the list
/// or loses keyboard focus.
///
/// Keys: the command table's own keys work everywhere through the app. The
/// few here — F2, Ctrl+Shift+Up/Down, Menu, Shift+F10 — are local to the
/// sidebar (a `GtkShortcutController` with local scope), so a terminal never
/// loses them; `ProjectSidebarView.localShortcuts` lists them, and the tests
/// check none collides with the table.
///
/// Ownership: `widget` owns this view (attached at init, as `ShellView`
/// asks of whoever places it; attaching again is harmless). The view holds
/// the workspace strongly — the app owns both, and the workspace never refers
/// back — and its own widgets weakly. Every closure captures it weakly.
public final class ProjectSidebarView: ShellView {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let workspace: Workspace
    /// Where the rows' agent badges and the Agents section come from.
    public let agentStatus: AgentStatusSource
    /// Every running agent, below the projects.
    let agents: AgentsSection
    /// The Agents section's widget, for the app's checks.
    public var agentsWidget: UnsafeMutablePointer<GtkWidget> { agents.widget }

    /// Asks the user for a directory to pin `project` to, and calls `choose`
    /// with it — never when the user cancels. The default is a
    /// `GtkFileChooserNative` over the window; tests replace it with a
    /// recorder, since a check must never put a dialog on a display.
    public var chooseDirectory: @MainActor (_ project: Project, _ choose: @escaping @MainActor (String) -> Void) -> Void

    let list: UnsafeMutablePointer<GtkWidget>
    let store = ListStore<Project>()
    let emptyLabel: UnsafeMutablePointer<GtkWidget>
    let newProjectButton: UnsafeMutablePointer<GtkWidget>
    let settingsButton: UnsafeMutablePointer<GtkWidget>
    private(set) var actions: ActionTable!

    /// The project whose name is being edited, if any.
    private(set) var renamingProjectID: UUID?
    /// The project a context menu was opened on. Cleared once the menu has
    /// closed and its item has run; while nil, the actions apply to the
    /// selected project, which is what the keyboard shortcuts want.
    private(set) var menuTargetID: UUID?
    /// Counts the menus opened, so a menu's delayed end leaves a newer
    /// menu's target alone.
    private var menuSerial = 0
    /// The project a row drag is carrying, from its start until it ends
    /// however it ends; nil while no row of this sidebar is being dragged.
    private(set) var draggedProjectID: UUID?

    /// The rows GTK has set up, which the view refreshes without owning.
    private let rows = RowRegistry()
    /// Set while the view pushes the model's state into the list, so the
    /// selection changes that causes are not taken for the user's.
    private var isApplying = false

    public init(workspace: Workspace, agentStatus: AgentStatusSource = AgentStatusSource()) {
        self.workspace = workspace
        self.agentStatus = agentStatus
        agents = AgentsSection(source: agentStatus, workspace: workspace)

        let rows = self.rows
        list = ListView.make(
            store, selection: .single,
            // Rows are made by the factory, which exists before `self` does;
            // the registry hands each one the view once there is one.
            setup: { rows.adopt(ProjectSidebarRow()) },
            root: { $0.root },
            bind: { row, project in row.bind(project) },
            unbind: { row, _ in row.unbind() }
        )
        Widgets.addClasses(list, [CSSClass.navigationSidebar])
        Widgets.setAccessibleLabel(list, SidebarText.projects)
        let scrolled = Widgets.scrolled(list)
        gtk_widget_set_vexpand(scrolled, 1)

        emptyLabel = Widgets.label(SidebarText.noOpenProjects, classes: [CSSClass.dimLabel], xalign: 0.5, wraps: true)
        gtk_widget_set_margin_top(emptyLabel, 24)
        gtk_widget_set_margin_start(emptyLabel, 12)
        gtk_widget_set_margin_end(emptyLabel, 12)
        gtk_widget_set_valign(emptyLabel, GTK_ALIGN_START)

        newProjectButton = Widgets.button(
            icon: "list-add-symbolic", tooltip: SidebarText.newProject, accessibleLabel: SidebarText.newProject
        ) {}
        settingsButton = Widgets.button(
            icon: "emblem-system-symbolic", tooltip: SidebarText.settings, accessibleLabel: SidebarText.settings
        ) {}
        let spacer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        gtk_widget_set_hexpand(spacer, 1)
        let footer = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 2, [newProjectButton, spacer, settingsButton],
            classes: [CSSClass.toolbar]
        )

        widget = Widgets.box(
            GTK_ORIENTATION_VERTICAL,
            [emptyLabel, scrolled, agents.widget, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, footer],
            classes: [CSSClass.sidebar]
        )
        // The rows' name labels expand to push the hint to the edge, and
        // GTK propagates that up; set explicitly, it stops here, so the
        // sidebar takes the width its parent gives it rather than half the
        // window.
        gtk_widget_set_hexpand(widget, 0)

        chooseDirectory = { _, _ in }
        chooseDirectory = { [weak self] project, choose in
            guard let self else { return }
            DirectoryChooser.present(
                title: SidebarText.chooseDirectory(for: project.shownName),
                from: self.widget,
                startingAt: project.customDirectory ?? project.selectedSession?.currentDirectoryPath,
                choose: choose
            )
        }

        rows.view = self
        Ownership.attach(self, to: widget)
        connectSignals()
        actions = ActionTable.installLocal(makeActions(), on: widget, prefix: Self.actionPrefix)
        // Agent states change without the workspace changing; a turn that
        // changes both renders once, in full.
        workspace.observe(alongside: agentStatus, owner: widget) { [weak self] change in
            guard let self else { return }
            switch change {
            case .model:
                render()
            case .otherOnly:
                refreshRows()
                agents.render()
            }
        }
    }

    private func connectSignals() {
        GObjectSignal.connect(newProjectButton, "clicked") { [weak self] in
            guard let self else { return }
            Command.named(.newProject)?.run(in: self.workspace)
        }
        GObjectSignal.connect(settingsButton, "clicked") { [weak self] in
            guard let self else { return }
            Command.named(.settings)?.run(in: self.workspace)
        }
        ListView.onSelectionChanged(list) { [weak self] in self?.selectionChanged() }
    }

    // MARK: - Rendering the model

    /// Pushes the model into the list: the projects in order, each visible
    /// row's text, the selection, and which actions apply. Runs once per
    /// main-loop turn after any burst of model changes (`observe`).
    func render() {
        isApplying = true
        defer { isApplying = false }

        let projects = workspace.projects
        store.update(projects)
        // A renamed project that has since closed has nothing to rename.
        if let renaming = renamingProjectID, !projects.contains(where: { $0.id == renaming }) {
            renamingProjectID = nil
        }
        refreshRows()
        // Project names, tab titles and focus are the rows' second line
        // and highlight.
        agents.render()

        let selected = projects.firstIndex { $0.id == workspace.selectedProjectID }.map(UInt32.init)
        if ListView.selectedPositions(of: list) != (selected.map { [$0] } ?? []) {
            ListView.select(list, position: selected)
        }
        gtk_widget_set_visible(emptyLabel, projects.isEmpty ? 1 : 0)
        actions.refresh()
    }

    private func refreshRows() {
        for row in rows.live { row.refresh() }
    }

    /// The selection moved in the list. Only the user moves it while the
    /// view is not applying the model, so this is a request to select.
    private func selectionChanged() {
        guard !isApplying else { return }
        guard let position = ListView.selectedPositions(of: list).first,
              let project = ListView.element(of: list, at: position, as: Project.self)
        else {
            // Ctrl+click can clear a single selection; the model always has
            // one while there are projects, so put it back.
            render()
            return
        }
        workspace.select(projectID: project.id)
    }

    /// The Alt+N hint for the first nine rows, as GTK spells the key.
    func selectionHint(for project: Project) -> String? {
        guard let index = workspace.projects.firstIndex(where: { $0.id == project.id }), index < 9,
              let accel = Command.named(.selectProject(index + 1))?.accelerators.first
        else { return nil }
        return ActionTable.label(forAccel: accel)
    }

    /// Rows currently showing a project, for tests and the menu key.
    func row(for projectID: UUID) -> ProjectSidebarRow? {
        rows.live.first { $0.project?.id == projectID }
    }

    // MARK: - Actions

    static let actionPrefix = "sidebar"

    /// The keys the sidebar binds itself, local to it. Kept apart from the
    /// command table because they mean something only with focus here.
    public static let localShortcuts: [(action: String, accels: [String])] = [
        ("rename", ["F2"]),
        ("move-up", ["<Control><Shift>Up"]),
        ("move-down", ["<Control><Shift>Down"]),
        ("menu", ["Menu", "<Shift>F10"]),
    ]

    /// The project the actions apply to: the one a menu is open on, else
    /// the selected one.
    var targetProject: Project? {
        let id = menuTargetID ?? workspace.selectedProjectID
        return workspace.projects.first { $0.id == id }
    }

    private func makeActions() -> [ActionCommand] {
        func accels(_ name: String) -> [String] {
            Self.localShortcuts.first { $0.action == name }?.accels ?? []
        }
        func command(
            _ name: String, isEnabled: @escaping @MainActor (ProjectSidebarView, Project) -> Bool = { _, _ in true },
            run: @escaping @MainActor (ProjectSidebarView, Project) -> Void
        ) -> ActionCommand {
            ActionCommand(
                name: name, accels: accels(name),
                isEnabled: { [weak self] in
                    guard let self, let project = self.targetProject else { return false }
                    return isEnabled(self, project)
                },
                run: { [weak self] in
                    guard let self, let project = self.targetProject else { return }
                    run(self, project)
                }
            )
        }
        return [
            command("new-session") { view, project in
                view.workspace.select(projectID: project.id)
                project.newSession()
            },
            command("rename", isEnabled: { view, _ in view.renamingProjectID == nil }) { view, project in
                // From the menu the field opens once the menu has gone: GTK
                // runs the item while the menu is closing, and the menu's
                // going gives the keyboard back to where it was — which,
                // were the field already open, would take the keyboard from
                // it and so end the rename the moment it began. F2 has no
                // menu to wait for. A menu opened or a rename begun in
                // between drops the request: it is no longer what was asked.
                guard view.menuTargetID != nil else { return view.beginRename(of: project) }
                let projectID = project.id
                let menu = view.menuSerial
                GLibTimeout.once(after: 0) { [weak view] in
                    guard let view, view.menuSerial == menu, view.renamingProjectID == nil,
                          let project = view.workspace.projects.first(where: { $0.id == projectID }) else { return }
                    view.beginRename(of: project)
                }
            },
            command("automatic-title", isEnabled: { _, project in project.customName != nil }) { _, project in
                project.rename(to: nil)
            },
            command("set-directory") { view, project in
                view.chooseDirectory(project) { [weak project] path in project?.setCustomDirectory(path) }
            },
            command("automatic-directory", isEnabled: { _, project in project.customDirectory != nil }) { _, project in
                project.setCustomDirectory(nil)
            },
            command("close") { view, project in view.closeProject(project) },
            command("move-up", isEnabled: { view, project in view.neighbour(of: project, by: -1) != nil }) { view, project in
                view.move(project, by: -1)
            },
            command("move-down", isEnabled: { view, project in view.neighbour(of: project, by: 1) != nil }) { view, project in
                view.move(project, by: 1)
            },
            command("menu") { view, project in
                guard let row = view.row(for: project.id) else { return }
                let width = Double(gtk_widget_get_width(row.root))
                let height = Double(gtk_widget_get_height(row.root))
                view.showContextMenu(for: project, at: (width / 2, height / 2), in: row.root)
            },
        ]
    }

    /// The context menu for `project`, as macOS builds it: optional items
    /// appear only when they would do something.
    func contextMenuItems(for project: Project) -> [MenuItem] {
        func item(_ label: String, _ name: String) -> MenuItem {
            .action(label, "\(Self.actionPrefix).\(name)")
        }
        var naming = [item(SidebarText.renameEllipsis, "rename")]
        if project.customName != nil { naming.append(item(SidebarText.useAutomaticTitle, "automatic-title")) }
        var directory = [item(SidebarText.setProjectDirectory, "set-directory")]
        if project.customDirectory != nil {
            directory.append(item(SidebarText.useAutomaticDirectory, "automatic-directory"))
        }
        return [
            .section([item(SidebarText.newSession, "new-session")]),
            .section(naming),
            .section(directory),
            .section([item(SidebarText.closeProject, "close")]),
        ]
    }

    /// Targets the actions at `project` and pops its menu up at `point` in
    /// `anchor`. Returns the popover, or nil, targeting nothing, when
    /// `anchor` is not on screen: a target with no menu to close would
    /// never be cleared, and F2 or Ctrl+Shift+Up would act on that project
    /// rather than the selected one.
    @discardableResult
    func showContextMenu(
        for project: Project, at point: (x: Double, y: Double), in anchor: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget>? {
        guard gtk_widget_get_mapped(anchor) != 0 else { return nil }
        // Before the menu is built: its items take their greyed states
        // from the actions as they are when it pops up.
        let menu = prepareMenu(for: project)
        let model = Menus.make(contextMenuItems(for: project))
        defer { g_object_unref(UnsafeMutableRawPointer(model)) }
        let popover = Menus.popover(model, at: point, in: anchor)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            // After the chosen item has run: GTK closes the menu first and
            // activates the item next, in the same turn.
            GLibTimeout.once(after: 0) { [weak self] in self?.endMenu(menu) }
        }
        return popover
    }

    /// Points the actions at `project` and refreshes their enabled states,
    /// which is what greys the menu's items. Returns the menu's number, for
    /// `endMenu`.
    @discardableResult
    func prepareMenu(for project: Project) -> Int {
        menuSerial += 1
        menuTargetID = project.id
        actions.refresh()
        return menuSerial
    }

    /// Points the actions back at the selection — unless `menu` is given
    /// and a later menu has opened since: a menu's end runs an idle after
    /// it closes, and must not clear the target of the menu opened in
    /// between.
    func endMenu(_ menu: Int? = nil) {
        guard menu == nil || menu == menuSerial else { return }
        menuTargetID = nil
        actions.refresh()
    }

    // MARK: - Operations

    func closeProject(_ project: Project) {
        if renamingProjectID == project.id { renamingProjectID = nil }
        workspace.close(project)
    }

    /// A row's drag began, carrying `projectID`.
    func projectDragBegan(_ projectID: UUID) {
        draggedProjectID = projectID
    }

    /// The drag is over: dropped here, anywhere else, or cancelled.
    func projectDragEnded() {
        draggedProjectID = nil
    }

    /// Drops project `draggedID` onto `target`'s row. False, changing
    /// nothing, unless it is the project this sidebar's own drag carries —
    /// the same UUID as text from another application is not a drag of a
    /// row — or for a drop on itself.
    func dropProject(_ draggedID: UUID, onto target: Project) -> Bool {
        guard draggedID == draggedProjectID, draggedID != target.id,
              workspace.projects.contains(where: { $0.id == draggedID }) else {
            return false
        }
        workspace.moveProject(draggedID, to: target.id)
        return true
    }

    private func neighbour(of project: Project, by offset: Int) -> Project? {
        let projects = workspace.projects
        guard let index = projects.firstIndex(where: { $0.id == project.id }),
              projects.indices.contains(index + offset) else { return nil }
        return projects[index + offset]
    }

    private func move(_ project: Project, by offset: Int) {
        guard let neighbour = neighbour(of: project, by: offset) else { return }
        let hadFocus = gtk_widget_get_focus_child(list) != nil
        workspace.moveProject(project.id, to: neighbour.id)
        guard hadFocus else { return }
        // The re-splice drops the row that had keyboard focus. Once the
        // list has rendered and laid the moved row out again, focus it, so
        // the arrow keys carry on from the project the user is moving.
        GLibIdle.once { [weak self, weak project] in
            guard let self, let project,
                  let index = self.workspace.projects.firstIndex(where: { $0.id == project.id }) else { return }
            ListView.scrollTo(self.list, position: UInt32(index))
            if let row = self.row(for: project.id), let item = gtk_widget_get_parent(row.root) {
                gtk_widget_grab_focus(item)
            }
        }
    }

    /// Shows the rename field in `project`'s row, filled with its name.
    func beginRename(of project: Project) {
        renamingProjectID = project.id
        if let index = workspace.projects.firstIndex(where: { $0.id == project.id }) {
            ListView.scrollTo(list, position: UInt32(index))
        }
        refreshRows()
        actions.refresh()
        if let row = row(for: project.id) {
            row.focusRenameField()
        } else {
            // Scrolled out of view: the row exists once the list has laid
            // the scrolled-to position out.
            GLibIdle.once { [weak self] in
                guard let self, self.renamingProjectID == project.id else { return }
                self.row(for: project.id)?.focusRenameField()
            }
        }
    }

    /// Ends the rename of `project`: applies `name` (empty means automatic)
    /// or, for nil, keeps the old one. With `restoresFocus`, the keyboard
    /// goes back to the list.
    func finishRename(of project: Project, to name: String?, restoresFocus: Bool = true) {
        guard renamingProjectID == project.id else { return }
        renamingProjectID = nil
        if let name { project.rename(to: name) }
        refreshRows()
        actions.refresh()
        // Back to the list, so the keyboard carries on where it was.
        if restoresFocus, let row = row(for: project.id), gtk_widget_get_mapped(row.root) != 0 {
            gtk_widget_grab_focus(list)
        }
    }
}

/// The rows the list factory has set up. Owned by the factory's closure and
/// the view; holds the rows weakly — each row widget owns its row — and the
/// view weakly, so it keeps nothing alive.
private final class RowRegistry {
    weak var view: ProjectSidebarView? {
        didSet { for row in live { row.view = view } }
    }
    private var rows: [WeakRow] = []

    func adopt(_ row: ProjectSidebarRow) -> ProjectSidebarRow {
        row.view = view
        rows.removeAll { $0.row == nil }
        rows.append(WeakRow(row))
        return row
    }

    var live: [ProjectSidebarRow] { rows.compactMap(\.row) }
}

private struct WeakRow {
    weak var row: ProjectSidebarRow?

    init(_ row: ProjectSidebarRow) {
        self.row = row
    }
}
