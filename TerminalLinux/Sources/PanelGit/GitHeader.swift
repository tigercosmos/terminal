//
//  GitHeader.swift
//  TerminalLinux
//
//  The header of terminal/RightSidebarView.swift's `GitPanel` (`header`,
//  `branchLabel`, `branchMenu`, `moreMenu`) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore

/// The Git panel's top line: the branch (a menu that switches and creates
/// branches, for a repository that can be changed), a spinner while the
/// repository is first found, then Filter, Refresh and the actions menu.
///
/// macOS's branch menu is an `NSMenu` of branches. Here it is a popover
/// with a search field over the list — a repository with two hundred
/// branches is a long menu — and "Create New Branch…" under it.
///
/// Ownership: the panel owns this (and `widget` is in the panel's tree); the
/// closures it is given capture the panel weakly.
final class GitHeader {
    let widget: UnsafeMutablePointer<GtkWidget>

    /// The branch as a menu button, and as a plain title where nothing may
    /// change (another machine's repository, or none).
    let titleStack: UnsafeMutablePointer<GtkWidget>
    let branchButton: UnsafeMutablePointer<GtkWidget>
    private let branchIconStack: UnsafeMutablePointer<GtkWidget>
    private let branchSpinner: UnsafeMutablePointer<GtkWidget>
    let branchTitle: UnsafeMutablePointer<GtkWidget>
    let branchSubtitle: UnsafeMutablePointer<GtkWidget>
    let staticTitle: UnsafeMutablePointer<GtkWidget>
    let staticSubtitle: UnsafeMutablePointer<GtkWidget>

    let resolvingSpinner: UnsafeMutablePointer<GtkWidget>
    let filterButton: UnsafeMutablePointer<GtkWidget>
    let refreshButton: UnsafeMutablePointer<GtkWidget>
    let moreButton: UnsafeMutablePointer<GtkWidget>
    private let moreIconStack: UnsafeMutablePointer<GtkWidget>
    private let moreSpinner: UnsafeMutablePointer<GtkWidget>

    let picker: GitBranchPicker

    var onFilterToggled: ((Bool) -> Void)?
    var onRefresh: (() -> Void)?

    /// Set while the header pushes state into its toggle, so that is not
    /// taken for the user's click.
    private var isApplying = false

