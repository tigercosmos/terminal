//
//  FilesPanel+Actions.swift
//  TerminalLinux
//
//  The row menu and file operations of terminal/RightSidebarView.swift
//  (`FileTreeRow.rowMenu`, `commitRename`, `commitDraft`) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore
import TerminalSurface
import WorkspaceModel

extension FilesPanel {
    static let actionPrefix = "files"

    /// The keys the panel binds itself, local to it: they mean something
    /// only with focus in the tree, and never reach a terminal. macOS has
    /// none but the menu; these follow GNOME's file managers, with Alt for
    /// their Ctrl as Alt is ⌘ throughout the app (`Command`). Left and Right
    /// (close and open a folder) are handled by the list's key controller
    /// (`connectTreeKeys`), since the list view binds them itself.
    public static let localShortcuts: [(action: String, accels: [String])] = [
        ("open-side", ["<Alt>Return"]),
        ("copy-path", ["<Alt>c"]),
        ("rename", ["F2"]),
        ("trash", ["Delete"]),
        ("menu", ["Menu", "<Shift>F10"]),
    ]

    /// What the actions apply to: the menu's target while one is open, else
    /// the focused row.
    var actionTarget: FileTarget? {
        if let menuTarget { return menuTarget }
        guard let entry = focusedRow()?.entry, !entry.item.isDraft else { return nil }
        return .row(entry.item)
    }

    func makeActions() -> [ActionCommand] {
        func accels(_ name: String) -> [String] {
            Self.localShortcuts.first { $0.action == name }?.accels ?? []
        }
        func command(
            _ name: String,
            isEnabled: @escaping @MainActor (FilesPanel, FileTarget, FileTreeModel) -> Bool = { _, _, _ in true },
            run: @escaping @MainActor (FilesPanel, FileTarget, FileTreeModel) -> Void
        ) -> ActionCommand {
            ActionCommand(
                name: name, accels: accels(name),
                isEnabled: { [weak self] in
                    // Nothing acts while a field is open: F2 or Delete there
                    // edit the name.
                    guard let self, !self.isEditing, let model = self.model, let target = self.actionTarget else {
                        return false
                    }
                    return isEnabled(self, target, model)
                },
                run: { [weak self] in
                    guard let self, !self.isEditing, let model = self.model, let target = self.actionTarget else { return }
                    run(self, target, model)
                }
            )
        }
        let isFile: @MainActor (FilesPanel, FileTarget, FileTreeModel) -> Bool = { _, target, _ in !target.isDirectory }
        let isLocal: @MainActor (FilesPanel, FileTarget, FileTreeModel) -> Bool = { _, _, model in model.isEditable }
        let isLocalRow: @MainActor (FilesPanel, FileTarget, FileTreeModel) -> Bool = { _, target, model in
            model.isEditable && target.item != nil
        }
        let isLocalDirectory: @MainActor (FilesPanel, FileTarget, FileTreeModel) -> Bool = { _, target, model in
            model.isEditable && target.isDirectory && !(target.item.map(model.isRestricted) ?? false)
        }
        return [
            command("open", isEnabled: { panel, target, model in
                isFile(panel, target, model) && panel.services.canOpenFiles
            }) { panel, target, _ in panel.open(target.path, placement: .tab) },
            command("open-side", isEnabled: { panel, target, model in
                isFile(panel, target, model) && panel.services.canOpenFiles
            }) { panel, target, _ in panel.open(target.path, placement: .side) },
            // Only a row on this machine has a `LocalFile` to hand over.
            command("open-default", isEnabled: { panel, target, model in
                isLocal(panel, target, model) && panel.services.canOpenExternally
            }) { panel, target, model in
                guard let file = model.file(atPath: target.path).localFile else { return }
                panel.services.openExternally(file)
            },
            command("reveal", isEnabled: { panel, target, model in
                isLocal(panel, target, model) && panel.services.canReveal
            }) { panel, target, model in
                guard let file = model.file(atPath: target.path).localFile else { return }
                panel.services.reveal(file)
            },
            command("copy-path") { panel, target, _ in panel.copyText(target.path) },
            command("copy-path-host", isEnabled: { _, _, model in model.remoteHost != nil }) { panel, target, model in
                guard let host = model.remoteHost else { return }
                panel.copyText("\(host):\(target.path)")
            },
            command("cd", isEnabled: { _, target, model in model.isEditable && target.isDirectory }) { panel, target, _ in
                panel.changeDirectory(to: target)
            },
            command("new-file", isEnabled: isLocalDirectory) { panel, target, model in
                model.beginNewFile(in: target.path)
                panel.focusRow(atPath: target.path + "/\u{1}draft")
            },
            command("new-folder", isEnabled: isLocalDirectory) { panel, target, model in
                model.beginNewFolder(in: target.path)
                panel.focusRow(atPath: target.path + "/\u{1}draft")
            },
            command("rename", isEnabled: isLocalRow) { panel, target, model in
                guard let item = target.item else { return }
                model.beginRename(item)
                panel.refreshRows()
                panel.focusRow(atPath: item.path)
            },
            command("trash", isEnabled: isLocalRow) { panel, target, model in
                guard let item = target.item, let file = model.file(atPath: item.path).localFile else { return }
                panel.moveToTrash(file, item: item, in: model)
            },
            command("menu") { panel, target, _ in
                panel.showMenuForKeyboard(target)
            },
        ]
    }

