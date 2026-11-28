//
//  ProjectSidebarRow.swift
//  TerminalLinux
//
//  The row of terminal/SidebarView.swift (`SidebarProjectRow`) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import WorkspaceModel

/// One project in the sidebar list: folder icon, name (or the rename field),
/// subtitle, marks, and a trailing slot holding the Ctrl+Alt+N hint or, under
/// the pointer, a close button — the macOS row, which keeps that slot a fixed
/// width so a hover never reflows the row while titles stream in.
///
/// GTK recycles rows: one is set up per visible line and bound to whichever
/// project scrolls into it. So a row keeps nothing about a project beyond
/// `project` (weak — the workspace owns projects) and re-reads everything in
/// `refresh`. The rename state lives in the sidebar view, keyed by project,
/// so a row recycled mid-rename shows the field only for the right project.
///
/// Ownership: the row widget owns this object (`ListView.make` attaches it);
/// `view` is weak, and every closure captures the row weakly.
final class ProjectSidebarRow {
    let root: UnsafeMutablePointer<GtkWidget>
    private(set) weak var project: Project?
    weak var view: ProjectSidebarView?

    private let icon: UnsafeMutablePointer<GtkWidget>
    /// The name, or the rename field in its place.
    private let nameStack: UnsafeMutablePointer<GtkWidget>
    let nameLabel: UnsafeMutablePointer<GtkWidget>
    let renameEntry: UnsafeMutablePointer<GtkWidget>
    let subtitleLabel: UnsafeMutablePointer<GtkWidget>
    /// Per-project marks, left of the trailing slot: unsaved edits, and the
    /// agent badge of the project's terminals.
    let marks: UnsafeMutablePointer<GtkWidget>
    let unsavedMark: UnsafeMutablePointer<GtkWidget>
    let agentBadge = AgentBadge()
    /// The Ctrl+Alt+N hint, or the close button under the pointer.
    private let trailing: UnsafeMutablePointer<GtkWidget>
    let hintLabel: UnsafeMutablePointer<GtkWidget>
    let closeButton: UnsafeMutablePointer<GtkWidget>

    private var isHovering = false
    /// Set while a commit or cancel is under way, so the focus loss the
    /// entry reports as it hides does not commit a second time.
    private var isFinishingRename = false
    /// The field's text as the rename began, read back from the field: a
    /// commit of the same text changes nothing (`finishRename`).
    private var renameStartText: String?

    init() {
        icon = gtk_image_new_from_icon_name("folder-symbolic")!
        nameLabel = Widgets.label("")
        gtk_widget_set_hexpand(nameLabel, 1)
        renameEntry = gtk_entry_new()!
        Widgets.setAccessibleLabel(renameEntry, SidebarText.rename)
        nameStack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(nameStack), nameLabel, "label")
        gtk_stack_add_named(terminal_gtk_stack(nameStack), renameEntry, "entry")
        // Sized to the label: the entry's natural width would widen every
        // row's text column.
        gtk_stack_set_hhomogeneous(terminal_gtk_stack(nameStack), 0)
        gtk_stack_set_vhomogeneous(terminal_gtk_stack(nameStack), 0)
        gtk_stack_set_interpolate_size(terminal_gtk_stack(nameStack), 1)

