//
//  PanelHost.swift
//  TerminalLinux
//
//  Ported from terminal/RightSidebarView.swift (`RightSidebarView`: the tab
//  bar, the width, `syncModels` and its triggers) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// The right sidebar: a switcher along the top, the selected panel under it,
/// and a strip at its leading edge that resizes it. The panels themselves
/// are other modules' (`Panel`); this is the frame they plug into, and what
/// decides where they look.
///
/// Port of the macOS `RightSidebarView`'s frame. What it does, and where:
/// - **Which panel** follows `workspace.rightPanel` and drives it: a click
///   in the switcher selects, and so does anything that sets the model (the
///   toggle commands, a restored session). A panel the model names but no
///   module registered shows an empty state instead.
/// - **Shown or not** follows `workspace.isRightPanelVisible`: the whole
///   host hides, taking no width. `makeToggleButton()` is a header button
///   bound to it both ways.
/// - **Width** is macOS's 180–500, default 240, dragged with the strip or
///   moved with Left/Right while the strip has focus. `width` is for the
///   app's window state, which remembers it across runs.
/// - **Following** the focused terminal: see `sync(force:)`. The panel
///   commands (`toggle-files` …) are enabled for a panel only once it is
///   registered, since registering lists it in `workspace.availablePanels`.
///
/// Ownership: `widget` owns this host (attached at init, as `ShellView`
/// asks). The host holds the workspace, its `services` and every registered
/// panel strongly — the panels' widgets are in its stack — and its own
/// widgets weakly. Closures capture it weakly. `close()` at quit, or the
/// widget's destruction, tells every panel the workspace is closing.
///
/// Threading: main actor.
public final class PanelHost: ShellView {
    /// macOS's `SidebarResizeHandle(range: 180...500, defaultWidth: 240)`.
    public static let widthRange = 180...500
    public static let defaultWidth = 240
    /// How often a shown panel is re-synced while the window is focused,
    /// in milliseconds: macOS's two-second `pollsSelectedPanel` loop.
    public static let pollInterval: UInt32 = 2000
    /// One Left or Right on the focused resize strip.
    static let keyboardWidthStep = 16

    public let widget: UnsafeMutablePointer<GtkWidget>
    public let workspace: Workspace
    /// What the panels ask of the app; hand it to each panel you register.
    public let services: PanelServices

    /// Where the panels follow a terminal that has ssh'd elsewhere: the
    /// remote root for `session` on `destination`, or nil to stay on this
    /// machine. The app sets it to `TerminalSession.remoteRoot(on:)`, which
    /// asks the host and caches the answer for two seconds, as macOS's does:
    /// the host calls this on every sync. Unset, the panels stay local.
    /// Never consulted while the project is pinned.
    ///
    /// `destination` is the session's `remoteDestination` — the terminal's
    /// own ssh process, never anything it printed.
    public var resolveRemoteRoot: (@MainActor (_ session: TerminalSession, _ destination: RemoteShellDestination) -> RemoteRoot?)? {
        didSet { sync(force: true) }
    }

    /// Where the panels look now; nil with no project or no terminal.
    /// Current while any panel follows (one is shown, or one follows while
    /// hidden); otherwise it is the last one resolved.
    public private(set) var location: PanelLocation?

    /// The sidebar's width in pixels, within `widthRange`. Setting it clamps.
    public var width: Int {
        get { Int(widthLayout.width) }
        set {
            let clamped = min(max(newValue, Self.widthRange.lowerBound), Self.widthRange.upperBound)
            guard clamped != Int(widthLayout.width) else { return }
            widthLayout.width = Int32(clamped)
            gtk_widget_queue_resize(panelArea)
        }
    }

    let handle: UnsafeMutablePointer<GtkWidget>
    let switcher: UnsafeMutablePointer<GtkWidget>
    let stack: UnsafeMutablePointer<GtkWidget>
    let emptyPage: UnsafeMutablePointer<GtkWidget>
    private let panelArea: UnsafeMutablePointer<GtkWidget>
    private let widthLayout = FixedWidthLayout(width: Int32(PanelHost.defaultWidth))