    /// The menu for `target`, as macOS builds it: what would hand a remote
    /// path to this machine is left out, not greyed — on a remote tree it
    /// could never be offered.
    func menuItems(for target: FileTarget) -> [MenuItem] {
        func item(_ label: String, _ name: String) -> MenuItem {
            .action(label, "\(Self.actionPrefix).\(name)")
        }
        let isEditable = model?.isEditable ?? false
        var opening: [MenuItem] = []
        if !target.isDirectory {
            opening += [item(FilesText.open, "open"), item(FilesText.openToSide, "open-side")]
        }
        if isEditable {
            opening += [item(FilesText.openInDefaultApp, "open-default"), item(FilesText.revealInFileManager, "reveal")]
        }
        var paths = [item(FilesText.copyPath, "copy-path")]
        if model?.remoteHost != nil { paths.append(item(FilesText.copyPathWithHost, "copy-path-host")) }
        // Not on a remote row, unlike macOS, which keeps it because the
        // terminal is on that host. The tree outlives that by up to a poll:
        // a pane that has just left ssh would get a path the host chose
        // typed into this machine's shell — a local command built from
        // remote data.
        if target.isDirectory, isEditable { paths.append(item(FilesText.cdHere, "cd")) }
        var sections: [MenuItem] = [.section(opening), .section(paths)]
        if target.isDirectory, isEditable {
            sections.append(.section([item(FilesText.newFile, "new-file"), item(FilesText.newFolder, "new-folder")]))
        }
        if isEditable, target.item != nil {
            sections.append(.section([item(FilesText.rename, "rename"), item(FilesText.moveToTrash, "trash")]))
        }
        return sections.filter {
            if case .section(let items, _) = $0 { return !items.isEmpty }
            return true
        }
    }

    // MARK: - The menu

    /// Targets the actions at `target` and pops its menu up at `point` in
    /// `anchor`. Nil, targeting nothing, when `anchor` is not on screen: a
    /// target with no menu to close would never be cleared.
    @discardableResult
    func showMenu(
        for target: FileTarget, at point: (x: Double, y: Double), in anchor: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget>? {
        let serial = prepareMenu(for: target)
        guard gtk_widget_get_mapped(anchor) != 0 else {
            endMenu(serial)
            return nil
        }
        let menu = Menus.make(menuItems(for: target))
        defer { g_object_unref(UnsafeMutableRawPointer(menu)) }
        let popover = Menus.popover(menu, at: point, in: anchor)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            // After the chosen item has run: GTK closes the menu first and
            // activates the item next, in the same turn.
            GLibTimeout.once(after: 0) { [weak self] in self?.endMenu(serial) }
        }
        return popover
    }

    /// Points the actions at `target` and refreshes their enabled states,
    /// which greys the menu's items. Returns the menu's number for `endMenu`.
    @discardableResult
    func prepareMenu(for target: FileTarget) -> Int {
        menuSerial += 1
        menuTarget = target
        actions.refresh()
        return menuSerial
    }

    /// Points the actions back at the focused row — unless a later menu has
    /// opened since `serial`'s.
    func endMenu(_ serial: Int) {
        guard serial == menuSerial else { return }
        menuTarget = nil
        actions.refresh()
    }

    /// Menu or Shift+F10: the focused row's menu, under the row.
    func showMenuForKeyboard(_ target: FileTarget) {
        guard let row = focusedRow() else {
            showMenu(for: target, at: (12, 12), in: list)
            return
        }
        let height = Double(gtk_widget_get_height(row.root))
        showMenu(for: target, at: (24, height), in: row.root)
    }