    init(picker: GitBranchPicker) {
        self.picker = picker
        GitStyle.sheet.installOnce()

        // The branch menu: icon (or spinner), branch name over the path.
        let branchIcon = Self.branchIcon()
        branchSpinner = gtk_spinner_new()!
        branchIconStack = Self.iconStack(branchIcon, branchSpinner)
        branchTitle = Widgets.label("", classes: [GitStyle.branchTitle])
        branchSubtitle = Widgets.label("", classes: [GitStyle.subtitle])
        gtk_label_set_ellipsize(terminal_gtk_label(branchSubtitle), PANGO_ELLIPSIZE_MIDDLE)
        let branchText = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 0, [branchTitle, branchSubtitle])
        gtk_widget_set_hexpand(branchText, 1)
        let branchContent = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [branchIconStack, branchText])
        branchButton = gtk_menu_button_new()!
        gtk_menu_button_set_child(terminal_gtk_menu_button(branchButton), branchContent)
        gtk_menu_button_set_has_frame(terminal_gtk_menu_button(branchButton), 0)
        gtk_menu_button_set_popover(terminal_gtk_menu_button(branchButton), picker.popover)
        gtk_widget_set_tooltip_text(branchButton, GitText.switchOrCreateBranch)
        gtk_widget_set_hexpand(branchButton, 1)

        staticTitle = Widgets.label("", classes: [GitStyle.branchTitle])
        staticSubtitle = Widgets.label("", classes: [GitStyle.subtitle])
        gtk_label_set_ellipsize(terminal_gtk_label(staticSubtitle), PANGO_ELLIPSIZE_MIDDLE)
        let staticText = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 0, [staticTitle, staticSubtitle])
        gtk_widget_set_hexpand(staticText, 1)
        let staticRow = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [Self.branchIcon(), staticText])
        gtk_widget_set_margin_start(staticRow, 6)

        titleStack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(titleStack), branchButton, "menu")
        gtk_stack_add_named(terminal_gtk_stack(titleStack), staticRow, "static")
        gtk_stack_set_hhomogeneous(terminal_gtk_stack(titleStack), 0)
        gtk_widget_set_hexpand(titleStack, 1)

        resolvingSpinner = gtk_spinner_new()!
        Widgets.setAccessibleLabel(resolvingSpinner, GitText.refreshing)
        gtk_widget_set_tooltip_text(resolvingSpinner, GitText.refreshing)

        filterButton = gtk_toggle_button_new()!
        Widgets.setProperty(filterButton, "icon-name", "edit-find-symbolic")
        refreshButton = gtk_button_new_from_icon_name("view-refresh-symbolic")!
        for (button, label) in [(filterButton, GitText.filterChangedFiles), (refreshButton, GitText.refresh)] {
            gtk_widget_set_tooltip_text(button, label)
            Widgets.setAccessibleLabel(button, label)
        }

        moreSpinner = gtk_spinner_new()!
        moreIconStack = Self.iconStack(gtk_image_new_from_icon_name("view-more-symbolic")!, moreSpinner)
        moreButton = gtk_menu_button_new()!
        gtk_menu_button_set_child(terminal_gtk_menu_button(moreButton), moreIconStack)
        gtk_widget_set_tooltip_text(moreButton, GitText.moreActionsHelp)
        Widgets.setAccessibleLabel(moreButton, GitText.moreGitActions)

        for button in [filterButton, refreshButton, moreButton] {
            Widgets.addClasses(button, [CSSClass.flat, GitStyle.headerButton])
            gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
        }
        gtk_menu_button_set_has_frame(terminal_gtk_menu_button(moreButton), 0)

        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 2, [
            titleStack, resolvingSpinner, filterButton, refreshButton, moreButton,
        ], classes: [GitStyle.header])

        GObjectSignal.connect(filterButton, "toggled") { [weak self] in
            guard let self, !isApplying else { return }
            onFilterToggled?(gtk_toggle_button_get_active(terminal_gtk_toggle_button(filterButton)) != 0)
        }
        GObjectSignal.connect(refreshButton, "clicked") { [weak self] in self?.onRefresh?() }
    }

    private static func branchIcon() -> UnsafeMutablePointer<GtkWidget> {
        // Adwaita 42 has no branch symbol; the panel switcher's Git icon is
        // the closest it has (`PanelKind.iconName(of: .git)`).
        let icon = gtk_image_new_from_icon_name("emblem-shared-symbolic")!
        Widgets.addClasses(icon, [CSSClass.accent])
        gtk_widget_set_valign(icon, GTK_ALIGN_CENTER)
        return icon
    }

    /// An icon that a spinner replaces in place while its control's
    /// operation runs, so the control never changes size.
    private static func iconStack(
        _ icon: UnsafeMutablePointer<GtkWidget>, _ spinner: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget> {
        let stack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(stack), icon, "icon")
        gtk_stack_add_named(terminal_gtk_stack(stack), spinner, "spinner")
        gtk_widget_set_valign(stack, GTK_ALIGN_CENTER)
        return stack
    }

    private static func setLoading(_ stack: UnsafeMutablePointer<GtkWidget>, _ spinner: UnsafeMutablePointer<GtkWidget>, _ isLoading: Bool) {
        gtk_stack_set_visible_child_name(terminal_gtk_stack(stack), isLoading ? "spinner" : "icon")
        isLoading ? gtk_spinner_start(terminal_gtk_spinner(spinner)) : gtk_spinner_stop(terminal_gtk_spinner(spinner))
    }

    /// Pushes the model into the header.
    func render(_ model: GitStatusModel, loading: GitOperationTrigger?, isFilterShown: Bool) {
        let branch = model.branch.map(UntrustedText.singleLine) ?? GitText.detachedHEADTitle
        let path = UntrustedText.singleLine(model.displayPath)
        if model.isRepo && model.isEditable {
            gtk_stack_set_visible_child_name(terminal_gtk_stack(titleStack), "menu")
            gtk_label_set_text(terminal_gtk_label(branchTitle), branch)
            gtk_label_set_text(terminal_gtk_label(branchSubtitle), path)
            Widgets.setAccessibleLabel(branchButton, GitText.currentBranch(model.branch.map(UntrustedText.singleLine)))
            Self.setLoading(branchIconStack, branchSpinner, loading == .branchMenu && model.isBusy)
        } else {
            gtk_stack_set_visible_child_name(terminal_gtk_stack(titleStack), "static")
            gtk_label_set_text(terminal_gtk_label(staticTitle), model.isRepo ? branch : PanelKind.title(of: .git))
            gtk_label_set_text(terminal_gtk_label(staticSubtitle), path)
            gtk_widget_set_visible(staticSubtitle, path.isEmpty ? 0 : 1)
            Widgets.setAccessibleLabel(staticTitle, model.isRepo
                ? GitText.currentBranch(model.branch.map(UntrustedText.singleLine)) : PanelKind.title(of: .git))
        }

        // Only repository discovery spins here; a user's operation reports
        // itself in the control that started it.
        let resolving = model.isResolvingInitialStatus
        gtk_widget_set_visible(resolvingSpinner, resolving ? 1 : 0)
        resolving ? gtk_spinner_start(terminal_gtk_spinner(resolvingSpinner)) : gtk_spinner_stop(terminal_gtk_spinner(resolvingSpinner))

        for button in [filterButton, refreshButton, moreButton] {
            gtk_widget_set_visible(button, model.isRepo ? 1 : 0)
        }
        isApplying = true
        let toggle = terminal_gtk_toggle_button(filterButton)
        if (gtk_toggle_button_get_active(toggle) != 0) != isFilterShown { gtk_toggle_button_set_active(toggle, isFilterShown ? 1 : 0) }
        isApplying = false
        gtk_widget_set_sensitive(refreshButton, model.isBusy || model.isResolvingInitialStatus ? 0 : 1)

        let moreLoading = loading == .moreMenu && model.isBusy
        Self.setLoading(moreIconStack, moreSpinner, moreLoading)
        // While Fetch or Push runs, the button that started it says so.
        gtk_widget_set_tooltip_text(moreButton, moreLoading ? (model.operation?.statusLabel ?? GitText.moreActionsHelp) : GitText.moreActionsHelp)
    }

    /// Replaces the actions menu. The model is the caller's, unreffed by it
    /// once this has taken its own reference.
    func setMoreMenu(_ menu: OpaquePointer) {
        gtk_menu_button_set_menu_model(terminal_gtk_menu_button(moreButton), terminal_g_menu_model(UnsafeMutableRawPointer(menu)))
    }
}