    private(set) var panels: [RightPanel: any Panel] = [:]
    private(set) var buttons: [RightPanel: UnsafeMutablePointer<GtkWidget>] = [:]
    /// The panel on screen, if any.
    private(set) var activeKind: RightPanel?
    /// The last location each panel was given; a key missing means never.
    private var delivered: [RightPanel: PanelLocation?] = [:]
    /// What the last resolution was computed from, so a model change that
    /// moved nothing — a title, a keystroke's prompt mark — reads no disk.
    private var lastKey: FollowKey?
    private var lastCompletions: [UUID: UInt64] = [:]
    private(set) var isWindowActive = false
    private var poll: GLibTimeout?
    private(set) var isClosed = false
    /// Set while the host pushes the model into its widgets, so the toggles
    /// that causes are not taken for the user's.
    private var isApplying = false
    private var dragStartWidth = 0
    private var dragStartX = 0.0
    private var root: UnsafeMutableRawPointer?
    private var rootActiveHandler: gulong = 0

    public init(workspace: Workspace) {
        self.workspace = workspace
        services = PanelServices(workspace: workspace)
        PanelStyle.sheet.installOnce()

        handle = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: [PanelStyle.handle])
        gtk_widget_set_cursor_from_name(handle, "col-resize")
        gtk_widget_set_focusable(handle, 1)
        Widgets.setAccessibleLabel(handle, PanelText.resizeRightSidebar)