    /// A right-click below the rows: the root's own menu — New File and New
    /// Folder at the top level, which macOS offers on no row.
    func connectListBackgroundMenu() {
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_SECONDARY))
        // On the release, as the rows' menu, for the same reason.
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "released") { [weak self] _, x, y in
            guard let self, let model = self.model, !model.rootPath.isEmpty, model.status == .ready, !self.isEditing,
                  !self.isRowWidget(at: (x, y)) else { return }
            self.showMenu(for: .root(model.rootPath), at: (x, y), in: self.list)
        }
        gtk_widget_add_controller(list, click)
    }

    private func isRowWidget(at point: (x: Double, y: Double)) -> Bool {
        var widget = gtk_widget_pick(list, point.x, point.y, GTK_PICK_DEFAULT)
        while let current = widget, current != list {
            if Ownership.controller(of: current, as: FileTreeRow.self) != nil { return true }
            widget = gtk_widget_get_parent(current)
        }
        return false
    }

    /// Right opens the focused folder, Left closes it — or, on a row inside
    /// a closed-for-now folder, moves to that folder — as GTK's own tree
    /// view and file managers do. In the capture phase on the list, ahead of
    /// the list view's own bindings, and only for a focused row: keys meant
    /// for an open field go to it.
    func connectTreeKeys() {
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, state in
            guard let self, state.rawValue & gtk_accelerator_get_default_mod_mask().rawValue == 0,
                  let row = self.focusedRow(), !row.isShowingField, let entry = row.entry, let model = self.model
            else { return false }
            let rtl = gtk_widget_get_direction(self.list) == GTK_TEXT_DIR_RTL
            switch Int32(keyval) {
            case GDK_KEY_Right, GDK_KEY_KP_Right:
                return rtl ? self.collapseOrParent(entry.item, in: model) : self.expand(entry.item, in: model)
            case GDK_KEY_Left, GDK_KEY_KP_Left:
                return rtl ? self.expand(entry.item, in: model) : self.collapseOrParent(entry.item, in: model)
            default:
                return false
            }
        }
        gtk_widget_add_controller(list, keys)
    }

    /// Right: opens a closed folder. True when the key was used.
    func expand(_ item: FileTreeModel.Item, in model: FileTreeModel) -> Bool {
        guard item.isDirectory, !item.isDraft else { return false }
        if !model.isExpanded(item) { toggle(item) }
        return true
    }

    /// Left: closes an open folder, else moves to the folder holding the
    /// row. True when the key was used.
    func collapseOrParent(_ item: FileTreeModel.Item, in model: FileTreeModel) -> Bool {
        if item.isDirectory, model.isExpanded(item) {
            toggle(item)
            return true
        }
        let parent = (item.path as NSString).deletingLastPathComponent
        guard parent != model.rootPath, model.items.contains(where: { $0.path == parent }) else { return false }
        focusRow(atPath: parent)
        return true
    }

    // MARK: - Operations

    /// Opens the row at `path` on the machine the rows come from.
    func open(_ path: String, placement: PanelFilePlacement) {
        guard let model else { return }
        services.openFile(model.file(atPath: path), placement: placement)
    }

    /// Types `cd '<path>'` into the followed terminal. A path with a
    /// control character in it is never typed — the line editor would act
    /// on it — so the user is told why nothing happened.
    func changeDirectory(to target: FileTarget) {
        // A remote row's path is the host's to choose; see `menuItems`.
        guard model?.isEditable == true else { return }
        guard ShellText.isSafeToType(target.path) else {
            services.showToast(FilesText.cannotTypePath(FileNameDisplay.visible(target.name)))
            return
        }
        if !services.changeDirectory(to: target.path) {
            services.showToast(FilesText.noTerminal)
        }
    }

    /// Moves `item` to the Trash at once, as macOS's tree does: the Trash
    /// gives it back, so there is nothing to confirm. The model reports a
    /// failure — no trash on that file system, no permission — itself.
    /// `file` is the row's file on this machine: a remote row has none, so
    /// it cannot reach this machine's Trash.
    func moveToTrash(_ file: LocalFile, item: FileTreeModel.Item, in model: FileTreeModel) {
        guard file.path == item.path else { return }
        let neighbour = neighbourPath(of: item)
        model.moveToTrash(item)
        gitStatusAfterChange()
        if let neighbour { focusRow(atPath: neighbour) }
    }

    /// The row that takes focus when `item`'s goes: the next one at the
    /// same depth or above, else the one before.
    private func neighbourPath(of item: FileTreeModel.Item) -> String? {
        let items = lastItems
        guard let index = items.firstIndex(where: { $0.path == item.path }) else { return nil }
        if let next = items[(index + 1)...].first(where: { $0.depth <= item.depth }) { return next.path }
        return index > 0 ? items[index - 1].path : nil
    }

    /// Ends the inline field of `row`: `text` is what to name the file, nil
    /// to cancel. Called by the row on Return, Escape, or losing focus.
    func finishEdit(of row: FileTreeRow, text: String?, restoresFocus: Bool) {
        guard let model, let entry = row.entry else { return }
        let item = entry.item
        var focusPath: String?
        if item.isDraft {
            guard model.draft != nil else { return }
            let parent = (item.path as NSString).deletingLastPathComponent
            focusPath = parent
            if let text {
                // An empty name cancels, as in VS Code and on macOS.
                if let created = model.commitDraft(name: text) {
                    focusPath = created
                    open(created, placement: .tab)
                } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // A folder, or a name that failed: its row, if it is
                    // there, else the parent's.
                    let named = (parent as NSString).appendingPathComponent(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    if model.items.contains(where: { $0.path == named }) { focusPath = named }
                }
                gitStatusAfterChange()
            } else {
                model.cancelDraft()
            }
        } else {
            guard model.renamingPath == item.path else { return }
            focusPath = item.path
            if let text {
                if let newPath = model.rename(item, to: text) {
                    focusPath = newPath
                    // Tabs on the file, or on files under a renamed folder,
                    // follow it.
                    services.workspace.fileRenamed(from: item.path, to: newPath)
                    gitStatusAfterChange()
                }
            } else {
                model.cancelRename()
            }
        }
        refreshRows()
        actions.refresh()
        if restoresFocus, let focusPath { focusRow(atPath: focusPath) }
        if syncAfterEditPending() { syncTree(.event) }
    }
}
