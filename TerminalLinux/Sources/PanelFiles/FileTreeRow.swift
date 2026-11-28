//
//  FileTreeRow.swift
//  TerminalLinux
//
//  The row of terminal/RightSidebarView.swift (`FileTreeRow`) at c8401e4.
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import TerminalCore

/// One line of the tree: indent, disclosure, icon, the name (or the inline
/// field that edits it) and the Git badge.
///
/// GTK recycles rows — one is set up per visible line and bound to whichever
/// item scrolls into it — so a row keeps nothing about a file beyond
/// `entry`, and `refresh` re-reads everything else from the panel's models:
/// whether the folder is open, the badge, the highlight, whether the name is
/// being edited.
///
/// Clicks, as macOS: a single click on a folder opens or closes it. A file
/// opens on a double-click or Return — the list's activation — so a stray
/// click in the sidebar never opens a tab; macOS opens on a single click.
///
/// Ownership: the row widget owns this object (`ListView.make` attaches it);
/// `panel` is weak, and every closure captures the row weakly.
final class FileTreeRow {
    let root: UnsafeMutablePointer<GtkWidget>
    weak var panel: FilesPanel?
    private(set) var entry: TreeEntry?

    let disclosure: UnsafeMutablePointer<GtkWidget>
    let icon: UnsafeMutablePointer<GtkWidget>
    private let nameStack: UnsafeMutablePointer<GtkWidget>
    let nameLabel: UnsafeMutablePointer<GtkWidget>
    let field: UnsafeMutablePointer<GtkWidget>
    let badge: UnsafeMutablePointer<GtkWidget>

    /// Set while a commit or cancel is under way, so the focus loss the
    /// field reports as it hides does not finish the edit a second time.
    private var isFinishing = false
    /// False once the row's widgets are being torn down: the field reports
    /// losing focus as it is unrooted, after its siblings may be gone.
    private var isAlive = true
    private var shownIcon: String?
    private var shownSpoken: String?
    private var shownExpanded: Bool?
    private var shownClasses: [String] = []

    init() {
        disclosure = gtk_image_new_from_icon_name("pan-end-symbolic")!
        Widgets.addClasses(disclosure, [FilesStyle.disclosure])
        icon = gtk_image_new()!
        nameLabel = Widgets.label("", classes: [FilesStyle.name])
        gtk_widget_set_hexpand(nameLabel, 1)
        field = gtk_entry_new()!
        Widgets.addClasses(field, [FilesStyle.entry])
        gtk_widget_set_hexpand(field, 1)
        nameStack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(nameStack), nameLabel, "label")
        gtk_stack_add_named(terminal_gtk_stack(nameStack), field, "field")
        gtk_stack_set_hhomogeneous(terminal_gtk_stack(nameStack), 0)
        gtk_stack_set_vhomogeneous(terminal_gtk_stack(nameStack), 0)
        gtk_widget_set_hexpand(nameStack, 1)
        badge = Widgets.label("", classes: [FilesStyle.badge], xalign: 1)
        gtk_label_set_ellipsize(terminal_gtk_label(badge), PANGO_ELLIPSIZE_NONE)
        // The letter, the arrow and the icon repeat what the row's
        // accessible name and expanded state say.
        for decoration in [badge, disclosure, icon] {
            terminal_accessible_set_hidden(terminal_gtk_accessible(decoration), 1)
        }