        // Not homogeneous: each button expands from its own natural width, so
        // the extra room is shared out and "Compare" is not cut to the width
        // "Git" needs, as macOS's equal-flex buttons would be at 240.
        switcher = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, classes: [PanelStyle.switcher])
        Widgets.setAccessibleLabel(switcher, PanelText.panels)

        emptyPage = adw_status_page_new()!
        // `compact`: libadwaita's size for a status page in a sidebar.
        Widgets.addClasses(emptyPage, ["compact", PanelStyle.empty, CSSClass.dimLabel])
        stack = gtk_stack_new()!
        gtk_stack_set_transition_type(terminal_gtk_stack(stack), GTK_STACK_TRANSITION_TYPE_NONE)
        gtk_stack_add_named(terminal_gtk_stack(stack), emptyPage, Self.emptyPageName)
        gtk_widget_set_vexpand(stack, 1)
        gtk_widget_set_hexpand(stack, 1)

        let column = Widgets.box(GTK_ORIENTATION_VERTICAL, [switcher, stack])
        panelArea = Container.make(layout: widthLayout)
        Container.append(column, to: panelArea)

        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [handle, panelArea], classes: [CSSClass.sidebar, PanelStyle.host])
        // Whatever a panel's rows would like, the sidebar is as wide as the
        // user made it; set explicitly, expansion stops here.
        gtk_widget_set_hexpand(widget, 0)
        gtk_widget_set_visible(widget, workspace.isRightPanelVisible ? 1 : 0)

        services.host = self
        Ownership.attach(self, to: widget)
        connectSignals()
        workspace.observe(owner: widget) { [weak self] in self?.render() }
    }

    static let emptyPageName = "terminal-panel-empty"

    // MARK: - Panels

    /// Adds `panel`, listing its kind in `workspace.availablePanels` so its
    /// toggle command is enabled and the switcher shows it. A panel already
    /// registered for the same kind is replaced: it is deactivated and told
    /// the workspace is closing, and its page goes.
    public func register(_ panel: any Panel) {
        guard !isClosed else { return }
        let kind = panel.kind
        if let previous = panels[kind] {
            if activeKind == kind {
                activeKind = nil
                previous.setActive(false)
            }
            previous.workspaceWillClose()
            gtk_stack_remove(terminal_gtk_stack(stack), previous.widget)
            delivered[kind] = nil
        }
        panels[kind] = panel
        // The stack holds the widget; the widget holds the panel, as every
        // `ShellView` placed in a parent is held.
        Ownership.attach(panel, to: panel.widget)
        gtk_widget_set_vexpand(panel.widget, 1)
        gtk_stack_add_named(terminal_gtk_stack(stack), panel.widget, kind.rawValue)
        rebuildSwitcher()
        workspace.availablePanels.insert(kind)
        render()
    }

    /// The panel registered for `kind`.
    public func panel(for kind: RightPanel) -> (any Panel)? { panels[kind] }

    /// Re-resolves the location now and asks the panels that follow to
    /// refresh (`.requested`) — after something a panel did that the others
    /// should see, such as a commit the file tree's badges should drop.
    public func refresh() {
        sync(force: true)
        deliverRefresh(.requested, includingHidden: true)
    }

    /// Tells every panel the workspace is closing, once, and stops
    /// following. The app calls it at quit; the widget's destruction does it
    /// too, for a host that goes without one.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        stopPolling()
        if let activeKind, let panel = panels[activeKind] {
            self.activeKind = nil
            panel.setActive(false)
        }
        for kind in PanelKind.order {
            panels[kind]?.workspaceWillClose()
        }
        disconnectRoot()
    }

    // MARK: - The header's toggle

    /// A toggle button for the header that shows and hides the right
    /// sidebar, bound to `workspace.isRightPanelVisible` both ways, insensitive
    /// while there is no panel to show. Floating: the app places it, and it
    /// lives as long as its parent keeps it.
    public func makeToggleButton() -> UnsafeMutablePointer<GtkWidget> {
        let button = gtk_toggle_button_new()!
        Widgets.setProperty(button, "icon-name", "sidebar-show-right-symbolic")
        Widgets.setAccessibleLabel(button, PanelText.toggleRightSidebar)
        gtk_widget_set_tooltip_text(button, PanelText.tooltip(PanelText.toggleRightSidebar, command: .toggleRightSidebar))
        // A click must not leave focus on the button: the terminal keeps it.
        gtk_widget_set_focus_on_click(button, 0)
        let toggle = terminal_gtk_toggle_button(button)
        let workspace = workspace
        workspace.observe(owner: button) {
            let visible = workspace.isRightPanelVisible
            if (gtk_toggle_button_get_active(toggle) != 0) != visible { gtk_toggle_button_set_active(toggle, visible ? 1 : 0) }
            // Hiding is always possible; showing needs a panel.
            let canToggle = visible || Command.named(.toggleRightSidebar)?.isEnabled(in: workspace) == true
            gtk_widget_set_sensitive(button, canToggle ? 1 : 0)
        }
        GObjectSignal.connect(button, "toggled") {
            let active = gtk_toggle_button_get_active(toggle) != 0
            guard active != workspace.isRightPanelVisible else { return }
            if active {
                Command.named(.toggleRightSidebar)?.run(in: workspace)
            } else {
                workspace.isRightPanelVisible = false
            }
            // A disabled command changed nothing: put the button back.
            if (gtk_toggle_button_get_active(toggle) != 0) != workspace.isRightPanelVisible {
                gtk_toggle_button_set_active(toggle, workspace.isRightPanelVisible ? 1 : 0)
            }
        }
        return button
    }

    // MARK: - Rendering the model

    /// Pushes the model into the widgets — shown or not, which page, which
    /// switcher button is on — then follows it. Runs once per main-loop turn
    /// after any burst of model changes (`observe`), the per-update
    /// coalescing SwiftUI gives macOS's `onChange` handlers.
    func render() {
        guard !isClosed else { return }
        isApplying = true
        defer { isApplying = false }

        let visible = workspace.isRightPanelVisible
        if (gtk_widget_get_visible(widget) != 0) != visible { gtk_widget_set_visible(widget, visible ? 1 : 0) }

        let selected = workspace.rightPanel
        for (kind, button) in buttons {
            let toggle = terminal_gtk_toggle_button(button)
            let on = kind == selected
            if (gtk_toggle_button_get_active(toggle) != 0) != on { gtk_toggle_button_set_active(toggle, on ? 1 : 0) }
        }
        let gtkStack = terminal_gtk_stack(stack)
        if panels[selected] != nil {
            gtk_stack_set_visible_child_name(gtkStack, selected.rawValue)
        } else {
            let page = terminal_gtk_adw_status_page(emptyPage)
            adw_status_page_set_icon_name(page, PanelKind.iconName(of: selected))
            adw_status_page_set_title(page, PanelKind.title(of: selected))
            adw_status_page_set_description(page, PanelText.panelUnavailable)
            gtk_stack_set_visible_child_name(gtkStack, Self.emptyPageName)
        }
        sync()
    }

    // MARK: - Following the focused terminal

    /// Resolves where the panels look and tells the ones that follow.
    ///
    /// macOS re-runs `syncModels` on the panel being shown or switched, the
    /// selected session changing, its directory changing (OSC 7), the pin
    /// changing, a command finishing in any of the project's terminals, the
    /// app becoming active, and every two seconds while shown. Here the
    /// first five are one coalesced model observation (`render`), compared
    /// against what the last resolution was computed from (`FollowKey`) so
    /// unrelated changes read no disk; the app becoming active is the
    /// window's `is-active`; and the timer is `pollInterval`, which also
    /// catches what the model is never told — the foreground job's own
    /// directory (an agent moving to a worktree) and, before the shell's
    /// first OSC 7, the shell's directory read from `/proc`.
    ///
    /// With `force` the location is resolved even when the key is unchanged:
    /// on a tick, on a panel coming on screen, on the window coming forward.
    func sync(force: Bool = false) {
        guard !isClosed else { return }
        let newActive: RightPanel? = workspace.isRightPanelVisible && panels[workspace.rightPanel] != nil
            ? workspace.rightPanel : nil
        let activating = newActive != activeKind
        let followers = PanelKind.order.compactMap { panels[$0] }
            .filter { $0.kind == newActive || $0.followsWhileHidden }

        if followers.isEmpty {
            // Nobody follows: read nothing, and resolve afresh next time.
            lastKey = nil
        } else {
            let key = FollowKey(workspace: workspace, checksRemote: resolveRemoteRoot != nil)
            if force || activating || key != lastKey {
                lastKey = key
                location = resolveLocation(using: key)
            }
        }

        if activating, let activeKind, let panel = panels[activeKind] {
            self.activeKind = nil
            panel.setActive(false)
        }
        for panel in followers { deliver(location, to: panel) }
        if activating, let newActive, let panel = panels[newActive] {
            activeKind = newActive
            panel.setActive(true)
        }
        updatePolling()
        noteCompletedCommands(followers: followers)
    }

    /// The location for the selected project's selected terminal: macOS's
    /// `syncModels` resolution. The foreground job's directory and the ssh
    /// destination come from `key`, just read for the same terminal, rather
    /// than from `/proc` a second time.
    func resolveLocation(using key: FollowKey) -> PanelLocation? {
        guard let project = workspace.selectedProject, let session = project.selectedSession else { return nil }
        let shellDirectory = session.currentDirectoryPath
        let (root, source) = project.panelRoot(
            followingSessionAt: shellDirectory, foregroundAt: key.foregroundDirectory
        )
        var panelRoot = PanelRoot.local(root)
        // A pin keeps the panels on this machine, as on macOS. `key.remote`
        // is read only when there is a `resolveRemoteRoot`.
        if source != .pinned, let resolveRemoteRoot, let destination = key.remote,
           let remoteRoot = resolveRemoteRoot(session, destination) {
            panelRoot = .remote(remoteRoot, destination)
        }
        return PanelLocation(
            root: panelRoot, source: source, shellDirectory: shellDirectory,
            projectID: project.id, sessionID: session.id
        )
    }

    private func deliver(_ location: PanelLocation?, to panel: any Panel) {
        let kind = panel.kind
        if let last = delivered[kind], last == location { return }
        delivered[kind] = .some(location)
        panel.follow(location)
    }

    /// A command finished in one of the selected project's terminals since
    /// the last look: every panel that follows refreshes. Only a sequence
    /// that went up counts, so switching projects is a move, not a refresh.
    private func noteCompletedCommands(followers: [any Panel]) {
        let current = Self.completionSequences(of: workspace.selectedProject)
        let finished = current.contains { id, sequence in lastCompletions[id].map { sequence != $0 } ?? false }
        lastCompletions = current
        guard finished else { return }
        for panel in followers { panel.refresh(.commandFinished) }
    }

    static func completionSequences(of project: Project?) -> [UUID: UInt64] {
        Dictionary(uniqueKeysWithValues: project?.sessions.map { ($0.id, $0.commandLifecycle.completionSequence) } ?? [])
    }

    private func deliverRefresh(_ reason: PanelRefreshReason, includingHidden: Bool) {
        for kind in PanelKind.order {
            guard let panel = panels[kind], kind == activeKind || (includingHidden && panel.followsWhileHidden)
            else { continue }
            panel.refresh(reason)
        }
    }

    // MARK: - The timer and the window

    /// The timer runs while a panel is on screen and the window is focused,
    /// as macOS's loop runs only while the sidebar is shown and the app
    /// active — or while a hidden panel follows (`followsWhileHidden`): what
    /// it keeps current for something else on screen, the repository
    /// toolbar's Git model, would otherwise go stale with the sidebar closed
    /// until some other event, missing an agent's move to a worktree and a
    /// remote repository's changes.
    private func updatePolling() {
        let follows = activeKind != nil || panels.values.contains { $0.followsWhileHidden }
        let wanted = follows && isWindowActive && !isClosed
        if wanted, poll == nil {
            poll = GLibTimeout(milliseconds: Self.pollInterval) { [weak self] in
                guard let self else { return false }
                tick()
                return true
            }
        } else if !wanted {
            stopPolling()
        }
    }

    private func stopPolling() {
        poll?.cancel()
        poll = nil
    }

    /// One tick: re-resolve, then refresh each panel that polls and
    /// follows — the one on screen, and one following while hidden.
    func tick() {
        guard !isClosed else { return }
        sync(force: true)
        for kind in PanelKind.order {
            guard let panel = panels[kind], kind == activeKind || panel.followsWhileHidden, panel.wantsPeriodicRefresh
            else { continue }
            panel.refresh(.periodic)
        }
    }

    /// Whether the timer runs: for the app's end-to-end check.
    public var isPolling: Bool { poll?.isActive == true }

    /// The window holding the host gained (true) or lost focus. Coming
    /// forward re-resolves and refreshes, as macOS does on
    /// `didBecomeActiveNotification`.
    func windowActivityChanged(_ isActive: Bool) {
        guard isActive != isWindowActive, !isClosed else { return }
        isWindowActive = isActive
        if isActive {
            sync(force: true)
            deliverRefresh(.windowActivated, includingHidden: true)
        } else {
            updatePolling()
        }
    }

    /// Follows the window the host is in: its `is-active` is the app being
    /// in front, for a single-window app.
    private func rootChanged() {
        disconnectRoot()
        guard let newRoot = gtk_widget_get_root(widget) else {
            windowActivityChanged(false)
            return
        }
        let window = UnsafeMutableRawPointer(newRoot)
        root = window
        rootActiveHandler = GObjectSignal.onNotify(window, property: "is-active") { [weak self] in
            guard let self, let root else { return }
            windowActivityChanged(gtk_window_is_active(terminal_gtk_window(root)) != 0)
        }
        windowActivityChanged(gtk_window_is_active(terminal_gtk_window(window)) != 0)
    }

    /// Runs while the old root is still alive: `notify::root` fires as the
    /// widget leaves it, and `close()` before the window goes.
    private func disconnectRoot() {
        if let root, rootActiveHandler != 0 {
            g_signal_handler_disconnect(root, rootActiveHandler)
        }
        root = nil
        rootActiveHandler = 0
    }

    // MARK: - Widgets

    private func connectSignals() {
        GObjectSignal.onNotify(widget, property: "root") { [weak self] in self?.rootChanged() }
        GObjectSignal.connect(widget, "destroy") { [weak self] in self?.close() }

        // Dragging the strip resizes. The strip moves as the sidebar widens,
        // so the pointer is measured in the window's coordinates, not the
        // strip's — in the strip's own the offset would shrink as the strip
        // followed it, and the width would jitter.
        let drag = gtk_gesture_drag_new()!
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-begin") { [weak self] x, _ in
            guard let self else { return }
            dragStartWidth = width
            dragStartX = rootX(ofHandleX: x) ?? 0
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-update") { [weak self] dx, _ in
            guard let self else { return }
            var startX = 0.0
            var startY = 0.0
            gtk_gesture_drag_get_start_point(terminal_gtk_gesture_drag(UnsafeMutableRawPointer(drag)), &startX, &startY)
            guard let x = rootX(ofHandleX: startX + dx) else { return }
            // The strip is on the sidebar's leading edge: dragging left widens.
            width = dragStartWidth + Int((dragStartX - x).rounded())
        }
        gtk_widget_add_controller(handle, terminal_gtk_event_controller(UnsafeMutableRawPointer(drag)))

        // The same from the keyboard, so the width is not mouse-only.
        let keys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard let self else { return false }
            switch Int32(keyval) {
            case GDK_KEY_Left, GDK_KEY_KP_Left:
                width += Self.keyboardWidthStep
            case GDK_KEY_Right, GDK_KEY_KP_Right:
                width -= Self.keyboardWidthStep
            default:
                return false
            }
            return true
        }
        gtk_widget_add_controller(handle, keys)
    }

    private func rootX(ofHandleX x: Double) -> Double? {
        guard let root = gtk_widget_get_root(handle) else { return nil }
        var rootX = 0.0
        var rootY = 0.0
        guard gtk_widget_translate_coordinates(handle, terminal_gtk_widget(UnsafeMutableRawPointer(root)), x, 0, &rootX, &rootY) != 0
        else { return nil }
        return rootX
    }

    /// One button per registered panel, in macOS's order.
    private func rebuildSwitcher() {
        for button in buttons.values {
            gtk_box_remove(terminal_gtk_box(switcher), button)
        }
        buttons = [:]
        for kind in PanelKind.order {
            guard let panel = panels[kind] else { continue }
            let button = makeSwitcherButton(for: panel)
            buttons[kind] = button
            gtk_box_append(terminal_gtk_box(switcher), button)
        }
    }

    private func makeSwitcherButton(for panel: any Panel) -> UnsafeMutablePointer<GtkWidget> {
        let kind = panel.kind
        let icon = gtk_image_new_from_icon_name(panel.iconName)!
        let label = Widgets.label(panel.title, xalign: 0)
        let content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [icon, label])
        gtk_widget_set_halign(content, GTK_ALIGN_CENTER)
        let button = gtk_toggle_button_new()!
        gtk_button_set_child(terminal_gtk_button(button), content)
        Widgets.addClasses(button, [CSSClass.flat, PanelStyle.switcherButton])
        gtk_widget_set_hexpand(button, 1)
        Widgets.setAccessibleLabel(button, panel.title)
        gtk_widget_set_tooltip_text(button, PanelText.tooltip(panel.title, command: PanelKind.command(of: kind)))
        // Clicking keeps focus where it was, as the header's buttons do; Tab
        // still reaches the switcher.
        gtk_widget_set_focus_on_click(button, 0)
        let toggle = terminal_gtk_toggle_button(button)
        GObjectSignal.connect(button, "toggled") { [weak self] in
            guard let self, !isApplying else { return }
            if gtk_toggle_button_get_active(toggle) != 0 {
                workspace.rightPanel = kind
            } else if workspace.rightPanel == kind {
                // Clicking the selected panel keeps it selected, as on macOS.
                isApplying = true
                gtk_toggle_button_set_active(toggle, 1)
                isApplying = false
            }
        }
        return button
    }
}

