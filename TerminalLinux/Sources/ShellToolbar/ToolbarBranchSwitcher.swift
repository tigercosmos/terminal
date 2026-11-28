//
//  ToolbarBranchSwitcher.swift
//  TerminalLinux
//
//  terminal/ContentView.swift's `BottomToolbarView.branchPicker`,
//  `BranchSearchField` and `InstantPopoverPresenter` at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import TerminalCore

/// The branch button's popover: a search field over the local branches,
/// the current one first and checked, the default one badged.
///
/// macOS's, as it is there: typing filters (case-insensitively, the white
/// space around the query ignored); Return switches when the query has left
/// exactly one branch that is not the current one; a click on a row
/// switches to it; "No matches" when nothing is left. There is no "create
/// branch" here — macOS's toolbar has none; the Git panel's branch menu
/// does.
///
/// The keyboard reaches everything, which macOS leaves to AppKit: Down from
/// the field moves into the list, Up from its first row back to the field,
/// Return or Space on a row switches, typing while a row has the keyboard goes on
/// filtering, and Escape closes it.
///
/// Rebuilt as it opens from what the toolbar hands `load`, and again if the
/// repository changes under it while open; the query stays.
///
/// Ownership: the branch button (a `GtkMenuButton`) owns `popover`; the
/// toolbar owns this object, which keeps plain pointers into the popover.
final class ToolbarBranchSwitcher {
    let popover: UnsafeMutablePointer<GtkWidget>
    let search: UnsafeMutablePointer<GtkWidget>
    let list: UnsafeMutablePointer<GtkWidget>
    let scrolled: UnsafeMutablePointer<GtkWidget>
    let emptyLabel: UnsafeMutablePointer<GtkWidget>
    /// Why nothing can be chosen, for a repository on another machine.
    let note: UnsafeMutablePointer<GtkWidget>

    /// The branches the list shows, in order; a row's index is its position.
    private(set) var shown: [String] = []
    private var branches: [String] = []
    private var current: String?
    private var defaultBranch: String?
    private(set) var canSwitch = false
    private var appliedQuery = ""

    /// Called with the branch to switch to, after the popover has closed.
    var onSwitch: ((String) -> Void)?
    /// Called as the popover opens, to `load` it.
    var onOpen: (() -> Void)?

    init() {
        ToolbarStyle.sheet.installOnce()
        search = gtk_search_entry_new()!
        Widgets.setProperty(search, "placeholder-text", ToolbarText.filterBranches)
        Widgets.setAccessibleLabel(search, ToolbarText.filterBranches)
        gtk_widget_set_margin_start(search, 8)
        gtk_widget_set_margin_end(search, 8)
        gtk_widget_set_margin_top(search, 8)
        gtk_widget_set_margin_bottom(search, 8)

        note = Widgets.label("", classes: [ToolbarStyle.note], wraps: true)
        gtk_widget_set_visible(note, 0)

        list = gtk_list_box_new()!
        gtk_list_box_set_selection_mode(terminal_gtk_list_box(list), GTK_SELECTION_NONE)
        Widgets.addClasses(list, [ToolbarStyle.switcherList])
        Widgets.setAccessibleLabel(list, ToolbarText.switchBranch)
        gtk_widget_set_margin_start(list, 5)
        gtk_widget_set_margin_end(list, 5)
        gtk_widget_set_margin_top(list, 5)
        gtk_widget_set_margin_bottom(list, 5)
        scrolled = Widgets.scrolled(list)
        gtk_widget_set_vexpand(scrolled, 1)

        emptyLabel = Widgets.label(ToolbarText.noMatches, classes: [CSSClass.dimLabel], xalign: 0.5)
        gtk_widget_set_vexpand(emptyLabel, 1)
        gtk_widget_set_valign(emptyLabel, GTK_ALIGN_START)
        gtk_widget_set_margin_top(emptyLabel, 24)
        gtk_widget_set_visible(emptyLabel, 0)

        let content = Widgets.box(GTK_ORIENTATION_VERTICAL, [
            search, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, note, scrolled, emptyLabel,
        ], classes: [ToolbarStyle.switcher])
        gtk_widget_set_size_request(content, 260, 250)
        popover = gtk_popover_new()!
        gtk_popover_set_child(terminal_gtk_popover(popover), content)

        connectSignals()
    }