        root = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [disclosure, icon, nameStack, badge], classes: [FilesStyle.row])
        connectSignals()
    }

    // MARK: - Binding

    func bind(_ entry: TreeEntry) {
        if self.entry?.path != entry.path { leaveField() }
        self.entry = entry
        refresh()
    }

    func unbind() {
        leaveField()
        entry = nil
    }

    /// The row is about to show another item while its field is open. That
    /// is the field going away under the user — losing it — so the edit
    /// commits, as macOS's field does on losing focus, rather than leave the
    /// model mid-edit with no field to finish it in.
    private func leaveField() {
        guard isAlive, isShowingField else { return }
        finish(apply: true, restoresFocus: false)
    }

    /// Re-reads the bound item's state. Cheap enough for every visible row
    /// on every change: each setter is skipped when nothing changed.
    func refresh() {
        guard isAlive, let entry, let panel, let model = panel.model else { return }
        let item = entry.item
        let isRestricted = !item.isDraft && model.isRestricted(item)
        let isExpanded = item.isDirectory && model.isExpanded(item)
        // An open folder whose first listing is still on the worker: a
        // large one, or one on a slow mount.
        let isLoading = isExpanded && model.isLoading(item)

        // The indent sits inside the row, so the hover and highlight wash
        // spans the whole width as on macOS.
        gtk_widget_set_margin_start(disclosure, Int32(item.depth * 12))
        // No disclosure on a folder Terminal won't open: the lock is the
        // whole story, and an arrow that does nothing reads as a failure.
        let hasDisclosure = item.isDirectory && !item.isDraft && !isRestricted
        gtk_widget_set_opacity(disclosure, hasDisclosure ? 1 : 0)
        setDisclosure(isExpanded ? "pan-down-symbolic" : "pan-end-symbolic")

        if isRestricted {
            setIcon(icon, "changes-prevent-symbolic", gicon: nil)
            setIconClass(FilesStyle.fileIcon)
        } else if isLoading {
            setIcon(icon, "content-loading-symbolic", gicon: nil)
            setIconClass(FilesStyle.folder)
        } else if item.isDirectory {
            setIcon(icon, isExpanded ? "folder-open-symbolic" : "folder-symbolic", gicon: nil)
            setIconClass(FilesStyle.folder)
        } else {
            // A new file's field has no name yet: the plain page, as macOS.
            showFileIcon(item.isDraft ? "" : item.path, name: item.name)
        }

        let decoration = panel.decoration(for: item)
        let visibleName = FileNameDisplay.visible(item.name)
        setText(nameLabel, visibleName)
        var nameClasses = [FilesStyle.name]
        if let decoration {
            nameClasses.append(FileBadge.styleClass(decoration))
        } else if FileNameDisplay.isHidden(item.name) {
            nameClasses.append(FilesStyle.hidden)
        }
        if nameClasses != shownClasses {
            Widgets.setClasses(nameLabel, nameClasses)
            shownClasses = nameClasses
        }
        setText(badge, decoration.map(FileBadge.letter) ?? "")
        for style in FileBadge.allStyleClasses {
            Widgets.setClass(badge, style, decoration.map(FileBadge.styleClass) == style)
        }
        gtk_widget_set_visible(badge, decoration == nil ? 0 : 1)

        Widgets.setClass(root, FilesStyle.current, !item.isDirectory && item.path == panel.highlightedPath)
        Widgets.setClass(root, FilesStyle.draft, item.isDraft)

        // Spoken by the list item GTK wraps this row in, which is what has
        // focus while the keyboard moves through the tree.
        var spoken = visibleName
        if isRestricted {
            spoken += ", " + FilesText.protectedFolder
        } else if isLoading {
            spoken += ", " + FilesText.loading
        } else if let decoration {
            spoken += ", " + FilesText.decorationName(decoration)
        }
        let expanded: Bool? = hasDisclosure ? isExpanded : nil
        if let item = listItemWidget, spoken != shownSpoken || expanded != shownExpanded {
            shownSpoken = spoken
            shownExpanded = expanded
            Widgets.setAccessibleLabel(item, spoken)
            if let expanded { terminal_accessible_set_expanded(terminal_gtk_accessible(item), expanded ? 1 : 0) }
        }

        let isEditing = item.isDraft || model.renamingPath == item.path
        let showing = gtk_stack_get_visible_child_name(terminal_gtk_stack(nameStack)).map { String(cString: $0) }
        if isEditing, showing != "field" {
            let text = item.isDraft ? "" : item.name
            gtk_editable_set_text(terminal_gtk_editable(field), text)
            let placeholder = item.isDraft ? (item.isDirectory ? FilesText.folderName : FilesText.fileName) : FilesText.name
            gtk_entry_set_placeholder_text(terminal_gtk_entry(field), placeholder)
            Widgets.setAccessibleLabel(field, placeholder)
            gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "field")
            isFinishing = false
        } else if !isEditing, showing != "label" {
            isFinishing = true
            gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "label")
            isFinishing = false
        }
        gtk_widget_set_visible(badge, !isEditing && decoration != nil ? 1 : 0)
    }

    /// The `GtkListItemWidget` GTK made for this row: what takes focus.
    var listItemWidget: UnsafeMutablePointer<GtkWidget>? {
        gtk_widget_get_parent(root)
    }

    var isShowingField: Bool {
        gtk_stack_get_visible_child_name(terminal_gtk_stack(nameStack)).map { String(cString: $0) } == "field"
    }

    /// Puts the cursor in the field: the whole name selected for a new
    /// name, the stem alone for a rename — `notes` of `notes.txt` — so
    /// typing replaces the name and keeps the extension, as file managers do.
    func focusField() {
        gtk_widget_grab_focus(field)
        guard let entry, !entry.item.isDraft else { return }
        let name = entry.item.name as NSString
        let stem = name.deletingPathExtension
        let end = stem.isEmpty || entry.item.isDirectory ? -1 : Int32((stem as String).count)
        gtk_editable_select_region(terminal_gtk_editable(field), 0, end)
    }

    /// Ends the edit: `apply` with what the field holds, else cancel.
    func finish(apply: Bool, restoresFocus: Bool = true) {
        guard isAlive, entry != nil, !isFinishing, isShowingField else { return }
        isFinishing = true
        let text = gtk_editable_get_text(terminal_gtk_editable(field)).map { String(cString: $0) } ?? ""
        panel?.finishEdit(of: self, text: apply ? text : nil, restoresFocus: restoresFocus)
    }

    // MARK: - Signals

    private func connectSignals() {
        GObjectSignal.connect(root, "destroy") { [weak self] in self?.isAlive = false }

        // Primary button: a click on a folder opens or closes it. On
        // release, not press, so the press can still start a drag — and
        // without claiming the click, which would deny the row's drag
        // source the same press. The list sees the double-click and
        // activates; `FilesPanel.activate` ignores that for a folder the
        // click already toggled.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_PRIMARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "released") { [weak self] count, _, _ in
            guard let self, count == 1, let entry = self.entry, !self.isShowingField else { return }
            self.panel?.rowClicked(entry, row: self)
        }
        gtk_widget_add_controller(root, click)

        // Secondary button: the row's menu. The press is claimed, so the
        // list's own background menu does not open as well; the menu opens
        // on the release, so the popover does not receive a release for a
        // press it never saw (GTK warns of its "active state" otherwise).
        let menuClick = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(menuClick)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(menuClick), "pressed") { [weak self] _, _, _ in
            guard let self, let entry = self.entry, !entry.item.isDraft else { return }
            gtk_gesture_set_state(terminal_gtk_gesture(UnsafeMutableRawPointer(menuClick)), GTK_EVENT_SEQUENCE_CLAIMED)
        }
        GObjectSignal.onPress(UnsafeMutableRawPointer(menuClick), "released") { [weak self] _, x, y in
            guard let self, let entry = self.entry, !entry.item.isDraft else { return }
            self.panel?.showMenu(for: .row(entry.item), at: (x, y), in: self.root)
        }
        gtk_widget_add_controller(root, menuClick)

        connectDrag()
        connectField()
    }

    /// Drags the row out as a file: onto a terminal, whose drop target
    /// types the quoted path, or into a file manager or any application that
    /// takes files. Copy, never move: the tree offers the file, it does not
    /// give it away.
    private func connectDrag() {
        let source = gtk_drag_source_new()!
        gtk_drag_source_set_actions(source, GDK_ACTION_COPY)
        GObjectSignal.onDragPrepare(UnsafeMutableRawPointer(source)) { [weak self] _, _ in
            guard let self, let entry = self.entry, !self.isShowingField else { return nil }
            return self.panel?.dragContent(for: entry.item)
        }
        GObjectSignal.onObject(UnsafeMutableRawPointer(source), "drag-begin") { [weak self] _ in
            // The row itself as the drag image, as the macOS row lifts.
            guard let self else { return }
            let paintable = gtk_widget_paintable_new(self.root)!
            gtk_drag_source_set_icon(source, paintable, 0, 0)
            g_object_unref(UnsafeMutableRawPointer(paintable))
        }
        gtk_widget_add_controller(root, terminal_gtk_event_controller(UnsafeMutableRawPointer(source)))
    }

    /// Return commits, Escape cancels, and losing focus commits — the macOS
    /// field's behaviour, where blur commits a typed name and an empty new
    /// name cancels.
    private func connectField() {
        GObjectSignal.connect(field, "activate") { [weak self] in
            self?.finish(apply: true)
        }
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard keyval == UInt32(GDK_KEY_Escape) else { return false }
            self?.finish(apply: false)
            return true
        }
        gtk_widget_add_controller(field, keys)
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in
            // A menu still closing can take focus for a moment as the field
            // appears; only a field that has been shown and focused commits.
            self?.finish(apply: true, restoresFocus: false)
        }
        gtk_widget_add_controller(field, focus)
    }

    // MARK: - Setters

    private func setText(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String) {
        let current = gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) }
        if current != text { gtk_label_set_text(terminal_gtk_label(label), text) }
    }

    private var shownDisclosure: String?
    private var iconClass: String?

    private func setDisclosure(_ name: String) {
        guard shownDisclosure != name else { return }
        shownDisclosure = name
        gtk_image_set_from_icon_name(terminal_gtk_image(disclosure), name)
    }

    /// Shows the icon named `name`, or `gicon` under that name as its cache
    /// key, skipping the call when the image already shows it.
    private func setIcon(_ image: UnsafeMutablePointer<GtkWidget>, _ name: String, gicon: OpaquePointer?) {
        guard shownIcon != name else { return }
        shownIcon = name
        if let gicon {
            gtk_image_set_from_gicon(terminal_gtk_image(image), gicon)
        } else if name.hasPrefix("file:") {
            // No type known for the name: the plain document.
            gtk_image_set_from_icon_name(terminal_gtk_image(image), "text-x-generic-symbolic")
        } else {
            gtk_image_set_from_icon_name(terminal_gtk_image(image), name)
        }
    }

    /// The file's coloured Material icon, as macOS's row draws it; the
    /// theme's symbolic icon for its type where those cannot be drawn.
    private func showFileIcon(_ path: String, name: String) {
        if FileTypeIconImage.show(path: path, size: 14, in: icon) {
            // Whatever the row shows next is set, not taken as unchanged.
            shownIcon = nil
            setIconClass(FilesStyle.materialIcon)
        } else {
            setIcon(icon, "file:" + name, gicon: FileIcons.icon(forFileNamed: name))
            setIconClass(FilesStyle.fileIcon)
        }
    }

    private func setIconClass(_ style: String) {
        guard iconClass != style else { return }
        if let iconClass { gtk_widget_remove_css_class(icon, iconClass) }
        gtk_widget_add_css_class(icon, style)
        iconClass = style
    }
}