        subtitleLabel = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.caption])
        let text = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [nameStack, subtitleLabel])
        gtk_widget_set_hexpand(text, 1)
        gtk_widget_set_valign(text, GTK_ALIGN_CENTER)

        unsavedMark = gtk_image_new_from_icon_name("media-record-symbolic")!
        gtk_image_set_pixel_size(terminal_gtk_image(unsavedMark), 8)
        Widgets.addClasses(unsavedMark, [CSSClass.dimLabel])
        gtk_widget_set_tooltip_text(unsavedMark, SidebarText.unsavedChanges)
        Widgets.setAccessibleLabel(unsavedMark, SidebarText.unsavedChanges)
        marks = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [unsavedMark, agentBadge.widget])
        gtk_widget_set_valign(marks, GTK_ALIGN_CENTER)

        hintLabel = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.caption, CSSClass.numeric], xalign: 1)
        gtk_label_set_ellipsize(terminal_gtk_label(hintLabel), PANGO_ELLIPSIZE_NONE)
        closeButton = gtk_button_new_from_icon_name("window-close-symbolic")!
        Widgets.addClasses(closeButton, [CSSClass.flat, CSSClass.circular])
        gtk_widget_set_tooltip_text(closeButton, SidebarText.closeProject)
        gtk_widget_set_valign(closeButton, GTK_ALIGN_CENTER)
        trailing = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(trailing), hintLabel, "hint")
        gtk_stack_add_named(terminal_gtk_stack(trailing), closeButton, "close")
        // Homogeneous: the hint and the button share one width, so hovering
        // never moves the name column.
        gtk_stack_set_hhomogeneous(terminal_gtk_stack(trailing), 1)
        gtk_widget_set_valign(trailing, GTK_ALIGN_CENTER)

        root = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 8, [icon, text, marks, trailing])
        gtk_widget_set_margin_top(root, 4)
        gtk_widget_set_margin_bottom(root, 4)

        connectSignals()
    }

    private func connectSignals() {
        GObjectSignal.connect(closeButton, "clicked") { [weak self] in
            guard let self, let project = self.project else { return }
            self.view?.closeProject(project)
        }

        // Hover swaps the hint for the close button, as on macOS.
        let motion = gtk_event_controller_motion_new()!
        GObjectSignal.onPoint(UnsafeMutableRawPointer(motion), "enter") { [weak self] _, _ in
            self?.setHovering(true)
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(motion), "leave") { [weak self] in
            self?.setHovering(false)
        }
        gtk_widget_add_controller(root, motion)

        // Right-click: the project's context menu, without selecting it.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, x, y in
            guard let self, let project = self.project else { return }
            self.view?.showContextMenu(for: project, at: (x, y), in: self.root)
        }
        gtk_widget_add_controller(root, click)

        connectDragAndDrop()
        connectRename()
    }

    /// Rows drag onto rows: the dragged project takes the target's place.
    /// The value is the project's ID as a string, which any application can
    /// hold — dragged out to a text editor and back, say — so the string
    /// alone authorizes nothing: a drop is taken only while this sidebar's
    /// own row drag is under way, and only for the project it carries
    /// (`ProjectSidebarView.draggedProjectID`), as the pane-move drop does.
    private func connectDragAndDrop() {
        let source = gtk_drag_source_new()!
        gtk_drag_source_set_actions(source, GDK_ACTION_MOVE)
        GObjectSignal.onDragPrepare(UnsafeMutableRawPointer(source)) { [weak self] _, _ in
            guard let self, let project = self.project, self.view?.renamingProjectID != project.id else {
                return nil
            }
            var value = GValue()
            g_value_init(&value, terminal_type_string())
            g_value_set_string(&value, project.id.uuidString)
            defer { g_value_unset(&value) }
            return gdk_content_provider_new_for_value(&value)
        }
        GObjectSignal.onObject(UnsafeMutableRawPointer(source), "drag-begin") { [weak self] _ in
            // The row itself as the drag image, as the macOS row lifts.
            guard let self else { return }
            let paintable = gtk_widget_paintable_new(self.root)!
            gtk_drag_source_set_icon(source, paintable, 0, 0)
            g_object_unref(UnsafeMutableRawPointer(paintable))
            if let project = self.project { self.view?.projectDragBegan(project.id) }
        }
        // The carried project is kept by the view rather than the row: the
        // row may be recycled to another project while its drag is in flight.
        GObjectSignal.onDragEnd(UnsafeMutableRawPointer(source)) { [weak self] in
            self?.view?.projectDragEnded()
        }
        gtk_widget_add_controller(root, terminal_gtk_event_controller(UnsafeMutableRawPointer(source)))

        // GTK marks the row under a drag `:drop(active)`, which the theme
        // outlines — the feedback the macOS row's live reorder gave.
        let target = gtk_drop_target_new(terminal_type_string(), GDK_ACTION_MOVE)!
        GObjectSignal.onObjectReturningBool(UnsafeMutableRawPointer(target), "accept") { [weak self] _ in
            self?.view?.draggedProjectID != nil
        }
        GObjectSignal.onDrop(UnsafeMutableRawPointer(target)) { [weak self] value, _, _ in
            guard let self, let project = self.project, let value,
                  terminal_value_holds(value, terminal_type_string()) != 0,
                  let text = g_value_get_string(value),
                  let dragged = UUID(uuidString: String(cString: text))
            else { return false }
            return self.view?.dropProject(dragged, onto: project) ?? false
        }
        gtk_widget_add_controller(root, terminal_gtk_event_controller(UnsafeMutableRawPointer(target)))
    }

    /// Return commits, Escape cancels, and losing focus commits — the macOS
    /// field's behaviour.
    private func connectRename() {
        GObjectSignal.connect(renameEntry, "activate") { [weak self] in
            self?.finishRename(apply: true)
        }
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard keyval == UInt32(GDK_KEY_Escape) else { return false }
            self?.finishRename(apply: false)
            return true
        }
        gtk_widget_add_controller(renameEntry, keys)
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in
            self?.finishRename(apply: true)
        }
        gtk_widget_add_controller(renameEntry, focus)
    }

    // MARK: - Binding

    func bind(_ project: Project) {
        if self.project !== project { leaveRenameField() }
        self.project = project
        refresh()
    }

    func unbind() {
        leaveRenameField()
        project = nil
        isHovering = false
    }

    /// The row is about to show another project, or none, while its field
    /// is open: the field is going away under the user, which is losing it,
    /// so the rename commits as macOS's field does on losing focus. Without
    /// this the field would hide with `renamingProjectID` still set, and no
    /// rename could start again. Focus is left where it is — this runs while
    /// the list is binding rows.
    private func leaveRenameField() {
        guard isShowingRenameField else { return }
        finishRename(apply: true, restoresFocus: false)
    }

    /// Re-reads the bound project. Cheap enough to run for every visible row
    /// on every model change: each setter is skipped when nothing changed,
    /// so a streaming title touches one label.
    func refresh() {
        guard let project, let view else { return }
        // Shown, never raw: without a name of the user's, a project is
        // called by its terminal's title, which a program picks.
        let name = project.shownName
        setText(nameLabel, name)
        Widgets.setAccessibleLabel(closeButton, SidebarText.closeProject(named: name))

        let subtitle: String
        let sessions = project.sessions
        if sessions.count > 1 {
            subtitle = SidebarText.sessionCount(sessions.count)
        } else {
            // The last part of the directory a shell reported (OSC 7): a
            // name, so shown strictly.
            subtitle = project.selectedSession?.directoryLabel.map(ShownTitle.name) ?? ""
        }
        setText(subtitleLabel, subtitle)
        gtk_widget_set_visible(subtitleLabel, subtitle.isEmpty ? 0 : 1)

        gtk_widget_set_visible(unsavedMark, project.tabs.contains { $0.allContents.contains(where: \.isDirty) } ? 1 : 0)
        // Blocked over done over working, across the project's terminals.
        agentBadge.apply(view.agentStatus.rollup(sessions.map(\.id)))

        let isSelected = view.workspace.selectedProjectID == project.id
        Widgets.setClass(icon, CSSClass.accent, isSelected)
        Widgets.setClass(nameLabel, CSSClass.dimLabel, !isSelected)

        let hint = view.selectionHint(for: project)
        setText(hintLabel, hint ?? "")

        let isRenaming = view.renamingProjectID == project.id
        let showing = gtk_stack_get_visible_child_name(terminal_gtk_stack(nameStack)).map { String(cString: $0) }
        if isRenaming, showing != "entry" {
            // The field edits the real name, whole — not what the label
            // shows, and not a prefix of it, which a commit would make the
            // name.
            gtk_editable_set_text(terminal_gtk_editable(renameEntry), project.name)
            renameStartText = gtk_editable_get_text(terminal_gtk_editable(renameEntry)).map { String(cString: $0) } ?? ""
            gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "entry")
            isFinishingRename = false
        } else if !isRenaming, showing != "label" {
            isFinishingRename = true
            gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "label")
            isFinishingRename = false
        }
        // The close button and hint stay out of the way while renaming.
        gtk_widget_set_visible(trailing, isRenaming ? 0 : 1)
        gtk_widget_set_visible(marks, isRenaming ? 0 : 1)
        updateTrailing()
    }

    /// Puts the cursor in the rename field with its text selected.
    func focusRenameField() {
        gtk_widget_grab_focus(renameEntry)
        gtk_editable_select_region(terminal_gtk_editable(renameEntry), 0, -1)
    }

    var isShowingRenameField: Bool {
        gtk_stack_get_visible_child_name(terminal_gtk_stack(nameStack)).map { String(cString: $0) } == "entry"
    }

    /// A field left as it began changes nothing: reopening Rename and
    /// clicking away must not fix the terminal's title as the project's
    /// name, nor replace a name with what the field could hold of it.
    /// (macOS's field commits whatever it holds.)
    func finishRename(apply: Bool, restoresFocus: Bool = true) {
        guard !isFinishingRename, let project, view?.renamingProjectID == project.id else { return }
        isFinishingRename = true
        let text = gtk_editable_get_text(terminal_gtk_editable(renameEntry)).map { String(cString: $0) } ?? ""
        view?.finishRename(of: project, to: apply && text != renameStartText ? text : nil, restoresFocus: restoresFocus)
    }

    private func setHovering(_ hovering: Bool) {
        isHovering = hovering
        updateTrailing()
    }

    private func updateTrailing() {
        let name = isHovering ? "close" : "hint"
        gtk_stack_set_visible_child_name(terminal_gtk_stack(trailing), name)
    }

    private func setText(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String) {
        let current = gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) }
        if current != text { gtk_label_set_text(terminal_gtk_label(label), text) }
    }
}