    private func connectSignals() {
        GObjectSignal.connect(popover, "show") { [weak self] in
            guard let self else { return }
            gtk_editable_set_text(terminal_gtk_editable(search), "")
            onOpen?()
            applyFilter()
            gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(scrolled)), 0)
            gtk_widget_grab_focus(search)
        }
        // `changed` rather than `search-changed`, which waits 150 ms: macOS
        // filters as each key lands, and a list of branches is short.
        GObjectSignal.connect(search, "changed") { [weak self] in self?.applyFilter() }
        GObjectSignal.connect(search, "activate") { [weak self] in self?.submit() }
        // Escape in the field ends the search, which here is the popover.
        GObjectSignal.connect(search, "stop-search") { [weak self] in self?.close() }
        GObjectSignal.onObject(list, "row-activated") { [weak self] row in
            guard let self, let row else { return }
            activateRow(at: Int(gtk_list_box_row_get_index(terminal_gtk_list_box_row(row))))
        }

        let searchKeys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(searchKeys) { [weak self] keyval, _, _ in
            guard let self, Int32(keyval) == GDK_KEY_Down || Int32(keyval) == GDK_KEY_KP_Down else { return false }
            return focusFirstRow()
        }
        gtk_widget_add_controller(search, searchKeys)

        // Up from the first row goes back to the field, and typing while a
        // row has the keyboard goes on filtering. Not the search entry's
        // key capture: that forwards Return too, which would answer the
        // field's Return instead of activating the row.
        let listKeys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(listKeys) { [weak self] keyval, _, state in
            guard let self else { return false }
            if Int32(keyval) == GDK_KEY_Up || Int32(keyval) == GDK_KEY_KP_Up {
                guard let first = firstChoosableRow(), gtk_widget_has_focus(first) != 0 else { return false }
                gtk_widget_grab_focus(search)
                return true
            }
            let commands = GDK_CONTROL_MASK.rawValue | GDK_ALT_MASK.rawValue | GDK_SUPER_MASK.rawValue
            let character = gdk_keyval_to_unicode(keyval)
            guard state.rawValue & commands == 0, character > 0x20, character != 0x7F,
                  let scalar = Unicode.Scalar(character) else { return false }
            let editable = terminal_gtk_editable(search)
            gtk_widget_grab_focus(search)
            var position = Int32(-1)
            gtk_editable_insert_text(editable, String(Character(scalar)), -1, &position)
            gtk_editable_set_position(editable, -1)
            return true
        }
        gtk_widget_add_controller(list, listKeys)
    }

    // MARK: - Contents

    /// What to choose from. `canSwitch` false greys every row — while an
    /// operation runs, as macOS disables them, and for another machine's
    /// repository, which `readOnlyHost` names in a note over the list.
    func load(
        branches: [String], current: String?, defaultBranch: String?, canSwitch: Bool, readOnlyHost: String?
    ) {
        let changed = branches != self.branches || current != self.current
            || defaultBranch != self.defaultBranch || canSwitch != self.canSwitch
        self.branches = branches
        self.current = current
        self.defaultBranch = defaultBranch
        self.canSwitch = canSwitch
        if let readOnlyHost {
            gtk_label_set_text(terminal_gtk_label(note), ToolbarText.readOnly(host: UntrustedText.singleLine(readOnlyHost)))
        }
        gtk_widget_set_visible(note, readOnlyHost == nil ? 0 : 1)
        // Rebuilt only when something changed: a refresh landing while a row
        // has the keyboard would otherwise take it away.
        if changed { applyFilter() }
    }

    var query: String {
        String(cString: gtk_editable_get_text(terminal_gtk_editable(search)))
    }

    func applyFilter() {
        appliedQuery = query
        shown = BranchList.filtered(branches, query: query, current: current)
        let box = terminal_gtk_list_box(list)
        while let child = gtk_widget_get_first_child(list) {
            gtk_list_box_remove(box, child)
        }
        for branch in shown {
            gtk_list_box_append(box, makeRow(branch))
        }
        let isEmpty = shown.isEmpty
        gtk_widget_set_visible(scrolled, isEmpty ? 0 : 1)
        gtk_widget_set_visible(emptyLabel, isEmpty ? 1 : 0)
    }

    private func makeRow(_ branch: String) -> UnsafeMutablePointer<GtkWidget> {
        let isCurrent = branch == current
        let check = gtk_image_new_from_icon_name("object-select-symbolic")!
        gtk_widget_set_opacity(check, isCurrent ? 1 : 0)
        let name = UntrustedText.singleLine(branch)
        let label = Widgets.label(name)
        gtk_label_set_ellipsize(terminal_gtk_label(label), PANGO_ELLIPSIZE_MIDDLE)
        gtk_widget_set_hexpand(label, 1)
        var children = [check, label]
        if branch == defaultBranch {
            let badge = Widgets.label(ToolbarText.defaultBadge, classes: [ToolbarStyle.defaultBadge])
            gtk_widget_set_valign(badge, GTK_ALIGN_CENTER)
            children.append(badge)
        }
        let content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 7, children)
        let row = gtk_list_box_row_new()!
        gtk_list_box_row_set_child(terminal_gtk_list_box_row(row), content)
        // The current branch is shown, checked, and not offered.
        gtk_widget_set_sensitive(row, canSwitch && !isCurrent ? 1 : 0)
        Widgets.setAccessibleLabel(row, name)
        return row
    }

    // MARK: - Choosing

    /// A row clicked, or Return or Space on it.
    func activateRow(at index: Int) {
        guard shown.indices.contains(index) else { return }
        choose(shown[index])
    }

    /// Return in the search field.
    func submit() {
        if query != appliedQuery { applyFilter() }
        guard canSwitch, let branch = BranchList.submitTarget(shown, current: current) else { return }
        choose(branch)
    }

    private func choose(_ branch: String) {
        guard canSwitch, branch != current else { return }
        close()
        onSwitch?(branch)
    }

    /// Closes the popover if it is open. GTK's popdown of one never shown
    /// reaches for a root it does not have.
    func close() {
        guard gtk_widget_get_visible(popover) != 0 else { return }
        // Take the keyboard out of the field first. Hidden while it still
        // has focus, the field never hears it leave ("GtkText - did not
        // receive a focus-out event"), and the next click on the branch
        // button could then go unanswered. Whoever opened the popover gives
        // the keyboard back once it has closed.
        if let root = gtk_widget_get_root(popover), let focus = gtk_root_get_focus(root),
           gtk_widget_is_ancestor(focus, popover) != 0 {
            gtk_root_set_focus(root, nil)
        }
        gtk_popover_popdown(terminal_gtk_popover(popover))
    }

    /// The first row that can be chosen, nil when none can.
    func firstChoosableRow() -> UnsafeMutablePointer<GtkWidget>? {
        var child = gtk_widget_get_first_child(list)
        while let row = child {
            if gtk_widget_get_sensitive(row) != 0 { return row }
            child = gtk_widget_get_next_sibling(row)
        }
        return nil
    }

    private func focusFirstRow() -> Bool {
        guard let row = firstChoosableRow() else { return false }
        gtk_widget_grab_focus(row)
        return true
    }

    /// The branch on the row at `index`, as tests and the keyboard reach it.
    func row(at index: Int) -> UnsafeMutablePointer<GtkWidget>? {
        gtk_list_box_get_row_at_index(terminal_gtk_list_box(list), Int32(index)).map { terminal_gtk_widget(UnsafeMutableRawPointer($0))! }
    }
}
