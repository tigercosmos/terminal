//
//  RepositoryToolbar.swift
//  TerminalLinux
//
//  Ported from terminal/ContentView.swift (`BottomToolbarView`,
//  `ToolbarContextMenuMonitor`, and the condition in `ContentView.body` that
//  places it) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// The slim bar under the panes: the repository the focused pane is in —
/// its branch, which opens a searchable switcher, and its added and removed
/// line counts or "Clean", which open the Git panel.
///
/// What it shows comes from a TerminalCore `GitStatusModel` it is handed and
/// only reads; where that model looks — the focused pane's directory, or the
/// host a pane has ssh'd into — is decided outside this piece, by whoever
/// drives the model (in the app, the panel host through the Git panel, so
/// the bar and the panel are one set of Git reads). Everything else it
/// needs from the app comes as plain values and callbacks: whether a project
/// is open (`hasProject`), the setting (`visibility`), and what opening the
/// Git panel, hiding the bar and giving the keyboard back to the pane mean.
///
/// macOS's behaviour, where Linux has it:
/// - **When it shows**: `ToolbarRules.isShown` — a project is open and the
///   setting is Always Show, or Auto with the pane in a repository. Hidden,
///   it takes no height.
/// - **Branch**: the name (or "detached HEAD"), middle-truncated, with the
///   switcher (`ToolbarBranchSwitcher`) under it; disabled while an
///   operation runs. A switch is `GitStatusModel.switchBranch` — the Git
///   panel's own operation, `git switch --end-of-options <name>` — and the
///   model refreshes after it.
/// - **Changes**: "Clean" with a green dot, or `+added −removed`; it and
///   "No Git Repository" (Always Show, outside a repository) toggle the Git
///   panel.
/// - **Context menu**: a right-click anywhere on the bar, or Menu or
///   Shift+F10 on one of its buttons, offers Hide (`onHide`).
///
/// New on Linux:
/// - A switch that fails says so in the bar — Git's own message behind a
///   warning button, with Dismiss — since the Git panel that shows it on
///   macOS may be closed. Dismissing clears it from the panel too: it is the
///   model's operation.
/// - Another machine's repository is read-only, as in the Git panel: the
///   switcher lists its branches and says why none can be chosen, rather
///   than failing after the choice.
/// - Focus: the bar never takes the keyboard from a terminal when clicked —
///   its buttons do not take focus on click and its empty space cannot — and
///   once the switcher or the menu closes, the keyboard goes back to the
///   pane (`returnFocus`).
///
/// Branch names and Git's messages are untrusted text: one line, controls
/// made visible (TerminalCore's `UntrustedText`), never markup.
///
/// Ownership: `widget` owns the toolbar (`Ownership.attach`, as `ShellView`
/// asks); the toolbar holds the model strongly and its widgets as plain
/// pointers, and every closure captures it weakly.
///
/// Threading: main actor.
public final class RepositoryToolbar: ShellView {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let model: GitStatusModel

    /// The Toolbar setting. The app keeps it current.
    public var visibility: ToolbarVisibility = AppSettings.defaultToolbarVisibility {
        didSet { if visibility != oldValue { render() } }
    }

    /// Whether a project is open. macOS shows the bar only beside one.
    public var hasProject = false {
        didSet { if hasProject != oldValue { render() } }
    }

    /// Opens or closes the Git panel: the changes button and "No Git
    /// Repository".
    public var onToggleGitPanel: (@MainActor () -> Void)?
    /// The context menu's Hide: the app sets the setting to Hide.
    public var onHide: (@MainActor () -> Void)?
    /// Gives the keyboard back to the pane the bar describes, once the
    /// switcher or the menu has closed.
    public var returnFocus: (@MainActor () -> Void)?

    /// Whether the bar is on screen now.
    public var isShown: Bool {
        ToolbarRules.isShown(visibility: visibility, hasProject: hasProject, isRepository: model.isRepo)
    }

    // MARK: Views

