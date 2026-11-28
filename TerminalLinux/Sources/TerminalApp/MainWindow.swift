//
//  MainWindow.swift
//  TerminalLinux
//
//  The composition of terminal/ContentView.swift at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellBrowser
import ShellInterfaces
import ShellLayout
import ShellPanels
import ShellSidebar
import WorkspaceModel

/// One of the app's windows, the macOS `ContentView`:
///
///     ┌──────────────────────────────────────────────────────────┐
///     │ [≡ sidebar]  tab · tab · tab  [+]                [▥] [⋮] │  AdwHeaderBar
///     ├────────────┬─────────────────────────────────────┬───────┤
///     │ projects   │ the selected tab's panes             │ right │  AdwToastOverlay
///     │            │                                      │ panel │   └ AdwFlap
///     │ [+]    [⚙] │                                      │       │
///     └────────────┴─────────────────────────────────────┴───────┘
///
/// libadwaita 1.1 has no split view, so the sidebar is an `AdwFlap` that
/// never folds, revealed while `workspace.isLeftSidebarVisible` — set from
/// either side: the header's toggle and Ctrl+Shift+B change the model, and
/// the model moves the flap. A strip at the sidebar's edge resizes it within
/// macOS's 160–400 limits.
///
/// The pieces it places are the shell's own (`ProjectSidebarView`,
/// `ProjectTabsView` with each tab's `PaneLayoutView`); the empty states —
/// no project, a project with no session — are the tabs view's. The header's
/// new-session button is the tab strip's end action. The primary menu is
/// built from the command table (`AppCommands.primaryMenu`), and is not the
/// window's *primary* menu in GTK's sense: that would take F10, which htop
/// and mc need.
///
/// The right panel is the `PanelHost` — Files, Git and Compare, which the
/// shell registers — in the slot beside the panes; it hides itself, taking
/// no width, while `workspace.isRightPanelVisible` is false, and the
/// header's [▥] toggles it.
///
/// Under the panes, and not under the right panel, is the repository
/// toolbar's slot (`toolbarSlot`); the toolbar is the shell's to place, and
/// takes no height while the Toolbar setting or the pane hides it.
///
/// The window opens at the size, maximized state and sidebar widths it is
/// given (`WindowState`), and `currentState()` reads them back, which the
/// shell saves for every window together.
///
/// Ownership: the window's `AppWindow` owns this controller; GTK owns the
/// window, and the window its views. Closing the window asks the shell
/// (`onCloseRequest`) rather than closing it, so terminals end and the
/// layout is saved in the shell's order — quitting when it is the last.
///
/// Threading: main actor.
package final class MainWindow {
    package let window: UnsafeMutablePointer<GtkWindow>
    package let workspace: Workspace
    let paths: AppPaths
    package let sidebar: ProjectSidebarView
    package let tabs: ProjectTabsView
    let header: UnsafeMutablePointer<GtkWidget>
    package let flapWidget: UnsafeMutablePointer<GtkWidget>
    package let sidebarBox: UnsafeMutablePointer<GtkWidget>
    let sidebarHandle: UnsafeMutablePointer<GtkWidget>
    package let sidebarToggle: UnsafeMutablePointer<GtkWidget>
    package let menuButton: UnsafeMutablePointer<GtkWidget>
    /// The debug FPS readout before the sidebar toggle, hidden unless the
    /// palette shows it.
    package let fpsBadge: FPSBadge
    /// Holds the right panel's host. Always visible: the host shows and
    /// hides itself with the model.
    let rightPanelSlot: UnsafeMutablePointer<GtkWidget>
    /// The right sidebar's frame; the shell registers the panels in it.
    package let panelHost: PanelHost
    let rightPanelToggle: UnsafeMutablePointer<GtkWidget>
    /// Holds the repository toolbar under the panes; the shell puts it
    /// there (AppShell+Toolbar.swift). Always visible: the bar shows and
    /// hides itself, taking no height while hidden.
    let toolbarSlot: UnsafeMutablePointer<GtkWidget>
    private let toastOverlay: OpaquePointer
    private let flap: OpaquePointer

    /// Whether the last click landed in the shell's own interface — the
    /// sidebar, the tab strip, a pane header — rather than in a terminal:
    /// where a zoom keystroke goes, as macOS's `PointerRegionTracker` decides.
    package private(set) var lastClickWasInInterface = false
    private(set) var state: WindowState
    package private(set) var isDestroyed = false
    /// The close button, Alt+F4 or the window manager asked to close.
    var onCloseRequest: (@MainActor () -> Void)?

    private var dragStartWidth = 0
    /// Holds the sidebar at exactly its width: as a minimum alone, a long
    /// project name or the empty list's message would widen it.
    private let sidebarLayout = FixedWidthLayout()

    package var widget: UnsafeMutablePointer<GtkWidget> { terminal_gtk_widget(window) }

    /// - Parameters:
    ///   - state: what the window opens with; nil reads the first saved
    ///     window's.
    ///   - agentStatus: where the sidebar, the tabs and the panes read the
    ///     agents: the window's own, whose roster is this window's agents.
    package init(
        application: UnsafeMutablePointer<GtkApplication>, workspace: Workspace, paths: AppPaths, settings: AppSettings,
        state: WindowState? = nil, agentStatus: AgentStatusSource = AgentStatusSource()
    ) {
        self.workspace = workspace
        self.paths = paths
        self.state = state ?? WindowState.load(from: paths)
        let state = self.state

        let windowWidget = adw_application_window_new(application)!
        window = terminal_gtk_window(windowWidget)!
        // A window group of its own, so a prompt over this window blocks
        // only this window, as a macOS sheet does. GTK holds a modal
        // window's input grab in its window group, which is by default one
        // for every window of the process: a Save prompt over one window
        // would leave the others taking no key or click. A window made
        // transient for this one — a prompt, the palette, Settings — joins
        // this group (`gtk_window_set_transient_for`), and a popover grabs
        // in its window's. The group lives as long as a window is in it.
        let group = gtk_window_group_new()!
        gtk_window_group_add_window(group, window)
        g_object_unref(UnsafeMutableRawPointer(group))
        gtk_window_set_title(window, AppText.appName)
        // Clamping, never trapping: `load` has range-checked the numbers,
        // and a launch must not depend on that staying true.
        gtk_window_set_default_size(window, Int32(clamping: state.width), Int32(clamping: state.height))
        if state.isMaximized { gtk_window_maximize(window) }

        sidebar = ProjectSidebarView(workspace: workspace, agentStatus: agentStatus)
        panelHost = PanelHost(workspace: workspace)
        panelHost.width = state.rightPanelWidth
        rightPanelToggle = panelHost.makeToggleButton()
        tabs = ProjectTabsView(workspace: workspace, agentStatus: agentStatus) { [workspace] tab, project in
            PaneLayoutView(tab: tab, project: project, workspace: workspace, agentStatus: agentStatus)
        }

        // The header: the sidebar toggle, the tab strip (its end action is
        // New Session), and the menu — all in the title slot, between the
        // window's own controls. As the title alone the strip would be
        // centred, leaving a gap the width of the controls at its start.
        header = adw_header_bar_new()!
        let headerBar = terminal_gtk_adw_header_bar(header)!
        adw_header_bar_set_show_start_title_buttons(headerBar, 0)
        adw_header_bar_set_show_end_title_buttons(headerBar, 0)
        sidebarToggle = gtk_toggle_button_new()!
        Widgets.setProperty(sidebarToggle, "icon-name", "sidebar-show-symbolic")
        Widgets.setAccessibleLabel(sidebarToggle, AppText.toggleLeftSidebar)
        gtk_widget_set_tooltip_text(sidebarToggle, Self.tooltip(AppText.toggleLeftSidebar, .toggleLeftSidebar))
        // A click must not leave focus on the button: the terminal keeps it.
        gtk_widget_set_focus_on_click(sidebarToggle, 0)
        // libadwaita's style for a tab bar inside another bar: no backdrop
        // of its own over the header's.
        gtk_widget_add_css_class(tabs.tabBar, "inline")

        menuButton = gtk_menu_button_new()!
        AppCommands.installPrimaryMenu(on: menuButton, workspace: workspace)
        gtk_menu_button_set_icon_name(terminal_gtk_menu_button(menuButton), "open-menu-symbolic")
        Widgets.setAccessibleLabel(menuButton, AppText.mainMenu)
        gtk_widget_set_tooltip_text(menuButton, AppText.mainMenu)
        gtk_widget_set_focus_on_click(menuButton, 0)
        fpsBadge = FPSBadge(workspace: workspace, window: window)
        let titleRow = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [
            gtk_window_controls_new(GTK_PACK_START)!, fpsBadge.widget, sidebarToggle, tabs.tabBar, rightPanelToggle,
            menuButton,
            gtk_window_controls_new(GTK_PACK_END)!,
        ])
        gtk_widget_set_hexpand(titleRow, 1)
        adw_header_bar_set_title_widget(headerBar, titleRow)

        // The sidebar and its resize strip, as the flap.
        sidebarHandle = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: [AppStyle.sidebarHandle])
        gtk_widget_set_cursor_from_name(sidebarHandle, "col-resize")
        sidebarLayout.width = Int32(clamping: state.sidebarWidth)
        let sidebarSlot = Container.make(layout: sidebarLayout)
        Container.append(sidebar.widget, to: sidebarSlot)
        sidebarBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [sidebarSlot, sidebarHandle])

        // The panes, and the right panel's slot beside them.
        rightPanelSlot = Widgets.box(GTK_ORIENTATION_VERTICAL, [panelHost.widget], classes: [AppStyle.rightPanel])
        gtk_widget_set_vexpand(panelHost.widget, 1)
        // The repository toolbar's slot under the panes and beside the
        // right panel, where macOS's `BottomToolbarView` sits.
        toolbarSlot = Widgets.box(GTK_ORIENTATION_VERTICAL)
        gtk_widget_set_vexpand(tabs.widget, 1)
        let paneColumn = Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.widget, toolbarSlot])
        let content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [paneColumn, rightPanelSlot])
        gtk_widget_set_hexpand(paneColumn, 1)
        gtk_widget_set_hexpand(tabs.widget, 1)

        flapWidget = adw_flap_new()!
        flap = terminal_gtk_adw_flap(flapWidget)!
        adw_flap_set_fold_policy(flap, ADW_FLAP_FOLD_POLICY_NEVER)
        adw_flap_set_swipe_to_open(flap, 0)
        adw_flap_set_swipe_to_close(flap, 0)
        adw_flap_set_flap(flap, sidebarBox)
        adw_flap_set_content(flap, content)
        adw_flap_set_reveal_flap(flap, workspace.isLeftSidebarVisible ? 1 : 0)

        let overlayWidget = adw_toast_overlay_new()!
        toastOverlay = terminal_gtk_adw_toast_overlay(overlayWidget)!
        adw_toast_overlay_set_child(toastOverlay, flapWidget)
        gtk_widget_set_vexpand(overlayWidget, 1)

        let root = Widgets.box(GTK_ORIENTATION_VERTICAL, [header, overlayWidget])
        adw_application_window_set_content(terminal_gtk_adw_application_window(windowWidget), root)

        connectSignals()
    }

    /// "Toggle Left Sidebar (Shift+Ctrl+B)", as the macOS tooltip reads.
    private static func tooltip(_ title: String, _ command: CommandID) -> String {
        guard let accel = Command.named(command)?.accelerators.first,
              let key = ActionTable.label(forAccel: accel) else { return title }
        return "\(title) (\(key))"
    }

    private func connectSignals() {
        // The sidebar follows the model, and the model the flap and toggle.
        workspace.$isLeftSidebarVisible.bind(owner: widget) { [weak self] visible in
            guard let self else { return }
            if (adw_flap_get_reveal_flap(flap) != 0) != visible { adw_flap_set_reveal_flap(flap, visible ? 1 : 0) }
            let toggle = terminal_gtk_toggle_button(sidebarToggle)
            if (gtk_toggle_button_get_active(toggle) != 0) != visible { gtk_toggle_button_set_active(toggle, visible ? 1 : 0) }
        }
        GObjectSignal.onNotify(flapWidget, property: "reveal-flap") { [weak self] in
            guard let self else { return }
            let revealed = adw_flap_get_reveal_flap(flap) != 0
            if workspace.isLeftSidebarVisible != revealed { workspace.isLeftSidebarVisible = revealed }
        }
        GObjectSignal.connect(sidebarToggle, "toggled") { [weak self] in
            guard let self else { return }
            let active = gtk_toggle_button_get_active(terminal_gtk_toggle_button(sidebarToggle)) != 0
            if active != workspace.isLeftSidebarVisible {
                Command.named(.toggleLeftSidebar)?.run(in: workspace)
            }
        }

        // Dragging the strip resizes the sidebar.
        let drag = gtk_gesture_drag_new()!
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-begin") { [weak self] _, _ in
            guard let self else { return }
            dragStartWidth = state.sidebarWidth
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-update") { [weak self] dx, _ in
            self?.setSidebarWidth(self.map { $0.dragStartWidth + Int(dx.rounded()) } ?? 0)
        }
        gtk_widget_add_controller(sidebarHandle, terminal_gtk_event_controller(UnsafeMutableRawPointer(drag)))

        // Where clicks land, for zoom. Capture phase on the window, and never
        // claimed, so every widget below still gets its click.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), 0)
        gtk_event_controller_set_propagation_phase(
            terminal_gtk_event_controller(UnsafeMutableRawPointer(click)), GTK_PHASE_CAPTURE
        )
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, x, y in
            self?.noteClick(x: x, y: y)
        }
        gtk_widget_add_controller(widget, terminal_gtk_event_controller(UnsafeMutableRawPointer(click)))

        GObjectSignal.connectReturningBool(window, "close-request") { [weak self] in
            guard let self, !isDestroyed else { return false }
            // Kept open: the shell saves, ends the terminals, then destroys
            // the window itself.
            onCloseRequest?()
            return true
        }
        GObjectSignal.connect(window, "destroy") { [weak self] in self?.isDestroyed = true }
    }

    // MARK: - Showing

    func present() {
        guard !isDestroyed else { return }
        gtk_window_present(window)
    }

    package func destroy() {
        guard !isDestroyed else { return }
        isDestroyed = true
        gtk_window_destroy(window)
    }

    /// Told of each toast this shows, when set (`AppEffects.toastShown`).
    var toastObserver: (@MainActor (_ window: MainWindow, _ text: String) -> Void)?

    /// Shows `text` in a toast over the panes. `timeout` in seconds; 0 keeps
    /// it until dismissed.
    func showToast(_ text: String, timeout: UInt32 = 5) {
        toastObserver?(self, text)
        // A toast's title is Pango markup; the text may hold a path.
        let toast = adw_toast_new(Widgets.markupEscaped(text))
        adw_toast_set_timeout(toast, timeout)
        adw_toast_overlay_add_toast(toastOverlay, toast)
    }

    /// The window's title, which the desktop shows in its window switcher:
    /// the focused content's, as macOS's title follows the focused session,
    /// or the app's name when there is none.
    func updateTitle() {
        guard !isDestroyed else { return }
        // Shown, never raw: the window manager and the window switcher
        // draw it, and a program picks its terminal's title.
        let title = workspace.selectedProject?.focusedContent?.shownTitle ?? ""
        gtk_window_set_title(window, title.isEmpty ? AppText.appName : title)
    }

    package var title: String {
        gtk_window_get_title(window).map { String(cString: $0) } ?? ""
    }

    // MARK: - Sidebar width

    package var sidebarWidth: Int { state.sidebarWidth }

    package func setSidebarWidth(_ width: Int) {
        let clamped = min(max(width, WindowState.sidebarWidthRange.lowerBound), WindowState.sidebarWidthRange.upperBound)
        guard clamped != state.sidebarWidth else { return }
        state.sidebarWidth = clamped
        sidebarLayout.width = Int32(clamped)
        gtk_widget_queue_resize(sidebar.widget)
    }

    // MARK: - Remembering

    /// The size, maximized state and both sidebars' widths, to save. The
    /// size is the last one the user gave the window unmaximized: GTK 4.6
    /// copies each new surface size into `default-width` and
    /// `default-height` (`surface_size_changed` in gtkwindow.c), except while
    /// the window is maximized, tiled, fullscreen or minimized
    /// (`should_remember_size`), so the default size is what a resize left
    /// and what maximizing kept. Once destroyed, what it last read; before
    /// it is first shown, what it was given — a maximize asked for then is
    /// not the window's state until the desktop has done it, and a save
    /// that soon after launch must not forget it.
    func currentState() -> WindowState {
        guard !isDestroyed, gtk_widget_get_mapped(widget) != 0 else { return state }
        var width: Int32 = 0
        var height: Int32 = 0
        gtk_window_get_default_size(window, &width, &height)
        if WindowState.widthRange.contains(Int(width)) { state.width = Int(width) }
        if WindowState.heightRange.contains(Int(height)) { state.height = Int(height) }
        state.isMaximized = gtk_window_is_maximized(window) != 0
        state.rightPanelWidth = panelHost.width
        return state
    }

    /// Takes `state` instead of the one it was made with, before it is
    /// first shown: the first window is made before the session that says
    /// which saved window it restores is read.
    func apply(_ state: WindowState) {
        guard !isDestroyed, gtk_widget_get_mapped(widget) == 0 else { return }
        self.state = state
        gtk_window_set_default_size(window, Int32(clamping: state.width), Int32(clamping: state.height))
        if state.isMaximized { gtk_window_maximize(window) } else { gtk_window_unmaximize(window) }
        panelHost.width = state.rightPanelWidth
        sidebarLayout.width = Int32(clamping: state.sidebarWidth)
        gtk_widget_queue_resize(sidebar.widget)
    }

    // MARK: - Clicks

    private func noteClick(x: Double, y: Double) {
        guard let picked = gtk_widget_pick(widget, x, y, GTK_PICK_DEFAULT) else { return }
        var current: UnsafeMutablePointer<GtkWidget>? = picked
        while let candidate = current {
            // A terminal, or a browser pane — its page or its toolbar —
            // whose zoom is its page's (macOS's `ZoomCommand`).
            if terminal_object_is_a(UnsafeMutableRawPointer(candidate), gtk_gl_area_get_type()) != 0
                || gtk_widget_has_css_class(candidate, BrowserSurface.paneClass) != 0 {
                lastClickWasInInterface = false
                return
            }
            current = gtk_widget_get_parent(candidate)
        }
        lastClickWasInInterface = true
    }
}

/// Lays out its one child at exactly `width` — never wider, whatever the
/// child would like — and at whatever height it is given.
final class FixedWidthLayout: ContainerLayout {
    var width: Int32 = Int32(WindowState.defaultSidebarWidth)

    func measure(
        _ container: UnsafeMutablePointer<GtkWidget>, orientation: GtkOrientation, forSize: Int32
    ) -> (minimum: Int32, natural: Int32) {
        if orientation == GTK_ORIENTATION_HORIZONTAL { return (width, width) }
        var result: (minimum: Int32, natural: Int32) = (0, 0)
        for child in Container.children(of: container) where gtk_widget_should_layout(child) != 0 {
            var minimum: Int32 = 0
            var natural: Int32 = 0
            gtk_widget_measure(child, orientation, width, &minimum, &natural, nil, nil)
            result = (max(result.minimum, minimum), max(result.natural, natural))
        }
        return result
    }

    func allocate(_ container: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32, baseline: Int32) {
        for child in Container.children(of: container) where gtk_widget_should_layout(child) != 0 {
            var frame = GtkAllocation(x: 0, y: 0, width: width, height: height)
            gtk_widget_size_allocate(child, &frame, baseline)
        }
    }
}
