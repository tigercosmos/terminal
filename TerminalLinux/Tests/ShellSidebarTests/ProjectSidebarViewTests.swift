//
//  ProjectSidebarViewTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellSidebar

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct ProjectSidebarViewTests {
    /// A sidebar over `workspace` in an unshown window, rendered and laid
    /// out. The window owns the view through its widget.
    private func makeSidebar(_ workspace: Workspace) -> (ProjectSidebarView, UnsafeMutablePointer<GtkWidget>) {
        let sidebar = ProjectSidebarView(workspace: workspace)
        sidebar.chooseDirectory = { _, _ in Issue.record("no dialog may be shown") }
        let window = host(sidebar.widget, width: 260, height: 600)
        settle(sidebar, window)
        return (sidebar, window)
    }

    /// Lets the coalesced render run, then lays out again so rows for new
    /// items are set up and bound.
    private func settle(_ sidebar: ProjectSidebarView, _ window: UnsafeMutablePointer<GtkWidget>) {
        drainMainLoop()
        allocate(window, sidebar.widget, width: 260, height: 600)
        drainMainLoop()
    }

    private func ids(_ sidebar: ProjectSidebarView) -> [UUID] { sidebar.store.elements.map(\.id) }

    private func selectedPositions(_ sidebar: ProjectSidebarView) -> [UInt32] {
        ListView.selectedPositions(of: sidebar.list)
    }

    @Test func rowsFollowCreateCloseReorderAndRename() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 3)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }

        #expect(ids(sidebar) == workspace.projects.map(\.id))
        #expect(selectedPositions(sidebar) == [2])
        #expect(gtk_widget_get_visible(sidebar.emptyLabel) == 0)

        // Create: after the selected project, and selected.
        workspace.select(projectID: workspace.projects[0].id)
        let created = workspace.newProject()
        settle(sidebar, window)
        #expect(ids(sidebar) == workspace.projects.map(\.id))
        #expect(workspace.projects[1] === created)
        #expect(selectedPositions(sidebar) == [1])

        // Rename from the model: the bound row's label follows.
        created.rename(to: "Renamed")
        settle(sidebar, window)
        let row = try #require(sidebar.row(for: created.id))
        #expect(labelText(row.nameLabel) == "Renamed")

        // Reorder from the model.
        workspace.moveProject(created.id, to: workspace.projects[3].id)
        settle(sidebar, window)
        #expect(ids(sidebar) == workspace.projects.map(\.id))
        #expect(selectedPositions(sidebar) == [3], "selection stays with its project")

        // Close from the model.
        workspace.close(created)
        settle(sidebar, window)
        #expect(ids(sidebar) == workspace.projects.map(\.id))
        #expect(sidebar.store.count == 3)
        #expect(selectedPositions(sidebar).count == 1)

        // Close everything: the empty state shows.
        for project in workspace.projects { workspace.close(project) }
        settle(sidebar, window)
        #expect(sidebar.store.count == 0)
        #expect(gtk_widget_get_visible(sidebar.emptyLabel) != 0)
    }

    @Test func selectionFollowsAndDrivesTheModel() {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 3)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }

        // View to model: the list's selection selects the project.
        ListView.select(sidebar.list, position: 0)
        #expect(workspace.selectedProjectID == workspace.projects[0].id)

        // Model to view.
        workspace.selectProject(index: 1)
        settle(sidebar, window)
        #expect(selectedPositions(sidebar) == [1])

        // The list never ends up with nothing selected while there are
        // projects: clearing it puts the model's selection back.
        ListView.select(sidebar.list, position: nil)
        #expect(selectedPositions(sidebar) == [1])
        #expect(workspace.selectedProjectID == workspace.projects[1].id)
    }

    /// A terminal's title streams into the row's label without the list
    /// splicing anything: no rows are rebuilt, nothing loses focus.
    @Test func titleChangesUpdateRowsWithoutRebuildingTheList() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 2)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }

        let changes = Log<(UInt32, UInt32, UInt32)>()
        GObjectSignal.onItemsChanged(UnsafeMutableRawPointer(sidebar.store.model)) { position, removed, added in
            changes.append((position, removed, added))
        }
        let project = workspace.projects[0]
        surfaces.setTitle("vim notes.md", of: project.selectedSession)
        settle(sidebar, window)
        #expect(changes.entries.isEmpty)
        let row = try #require(sidebar.row(for: project.id))
        #expect(labelText(row.nameLabel) == "vim notes.md")

        // Two sessions: the subtitle counts them.
        project.newSession()
        settle(sidebar, window)
        #expect(labelText(row.subtitleLabel) == "2 sessions")
        #expect(changes.entries.isEmpty)
    }

    @Test func dragAndKeysReorder() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 3)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let (first, second, third) = (workspace.projects[0], workspace.projects[1], workspace.projects[2])

        let thirdRow = try #require(sidebar.row(for: third.id))
        let target = try #require(dropTarget(of: thirdRow.root))
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        g_value_set_string(&value, first.id.uuidString)
        // The ID alone, as text from another application, is refused: no
        // row of this sidebar is being dragged.
        #expect(terminal_drop_target_emit_drop(target, &value, 4, 4) == 0)
        #expect(workspace.projects.map(\.id) == [first.id, second.id, third.id])

        // While the first row is dragged, a different project's ID is
        // refused, and its own is taken: onto the third row.
        sidebar.projectDragBegan(first.id)
        g_value_set_string(&value, second.id.uuidString)
        #expect(terminal_drop_target_emit_drop(target, &value, 4, 4) == 0)
        g_value_set_string(&value, first.id.uuidString)
        #expect(terminal_drop_target_emit_drop(target, &value, 4, 4) != 0)
        // Garbage is refused.
        g_value_set_string(&value, "not a project")
        #expect(terminal_drop_target_emit_drop(target, &value, 4, 4) == 0)
        sidebar.projectDragEnded()
        #expect(sidebar.draggedProjectID == nil)
        g_value_unset(&value)
        #expect(workspace.projects.map(\.id) == [second.id, third.id, first.id])
        settle(sidebar, window)
        #expect(ids(sidebar) == workspace.projects.map(\.id))

        // Ctrl+Shift+Up/Down move the selected project (`first`, the last
        // row now), disabled at the ends.
        workspace.select(projectID: first.id)
        settle(sidebar, window)
        #expect(!sidebar.actions.isEnabled("move-down"))
        #expect(sidebar.actions.isEnabled("move-up"))
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.move-up"))
        #expect(workspace.projects.map(\.id) == [second.id, first.id, third.id])
        settle(sidebar, window)
        #expect(ids(sidebar) == workspace.projects.map(\.id))
        #expect(selectedPositions(sidebar) == [1])
    }

    /// A project called by its terminal's title shows that title as every
    /// label does (`ShownTitle`): an override visible, a title of
    /// megabytes cut to a line, the directory a shell reported shown
    /// strictly. The name the rename field edits is the real one.
    @Test func aProgramsTitleIsShownNeverRaw() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = workspace.projects[0]
        let row = try #require(sidebar.row(for: project.id))

        surfaces.setTitle("ab\u{202E}cd", of: project.selectedSession)
        surfaces.surfaces[try #require(project.selectedSession).id]?
            .report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv/re\u{200B}po")))
        settle(sidebar, window)
        #expect(labelText(row.nameLabel) == "ab\u{FFFD}cd")
        #expect(labelText(row.subtitleLabel) == "re\u{FFFD}po")
        #expect(project.name == "ab\u{202E}cd", "the model keeps the real title")

        sidebar.beginRename(of: project)
        #expect(gtk_editable_get_text(terminal_gtk_editable(row.renameEntry)).map { String(cString: $0) } == "ab\u{202E}cd")
        row.finishRename(apply: false)

        surfaces.setTitle(String(repeating: "\u{05D0}", count: 500_000), of: project.selectedSession)
        settle(sidebar, window)
        let name = labelText(row.nameLabel)
        #expect(name.unicodeScalars.count == ShownTitle.maximumScalars && name.hasSuffix("…"))
    }

    /// The rename field starts with the whole real name, and a commit of the
    /// field as it began changes nothing: a long name stays whole, and a
    /// name taken from the terminal's title stays automatic.
    @Test func aRenameLeftAsItBeganChangesNothing() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, surfaces) = makeWorkspace(projects: 1)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = workspace.projects[0]
        let row = try #require(sidebar.row(for: project.id))
        func fieldText() -> String? {
            gtk_editable_get_text(terminal_gtk_editable(row.renameEntry)).map { String(cString: $0) }
        }

        let long = String(repeating: "n", count: 3_000)
        project.rename(to: long)
        sidebar.beginRename(of: project)
        #expect(fieldText() == long, "the field holds the whole name")
        row.finishRename(apply: true)
        #expect(project.customName == long, "and clicking away keeps it whole")

        project.rename(to: nil)
        surfaces.setTitle(String(repeating: "t", count: 3_000), of: project.selectedSession)
        settle(sidebar, window)
        sidebar.beginRename(of: project)
        row.finishRename(apply: true)
        #expect(project.customName == nil, "a name taken from the terminal stays automatic")

        sidebar.beginRename(of: project)
        gtk_editable_set_text(terminal_gtk_editable(row.renameEntry), "edited")
        row.finishRename(apply: true)
        #expect(project.customName == "edited", "an edited field still renames")
    }

    @Test func renameInline() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = workspace.projects[1]
        let row = try #require(sidebar.row(for: project.id))

        // F2's action, on the selected project.
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.rename"))
        #expect(sidebar.renamingProjectID == project.id)
        #expect(row.isShowingRenameField)
        #expect(gtk_editable_get_text(terminal_gtk_editable(row.renameEntry)).map { String(cString: $0) } == project.name)
        #expect(!sidebar.actions.isEnabled("rename"), "one rename at a time")

        // Return commits.
        gtk_editable_set_text(terminal_gtk_editable(row.renameEntry), "  API server  ")
        pressReturn(row.renameEntry)
        #expect(project.customName == "API server")
        #expect(sidebar.renamingProjectID == nil)
        #expect(!row.isShowingRenameField)

        // Escape cancels.
        sidebar.beginRename(of: project)
        gtk_editable_set_text(terminal_gtk_editable(row.renameEntry), "Something else")
        row.finishRename(apply: false)
        #expect(project.customName == "API server")
        #expect(!row.isShowingRenameField)

        // An empty name returns to the automatic one.
        sidebar.beginRename(of: project)
        gtk_editable_set_text(terminal_gtk_editable(row.renameEntry), "   ")
        pressReturn(row.renameEntry)
        #expect(project.customName == nil)
        settle(sidebar, window)
        #expect(labelText(row.nameLabel) == project.name)
    }

    /// GTK recycles rows: one rebound to another project, or unbound, while
    /// its rename field is open loses the field, which commits as losing
    /// focus does — and a rename can start again after.
    @Test func aRowRecycledMidRenameEndsTheRename() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let (first, second) = (workspace.projects[0], workspace.projects[1])

        sidebar.beginRename(of: second)
        let row = try #require(sidebar.row(for: second.id))
        #expect(row.isShowingRenameField)
        gtk_editable_set_text(terminal_gtk_editable(row.renameEntry), "Typed")
        // What the list factory does when it recycles the row.
        row.bind(first)
        #expect(sidebar.renamingProjectID == nil)
        #expect(second.customName == "Typed")
        #expect(!row.isShowingRenameField)
        #expect(sidebar.actions.isEnabled("rename"))
        row.bind(second)

        // The same for a row unbound.
        sidebar.beginRename(of: second)
        gtk_editable_set_text(terminal_gtk_editable(row.renameEntry), "Again")
        row.unbind()
        #expect(sidebar.renamingProjectID == nil)
        #expect(second.customName == "Again")
        row.bind(second)
        settle(sidebar, window)
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.rename"), "a rename starts again")
        #expect(sidebar.renamingProjectID != nil)
    }

    /// Rename… from the menu opens the field once the menu has gone — the
    /// closing menu takes the keyboard back, and a field already open would
    /// lose it and end the rename — and not at all once another menu has
    /// opened since.
    @Test func renameFromTheMenuWaitsForTheMenuToGo() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = workspace.projects[0]

        let menu = sidebar.prepareMenu(for: project)
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.rename"))
        #expect(sidebar.renamingProjectID == nil, "not while the menu is closing")
        sidebar.endMenu(menu)
        drainMainLoop()
        #expect(sidebar.renamingProjectID == project.id, "the menu's project, not the selected one")
        #expect(try #require(sidebar.row(for: project.id)).isShowingRenameField)
        sidebar.finishRename(of: project, to: nil)

        // Another menu opened before the field could: the request is dropped.
        sidebar.prepareMenu(for: project)
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.rename"))
        let later = sidebar.prepareMenu(for: workspace.projects[1])
        drainMainLoop()
        #expect(sidebar.renamingProjectID == nil)
        sidebar.endMenu(later)
    }

    @Test func contextMenuItemsAndEnabledStates() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = workspace.projects[0]

        let plain = flatten(sidebar.contextMenuItems(for: project))
        #expect(plain.map(\.label) == [
            "New Session", "Rename…", "Set Project Directory…", "Close Project",
        ])
        #expect(plain.map(\.action) == [
            "sidebar.new-session", "sidebar.rename", "sidebar.set-directory", "sidebar.close",
        ])

        // The menu targets the project it was opened on, not the selection.
        sidebar.prepareMenu(for: project)
        #expect(!sidebar.actions.isEnabled("automatic-title"))
        #expect(!sidebar.actions.isEnabled("automatic-directory"))
        #expect(!sidebar.actions.isEnabled("move-up"))

        // Set Project Directory goes through the picker, here a recorder.
        let asked = Log<UUID>()
        sidebar.chooseDirectory = { project, choose in
            asked.append(project.id)
            choose("/tmp")
        }
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.set-directory"))
        #expect(asked.entries == [project.id])
        #expect(project.customDirectory == "/tmp")
        project.rename(to: "Named")

        let full = flatten(sidebar.contextMenuItems(for: project))
        #expect(full.map(\.label) == [
            "New Session", "Rename…", "Use Automatic Title", "Set Project Directory…",
            "Use Automatic Directory", "Close Project",
        ])
        sidebar.prepareMenu(for: project)
        #expect(sidebar.actions.isEnabled("automatic-title"))
        #expect(sidebar.actions.isEnabled("automatic-directory"))
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.automatic-directory"))
        #expect(project.customDirectory == nil)
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.automatic-title"))
        #expect(project.customName == nil)

        // New Session opens a tab in that project and selects it.
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.new-session"))
        #expect(project.tabs.count == 2)
        #expect(workspace.selectedProjectID == project.id)

        // Close closes it, with no confirmation.
        sidebar.prepareMenu(for: workspace.projects[1])
        let other = workspace.projects[1]
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.close"))
        #expect(!workspace.projects.contains { $0 === other })

        // After the menu, the actions are the selection's again.
        sidebar.endMenu()
        #expect(sidebar.menuTargetID == nil)
        #expect(sidebar.targetProject === workspace.selectedProject)
    }

    /// A menu that cannot show — its row is off screen, as every row here
    /// is — targets nothing: F2 and the move keys stay on the selection.
    /// And a menu's end, which runs an idle after it closes, leaves the
    /// target of a menu opened in between alone.
    @Test func aMenuThatCannotShowLeavesNoTarget() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let (first, second) = (workspace.projects[0], workspace.projects[1])
        #expect(workspace.selectedProjectID == second.id)
        let row = try #require(sidebar.row(for: first.id))
        #expect(gtk_widget_get_mapped(row.root) == 0)

        #expect(sidebar.showContextMenu(for: first, at: (4, 4), in: row.root) == nil)
        #expect(sidebar.menuTargetID == nil)
        #expect(sidebar.targetProject === second)
        // The Menu key's way in, on the selected row.
        #expect(Widgets.activateAction(sidebar.widget, "sidebar.menu"))
        #expect(sidebar.menuTargetID == nil)

        let earlier = sidebar.prepareMenu(for: first)
        let later = sidebar.prepareMenu(for: second)
        sidebar.endMenu(earlier)
        #expect(sidebar.menuTargetID == second.id, "the later menu keeps its target")
        sidebar.endMenu(later)
        #expect(sidebar.menuTargetID == nil)
    }

    /// A project named after fifty lines of a terminal title keeps its row
    /// one line tall, whatever separates the lines.
    @Test func aManyLineNameKeepsTheRowOneLineTall() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let project = try #require(workspace.selectedProject)
        let row = try #require(sidebar.row(for: project.id))
        let oneLine = naturalHeight(row.root)

        for separator in ["\n", "\u{2028}", "\u{2029}", "\r"] {
            project.rename(to: (1...50).map { "line \($0)" }.joined(separator: separator))
            settle(sidebar, window)
            #expect(project.customName != nil)
            #expect(naturalHeight(row.root) == oneLine, "\(separator.unicodeScalars.map(\.value))")
        }
    }

    private func naturalHeight(_ widget: UnsafeMutablePointer<GtkWidget>) -> Int32 {
        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(widget, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
        return natural
    }

    @Test func rowControlsAndHints() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let (sidebar, window) = makeSidebar(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let first = workspace.projects[0]
        let row = try #require(sidebar.row(for: first.id))

        #expect(labelText(row.hintLabel) == ActionTable.label(forAccel: "<Alt>1"))
        #expect(gtk_widget_get_visible(row.unsavedMark) == 0)

        // The hover close button closes the project.
        click(row.closeButton)
        #expect(!workspace.projects.contains { $0 === first })

        // The footer's New Project.
        click(sidebar.newProjectButton)
        #expect(workspace.projects.count == 2)
    }

    @Test func theViewGoesWithItsWidget() {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        weak var weakSidebar: ProjectSidebarView?
        let window: UnsafeMutablePointer<GtkWidget>
        do {
            let (sidebar, hosting) = makeSidebar(workspace)
            weakSidebar = sidebar
            window = hosting
        }
        #expect(weakSidebar != nil, "the widget owns the view")
        gtk_window_destroy(terminal_gtk_window(window))
        drainMainLoop()
        #expect(weakSidebar == nil)
        workspace.newProject()
        drainMainLoop()
    }

    private func dropTarget(of widget: UnsafeMutablePointer<GtkWidget>) -> OpaquePointer? {
        let controllers = gtk_widget_observe_controllers(widget)!
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        for index in 0..<g_list_model_get_n_items(controllers) {
            guard let controller = g_list_model_get_item(controllers, index) else { continue }
            g_object_unref(controller)
            if terminal_is_drop_target(controller) != 0 { return terminal_gtk_drop_target(controller) }
        }
        return nil
    }
}