    let switcher = ToolbarBranchSwitcher()
    let branchButton: UnsafeMutablePointer<GtkWidget>
    let branchLabel: UnsafeMutablePointer<GtkWidget>
    private let branchIconStack: UnsafeMutablePointer<GtkWidget>
    private let branchSpinner: UnsafeMutablePointer<GtkWidget>
    let changesButton: UnsafeMutablePointer<GtkWidget>
    let cleanDot: UnsafeMutablePointer<GtkWidget>
    let cleanLabel: UnsafeMutablePointer<GtkWidget>
    let addedLabel: UnsafeMutablePointer<GtkWidget>
    let removedLabel: UnsafeMutablePointer<GtkWidget>
    let noRepositoryButton: UnsafeMutablePointer<GtkWidget>
    let failureButton: UnsafeMutablePointer<GtkWidget>
    let failureLabel: UnsafeMutablePointer<GtkWidget>
    let failureTitle: UnsafeMutablePointer<GtkWidget>
    let failureOutput: UnsafeMutablePointer<GtkWidget>
    let dismissButton: UnsafeMutablePointer<GtkWidget>
    let failurePopover: UnsafeMutablePointer<GtkWidget>
    private(set) var actions: ActionTable!

    // MARK: State

    /// The failed switch the bar is showing, by the model's operation ID;
    /// shown only while that is still the model's operation.
    private(set) var failedOperationID: UUID?
    /// Set from a switch the bar started until it finishes: its button spins.
    private(set) var isSwitching = false
    /// The repository the switcher's list was opened for
    /// (`GitStatusModel.repositoryIdentity`): a choice made from it is
    /// refused once the model has moved to another, as the Git panel's
    /// branch creation is.
    private(set) var switcherRepository: String?
    /// The last menu the bar opened, while it is open.
    private(set) var menu: UnsafeMutablePointer<GtkWidget>?
    private(set) var isClosed = false