// MARK: - Support

/// What a resolution of the location depends on, minus the disk: when this
/// is unchanged, so is the location (the timer catches the rest).
struct FollowKey: Equatable {
    var projectID: UUID?
    var sessionID: UUID?
    var customDirectory: String?
    var workingDirectory: String?
    var remoteHost: String?
    var remoteWorkingDirectory: String?
    /// Two syscalls (the foreground PID and its `/proc` cwd link), the same
    /// question macOS's `onChange(of: foregroundDirectoryPath)` asks on every
    /// update.
    var foregroundDirectory: String?
    var remote: RemoteShellDestination?
    /// Moves when the session's remote root is established anew — an
    /// answer from the host, which the model is otherwise not told of.
    var remoteLocationRevision: UInt?

    init(workspace: Workspace, checksRemote: Bool) {
        let project = workspace.selectedProject
        let session = project?.selectedSession
        projectID = project?.id
        sessionID = session?.id
        customDirectory = project?.customDirectory
        workingDirectory = session?.workingDirectory
        remoteHost = session?.remoteHost
        remoteWorkingDirectory = session?.remoteWorkingDirectory
        foregroundDirectory = session?.foregroundDirectoryPath
        remote = checksRemote ? session?.remoteDestination : nil
        remoteLocationRevision = checksRemote ? session?.remoteLocationRevision : nil
    }
}

/// Lays out its one child at exactly `width`, whatever the child would like,
/// and at whatever height it is given.
final class FixedWidthLayout: ContainerLayout {
    var width: Int32

    init(width: Int32) {
        self.width = width
    }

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

extension PanelServices {
    /// The default `confirmHandler`: a warning dialog over the host's
    /// window, Cancel first and the default, the destructive answer last.
    func presentConfirmation(_ confirmation: PanelConfirmation) async -> Bool {
        var parent: UnsafeMutablePointer<GtkWindow>?
        if let host, let root = gtk_widget_get_root(host.widget) {
            parent = terminal_gtk_window(UnsafeMutableRawPointer(root))
        }
        let answer = await Dialogs.confirm(
            parent: parent, title: confirmation.title, body: confirmation.body,
            buttons: [
                DialogButton(confirmation.cancelLabel ?? PanelText.cancel, role: .cancel, isDefault: true),
                DialogButton(confirmation.confirmLabel, role: .destructive),
            ],
            type: GTK_MESSAGE_WARNING
        )
        return answer == 1
    }
}