// MARK: - The branch picker

/// The branch menu's popover: a search field, the local branches (the
/// current one checked and not selectable), and "Create New Branch…".
///
/// Rebuilt each time it opens, from the model as it is then: the list of
/// branches only changes on a refresh, and a menu shows what was true when
/// it was opened.
///
/// Ownership: the header's menu button owns `popover`; the panel owns this
/// object, which keeps plain pointers into the popover.
final class GitBranchPicker {
    let popover: UnsafeMutablePointer<GtkWidget>
    let search: UnsafeMutablePointer<GtkWidget>
    let list: UnsafeMutablePointer<GtkWidget>
    let createButton: UnsafeMutablePointer<GtkWidget>

    /// The branches the list shows, in order; the row index is the position.
    private(set) var shown: [String] = []
    private var branches: [String] = []
    private var current: String?

    var onSwitch: ((String) -> Void)?
    var onCreate: (() -> Void)?
    /// Called as the popover opens, to load the branches.
    var onOpen: (() -> Void)?

    init() {
        search = gtk_search_entry_new()!
        Widgets.setProperty(search, "placeholder-text", GitText.filterBranches)
        Widgets.setAccessibleLabel(search, GitText.filterBranches)
        list = gtk_list_box_new()!
        gtk_list_box_set_selection_mode(terminal_gtk_list_box(list), GTK_SELECTION_NONE)
        Widgets.addClasses(list, [GitStyle.branchList, CSSClass.navigationSidebar])
        Widgets.setAccessibleLabel(list, GitText.switchOrCreateBranch)
        let scrolled = Widgets.scrolled(list)
        gtk_scrolled_window_set_propagate_natural_height(terminal_gtk_scrolled_window(scrolled), 1)
        gtk_scrolled_window_set_max_content_height(terminal_gtk_scrolled_window(scrolled), 320)
        createButton = gtk_button_new_with_label(GitText.createNewBranchEllipsis)!
        Widgets.addClasses(createButton, [CSSClass.flat])
        if let label = gtk_button_get_child(terminal_gtk_button(createButton)) {
            gtk_label_set_xalign(terminal_gtk_label(label), 0)
        }
        let separator = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!
        let content = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 6, [search, scrolled, separator, createButton])
        gtk_widget_set_size_request(content, 240, -1)
        popover = gtk_popover_new()!
        gtk_popover_set_child(terminal_gtk_popover(popover), content)