    public init(model: GitStatusModel) {
        self.model = model
        ToolbarStyle.sheet.installOnce()

        let branchIcon = gtk_image_new_from_icon_name("emblem-shared-symbolic")!
        Widgets.addClasses(branchIcon, [ToolbarStyle.branchIcon])
        branchSpinner = gtk_spinner_new()!
        branchIconStack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(branchIconStack), branchIcon, "icon")
        gtk_stack_add_named(terminal_gtk_stack(branchIconStack), branchSpinner, "spinner")
        gtk_widget_set_valign(branchIconStack, GTK_ALIGN_CENTER)
        branchLabel = Widgets.label("")
        gtk_label_set_ellipsize(terminal_gtk_label(branchLabel), PANGO_ELLIPSIZE_MIDDLE)
        branchButton = gtk_menu_button_new()!
        let menuButton = terminal_gtk_menu_button(branchButton)
        gtk_menu_button_set_child(menuButton, Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [branchIconStack, branchLabel]))
        gtk_menu_button_set_has_frame(menuButton, 0)
        gtk_menu_button_set_popover(menuButton, switcher.popover)
        // The bar is at the window's foot: a menu button opens its popover
        // by its direction, downwards unless told, which would be off the
        // window. macOS's `preferredEdge: .maxY` opens it upwards.
        gtk_menu_button_set_direction(menuButton, GTK_ARROW_UP)
        gtk_widget_set_tooltip_text(branchButton, ToolbarText.switchBranch)

        cleanDot = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [ToolbarStyle.cleanDot])
        gtk_widget_set_valign(cleanDot, GTK_ALIGN_CENTER)
        cleanLabel = Widgets.label(ToolbarText.clean)
        addedLabel = Widgets.label("", classes: [ToolbarStyle.added, CSSClass.numeric])
        removedLabel = Widgets.label("", classes: [ToolbarStyle.removed, CSSClass.numeric])
        changesButton = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(changesButton), Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 8, [cleanDot, cleanLabel, addedLabel, removedLabel]
        ))
        gtk_widget_set_tooltip_text(changesButton, ToolbarText.openChanges)
        Widgets.setAccessibleLabel(changesButton, ToolbarText.openChanges)

        let noRepositoryIcon = gtk_image_new_from_icon_name("emblem-shared-symbolic")!
        Widgets.addClasses(noRepositoryIcon, [CSSClass.dimLabel])
        noRepositoryButton = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(noRepositoryButton), Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 6, [noRepositoryIcon, Widgets.label(ToolbarText.noRepository)]
        ))

        // A failed switch: a warning button holding Git's message.
        failureLabel = Widgets.label("")
        gtk_label_set_max_width_chars(terminal_gtk_label(failureLabel), 40)
        failureTitle = Widgets.label("", classes: [CSSClass.heading])
        failureOutput = Widgets.label("", classes: [ToolbarStyle.output], wraps: true)
        gtk_label_set_selectable(terminal_gtk_label(failureOutput), 1)
        Widgets.setAccessibleLabel(failureOutput, ToolbarText.gitOutput)
        let outputScroll = Widgets.scrolled(failureOutput)
        gtk_scrolled_window_set_propagate_natural_height(terminal_gtk_scrolled_window(outputScroll), 1)
        gtk_scrolled_window_set_max_content_height(terminal_gtk_scrolled_window(outputScroll), 200)
        dismissButton = gtk_button_new_with_label(ToolbarText.dismiss)!
        gtk_widget_set_halign(dismissButton, GTK_ALIGN_END)
        let failureContent = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 8, [failureTitle, outputScroll, dismissButton])
        gtk_widget_set_size_request(failureContent, 320, -1)
        gtk_widget_set_margin_start(failureContent, 6)
        gtk_widget_set_margin_end(failureContent, 6)
        gtk_widget_set_margin_top(failureContent, 6)
        gtk_widget_set_margin_bottom(failureContent, 6)
        failurePopover = gtk_popover_new()!
        gtk_popover_set_child(terminal_gtk_popover(failurePopover), failureContent)
        failureButton = gtk_menu_button_new()!
        let failureIcon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        gtk_menu_button_set_child(terminal_gtk_menu_button(failureButton), Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 6, [failureIcon, failureLabel]
        ))
        gtk_menu_button_set_has_frame(terminal_gtk_menu_button(failureButton), 0)
        gtk_menu_button_set_popover(terminal_gtk_menu_button(failureButton), failurePopover)
        gtk_menu_button_set_direction(terminal_gtk_menu_button(failureButton), GTK_ARROW_UP)
        Widgets.addClasses(failureButton, [ToolbarStyle.failure])

        for button in [branchButton, changesButton, noRepositoryButton, failureButton] {
            Widgets.addClasses(button, [CSSClass.flat, ToolbarStyle.item])
            gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
            // A click must not leave the keyboard on the bar: the terminal
            // keeps it, as macOS's buttons never take first responder.
            gtk_widget_set_focus_on_click(button, 0)
        }
        // A menu button's own toggle is what is clicked.
        for button in [branchButton, failureButton] {
            if let toggle = gtk_widget_get_first_child(button) { gtk_widget_set_focus_on_click(toggle, 0) }
        }

        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 9, [
            branchButton, changesButton, noRepositoryButton, failureButton,
        ], classes: [ToolbarStyle.bar])
        Widgets.setAccessibleLabel(widget, ToolbarText.toolbar)
        gtk_widget_set_visible(widget, 0)

        Ownership.attach(self, to: widget)
        installActions()
        connectSignals()
        model.observe(owner: widget) { [weak self] in self?.render() }
        GObjectSignal.connect(widget, "destroy") { [weak self] in self?.isClosed = true }
    }

    private func installActions() {
        actions = ActionTable.installLocal([
            ActionCommand(name: "hide", isEnabled: { true }, run: { [weak self] in self?.onHide?() }),
        ], on: widget, prefix: "toolbar")
    }

    private func connectSignals() {
        switcher.onOpen = { [weak self] in self?.openSwitcher() }
        switcher.onSwitch = { [weak self] branch in self?.switchBranch(to: branch) }
        GObjectSignal.connect(switcher.popover, "closed") { [weak self] in self?.scheduleReturnFocus() }
        GObjectSignal.connect(changesButton, "clicked") { [weak self] in self?.onToggleGitPanel?() }
        GObjectSignal.connect(noRepositoryButton, "clicked") { [weak self] in self?.onToggleGitPanel?() }
        GObjectSignal.connect(dismissButton, "clicked") { [weak self] in self?.dismissFailure() }
        GObjectSignal.connect(failurePopover, "closed") { [weak self] in self?.scheduleReturnFocus() }

        // A right-click anywhere on the bar, its buttons included, as
        // macOS's monitor takes every right-click inside the bar's bounds.
        // Capture phase, so the buttons never see it.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_SECONDARY))
        gtk_event_controller_set_propagation_phase(
            terminal_gtk_event_controller(UnsafeMutableRawPointer(click)), GTK_PHASE_CAPTURE
        )
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, x, y in
            guard let self else { return }
            gtk_gesture_set_state(terminal_gtk_gesture(UnsafeMutableRawPointer(click)), GTK_EVENT_SEQUENCE_CLAIMED)
            showMenu(at: (x, y))
        }
        gtk_widget_add_controller(widget, terminal_gtk_event_controller(UnsafeMutableRawPointer(click)))

        // The same menu from the keyboard, on whichever button has focus.
        let keys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, state in
            guard let self else { return false }
            let shift = state.rawValue & GDK_SHIFT_MASK.rawValue != 0
            guard Int32(keyval) == GDK_KEY_Menu || (Int32(keyval) == GDK_KEY_F10 && shift) else { return false }
            showMenu(at: menuPointForFocus())
            return true
        }
        gtk_widget_add_controller(widget, keys)
    }

    // MARK: - Rendering

    /// Pushes the model and the setting into the widgets. Runs once per
    /// main-loop turn after a burst of model changes (`observe`), and when
    /// the app changes an input.
    func render() {
        guard !isClosed else { return }
        let shown = isShown
        if (gtk_widget_get_visible(widget) != 0) != shown { gtk_widget_set_visible(widget, shown ? 1 : 0) }
        guard shown else {
            // Whatever was open describes a repository the bar no longer shows.
            popdownAll()
            return
        }

        let isRepo = model.isRepo
        gtk_widget_set_visible(branchButton, isRepo ? 1 : 0)
        gtk_widget_set_visible(changesButton, isRepo ? 1 : 0)
        gtk_widget_set_visible(noRepositoryButton, isRepo ? 0 : 1)
        if !isRepo { popdown(switcher.popover) }

        let branch = model.branch.map(UntrustedText.singleLine)
        gtk_label_set_text(terminal_gtk_label(branchLabel), branch ?? ToolbarText.detachedHEAD)
        Widgets.setAccessibleLabel(branchButton, ToolbarText.currentBranch(branch))
        gtk_widget_set_sensitive(branchButton, model.isBusy ? 0 : 1)
        let spinning = isSwitching && model.isBusy
        gtk_stack_set_visible_child_name(terminal_gtk_stack(branchIconStack), spinning ? "spinner" : "icon")
        spinning ? gtk_spinner_start(terminal_gtk_spinner(branchSpinner)) : gtk_spinner_stop(terminal_gtk_spinner(branchSpinner))

        let summary = ChangesSummary(
            totalChangeCount: model.totalChangeCount, lineAdditions: model.lineAdditions, lineDeletions: model.lineDeletions
        )
        switch summary {
        case .clean:
            setVisible([cleanDot, cleanLabel], true)
            setVisible([addedLabel, removedLabel], false)
            Widgets.setAccessibleDescription(changesButton, ToolbarText.clean)
        case let .lines(added, removed):
            setVisible([cleanDot, cleanLabel], false)
            setVisible([addedLabel, removedLabel], true)
            gtk_label_set_text(terminal_gtk_label(addedLabel), "+\(added)")
            gtk_label_set_text(terminal_gtk_label(removedLabel), "−\(removed)")
            Widgets.setAccessibleDescription(changesButton, ToolbarText.lineCounts(added: added, removed: removed))
        }

        renderFailure()
        if gtk_widget_get_visible(switcher.popover) != 0 {
            // The list is the repository's it was opened for: once the pane
            // is in another, it closes, as a choice from it would be refused
            // (`switchBranch`).
            if switcherRepository == model.repositoryIdentity {
                loadSwitcher()
            } else {
                switcher.close()
            }
        }
    }

    private func renderFailure() {
        guard let operation = model.operation, operation.id == failedOperationID,
              case .failed = operation.state else {
            failedOperationID = nil
            gtk_widget_set_visible(failureButton, 0)
            popdown(failurePopover)
            return
        }
        let title = UntrustedText.singleLine(operation.statusLabel)
        gtk_label_set_text(terminal_gtk_label(failureLabel), title)
        gtk_label_set_text(terminal_gtk_label(failureTitle), title)
        gtk_label_set_text(terminal_gtk_label(failureOutput), UntrustedText.multiLine(operation.output))
        Widgets.setAccessibleLabel(failureButton, title)
        gtk_widget_set_visible(failureButton, 1)
    }

    private func setVisible(_ widgets: [UnsafeMutablePointer<GtkWidget>], _ visible: Bool) {
        for widget in widgets where (gtk_widget_get_visible(widget) != 0) != visible {
            gtk_widget_set_visible(widget, visible ? 1 : 0)
        }
    }

    /// The switcher is opening: its list is the repository's the model is
    /// in now, and a choice from it stays there (`switchBranch`).
    func openSwitcher() {
        switcherRepository = model.repositoryIdentity
        loadSwitcher()
    }

    func loadSwitcher() {
        switcher.load(
            branches: model.branches, current: model.branch, defaultBranch: model.defaultBranch,
            canSwitch: ToolbarRules.canSwitch(isEditable: model.isEditable, isBusy: model.isBusy),
            readOnlyHost: model.isEditable ? nil : (model.remoteHost ?? "")
        )
    }

    // MARK: - Acting

    /// Switches to `branch` through the model, as the Git panel's branch
    /// menu does; a failure stays in the bar until dismissed or replaced.
    ///
    /// Only in the repository the list was opened for: the pane may have
    /// moved to another repository while it was open, and one with a branch
    /// of the same name — `main`, `develop` — would otherwise be switched
    /// instead, with no list rebuilt to say so.
    func switchBranch(to branch: String) {
        guard !isClosed, ToolbarRules.canSwitch(isEditable: model.isEditable, isBusy: model.isBusy),
              branch != model.branch, switcherRepository == model.repositoryIdentity else { return }
        isSwitching = true
        failedOperationID = nil
        model.switchBranch(to: branch) { [weak self] success in
            guard let self else { return }
            isSwitching = false
            if !success, let operation = model.operation, case .failed = operation.state {
                failedOperationID = operation.id
            }
            render()
        }
        render()
    }

    func dismissFailure() {
        popdown(failurePopover)
        failedOperationID = nil
        model.dismissOperation()
        render()
    }

    /// The context menu at `point` in the bar's coordinates.
    func showMenu(at point: (x: Double, y: Double)) {
        guard !isClosed, gtk_widget_get_mapped(widget) != 0 else { return }
        let items = Menus.make([.action(ToolbarText.hide, "toolbar.hide")])
        let popover = Menus.popover(items, at: point, in: widget)
        g_object_unref(UnsafeMutableRawPointer(items))
        // The bar is at the window's foot: the menu opens upwards from the
        // pointer, as macOS places it.
        gtk_popover_set_position(terminal_gtk_popover(popover), GTK_POS_TOP)
        menu = popover
        GObjectSignal.connect(popover, "closed") { [weak self] in
            guard let self else { return }
            if menu == popover { menu = nil }
            scheduleReturnFocus()
        }
    }

    /// Under the focused button, or the bar's middle.
    private func menuPointForFocus() -> (x: Double, y: Double) {
        let fallback = (Double(gtk_widget_get_width(widget)) / 2, Double(gtk_widget_get_height(widget)) / 2)
        guard let root = gtk_widget_get_root(widget), let focus = gtk_root_get_focus(root),
              gtk_widget_is_ancestor(focus, widget) != 0 else { return fallback }
        var x = 0.0
        var y = 0.0
        guard gtk_widget_translate_coordinates(
            focus, widget, Double(gtk_widget_get_width(focus)) / 2, Double(gtk_widget_get_height(focus)) / 2, &x, &y
        ) != 0 else { return fallback }
        return (x, y)
    }

    // MARK: - Focus

    /// On the next turn, after the popover has gone and a switch's own
    /// changes have landed.
    private func scheduleReturnFocus() {
        GLibTimeout.once(after: 0) { [weak self] in
            guard let self, !isClosed, !isAnyPopoverOpen else { return }
            returnFocus?()
        }
    }

    private var isAnyPopoverOpen: Bool {
        return [switcher.popover, failurePopover, menu].contains { popover in
            popover.map { gtk_widget_get_visible($0) != 0 } ?? false
        }
    }

    private func popdown(_ popover: UnsafeMutablePointer<GtkWidget>) {
        if gtk_widget_get_visible(popover) != 0 { gtk_popover_popdown(terminal_gtk_popover(popover)) }
    }

    private func popdownAll() {
        popdown(switcher.popover)
        popdown(failurePopover)
        if let menu { popdown(menu) }
    }
}