/// Checks that need no display: accelerator parsing is GTK's keyval
/// tables, not the display's keymap.
struct SidebarKeyTableTests {
    /// The sidebar's own keys are local, but an application accelerator
    /// would still win over them; none may collide with the command table.
    @Test func localKeysDoNotCollideWithTheCommandTable() {
        let table = Command.all.map { ActionCommand(name: $0.name, accels: $0.accelerators) {} }
        let local = ProjectSidebarView.localShortcuts.map { ActionCommand(name: "sidebar.\($0.action)", accels: $0.accels) {} }
        #expect(ActionTable.problems(in: table + local).filter { problem in
            if case let .duplicateTrigger(_, commands) = problem { return commands.contains { $0.hasPrefix("sidebar.") } }
            if case let .unparsable(_, command) = problem { return command.hasPrefix("sidebar.") }
            return false
        }.isEmpty)
    }
}

/// Return in an entry: `GtkEntry::activate`.
func pressReturn(_ entry: UnsafeMutablePointer<GtkWidget>) {
    emit(entry, "activate")
}

/// A click, as `GtkButton::clicked`. `gtk_widget_activate` would not do:
/// a button activates only once realized, and these windows never are.
func click(_ button: UnsafeMutablePointer<GtkWidget>) {
    emit(button, "clicked")
}