        GObjectSignal.connect(popover, "show") { [weak self] in
            guard let self else { return }
            gtk_editable_set_text(terminal_gtk_editable(search), "")
            onOpen?()
            gtk_widget_grab_focus(search)
        }
        GObjectSignal.connect(search, "search-changed") { [weak self] in self?.applyFilter() }
        // Return in the field takes the first match, as a filtered menu would.
        GObjectSignal.connect(search, "activate") { [weak self] in
            guard let self else { return }
            let current = current
            guard let first = shown.first(where: { $0 != current }) else { return }
            choose(first)
        }
        GObjectSignal.onObject(list, "row-activated") { [weak self] row in
            guard let self, let row else { return }
            let index = Int(gtk_list_box_row_get_index(terminal_gtk_list_box_row(row)))
            guard shown.indices.contains(index) else { return }
            choose(shown[index])
        }
        GObjectSignal.connect(createButton, "clicked") { [weak self] in
            guard let self else { return }
            gtk_popover_popdown(terminal_gtk_popover(popover))
            onCreate?()
        }
    }

    /// Loads the branches to pick from. `isBusy` greys every row and the
    /// create button, as macOS disables them while an operation runs.
    func load(branches: [String], current: String?, isBusy: Bool) {
        self.branches = branches
        self.current = current
        gtk_widget_set_sensitive(createButton, isBusy ? 0 : 1)
        gtk_widget_set_sensitive(list, isBusy ? 0 : 1)
        applyFilter()
    }

    private func applyFilter() {
        let query = String(cString: gtk_editable_get_text(terminal_gtk_editable(search)))
            .trimmingCharacters(in: .whitespaces)
        shown = branches.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
        let box = terminal_gtk_list_box(list)
        while let child = gtk_widget_get_first_child(list) {
            gtk_list_box_remove(box, child)
        }
        for branch in shown {
            let check = gtk_image_new_from_icon_name("object-select-symbolic")!
            gtk_widget_set_opacity(check, branch == current ? 1 : 0)
            let label = Widgets.label(UntrustedText.singleLine(branch))
            gtk_widget_set_hexpand(label, 1)
            let row = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [check, label])
            gtk_list_box_append(box, row)
            if let listRow = gtk_widget_get_parent(row) {
                // The current branch is shown, checked, and not offered.
                gtk_widget_set_sensitive(listRow, branch == current ? 0 : 1)
                Widgets.setAccessibleLabel(listRow, UntrustedText.singleLine(branch))
            }
        }
        gtk_widget_set_visible(list, shown.isEmpty ? 0 : 1)
    }

    private func choose(_ branch: String) {
        gtk_popover_popdown(terminal_gtk_popover(popover))
        onSwitch?(branch)
    }
}
