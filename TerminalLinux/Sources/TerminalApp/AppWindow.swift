//
//  AppWindow.swift
//  TerminalLinux
//
//  One `WindowRootView` of terminal/TerminalApp.swift — a window with a
//  `TerminalManager` of its own — at c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import ShellInterfaces
import ShellLayout
import ShellPalette
import ShellSessions
import ShellSettings
import WorkspaceModel

/// One window of the app: its own workspace — projects, tabs, panes — shown
/// in its own `MainWindow` with its own right panels, repository toolbar,
/// command palette and alerts, as each macOS window has its own
/// `TerminalManager`. What windows share — the settings, the appearance,
/// the surface factories, the session store, the automation service and
/// the agent monitor — is the `AppShell`'s.
///
/// The pieces never hear of windows. Every hook a command needs is set on
/// this window's workspace, so a key or a menu item, which the app runs on
/// the front window's workspace, acts on the window the user is in.
///
/// Closing the window — its close button, or Close Pane with no project —
/// goes to the shell (`AppShell.close(_:)`): with other windows open, this
/// one's unsaved documents are asked about as a project close asks, then
/// its terminals end and it goes; as the last window, the app quits.
///
/// This is also the window context of everything done for it. Its hooks
/// are set on its own workspace and hold it, so a command dispatched here —
/// a key, a menu item, which the app runs on the front window's workspace
/// at the moment it arrives — still means this window after any `await`:
/// a Save prompt opened when its turn comes sits over this window and
/// brings it forward first, whichever window is in front by then. Nothing
/// asks the shell which window is "current" later.
///
/// It counts its own prompts (`isAsking`): a prompt blocks only the window
/// it is about — another window's close, or a Quit, deals with it
/// (`AppShell.close`, `AppShell.quit`).
///
/// Ownership: the shell owns its windows; each holds the shell weakly. GTK
/// owns the `GtkWindow`.
///
/// Threading: main actor.
package final class AppWindow {
    private(set) weak var shell: AppShell?
    package let workspace: Workspace
    package let window: MainWindow
    /// What the sidebar, the tab strip and the pane headers read the agents
    /// through: badges by session from the app's one monitor, and a roster
    /// of this window's agents only, as macOS's `agentRoster` is per window.
    let agentStatus = AgentStatusSource()
    package private(set) var palette: CommandPalette!
    private(set) var alerts: SessionAlerts!
    /// Set once the window is going — closed alone, or at quit — after
    /// which it asks nothing and shows nothing.
    package private(set) var isClosed = false

    init(shell: AppShell, workspace: Workspace, state: WindowState) {
        self.shell = shell
        self.workspace = workspace
        workspace.surfaceFactory = shell.surfaces
        shell.factory.installCommandHooks(on: workspace)
        shell.editors.install(on: workspace)
        window = MainWindow(
            application: shell.application, workspace: workspace, paths: shell.paths, settings: shell.settings,
            state: state, agentStatus: agentStatus
        )
        // Set only when a check attached one.
        window.toastObserver = shell.effects.toastShown
        // Every document prompt of this window's — a file's, a diff's — is
        // parented here and brings this window forward, and is counted.
        shell.surfaces.installEditorHooks(on: workspace) { [weak self] in self?.promptParent() }
        if let confirm = workspace.confirmUnsavedClose {
            workspace.confirmUnsavedClose = { [weak self] content in
                guard let self else { return false }
                return await asking { await confirm(content) }
            }
        }
        workspace.contentClosed = { [weak self] closed, focused in
            self?.handOffKeyboard(from: closed, to: focused)
        }
        installPanels(effects: shell.effects.surface)
        window.panelHost.resolveRemoteRoot = { session, destination in session.remoteRoot(on: destination) }
        installToolbar()

        SettingsCommands.install(
            on: workspace, settings: shell.settings,
            parent: { [weak self] in self?.dialogParent },
            zoomTarget: { [weak self] in
                // macOS's order: the interface first — a browser pane stays
                // focused while the user clicks into the panel beside it —
                // then a focused browser's page, then the terminal font.
                guard let self else { return .terminalFont }
                if window.lastClickWasInInterface { return .interface }
                return workspace.selectedBrowser.map { .page($0) } ?? .terminalFont
            }
        )
        workspace.setHook({ [weak shell] _ in shell?.quit() }, for: .quit)
        workspace.setHook({ [weak shell] _ in shell?.openNewWindow() }, for: .newWindow)
        // The page goes to the desktop's browser: the user's own command,
        // for an http or https page only (`BrowserTab.shareURL`).
        let openURL = shell.effects.surface.openURL
        workspace.setHook({ [weak self] workspace in
            guard let url = workspace.selectedBrowser?.shareURL else { return }
            openURL(url, self?.dialogParent)
        }, for: .openInDefaultBrowser)
        workspace.openBrowserWindow = { [weak shell] url, source in shell?.openBrowserWindow(url, source: source) }

        // The app installs `app.reveal-session` itself, and finds the window
        // a notification's session is in.
        alerts = SessionAlerts(
            workspace: workspace, application: nil, effects: shell.alertEffects,
            window: { [weak self] in self?.dialogParent }
        )
        palette = CommandPalette(workspace: workspace) { [weak self] in self?.dialogParent }
        palette.onOpenFile = { [weak workspace] url, confinement in
            workspace?.openFile(url.path, confinement: confinement)
        }
        palette.showMessage = { [weak self] message in self?.window.showToast(message) }
        shell.agents?.attach(self)

        window.onCloseRequest = { [weak self] in
            guard let self else { return }
            self.shell?.close(self)
        }
        workspace.observe(owner: window.widget) { [weak self] in self?.workspaceDidChange() }
        // The front window is the one last active: what the commands act
        // on. Its own windows — the palette's, Settings — never count.
        GObjectSignal.onNotify(window.widget, property: "is-active") { [weak self] in
            guard let self, !isClosed, gtk_window_is_active(window.window) != 0 else { return }
            self.shell?.windowBecameActive(self)
        }
    }

    /// The window a prompt sits over, nil once it is going or the app is
    /// quitting.
    var dialogParent: UnsafeMutablePointer<GtkWindow>? {
        isClosed || shell?.isQuitting != false ? nil : window.window
    }

    /// `dialogParent`, with this window brought to the front first: a
    /// prompt about one of its documents names a pane the user must see,
    /// and must not open behind another window.
    func promptParent() -> UnsafeMutablePointer<GtkWindow>? {
        guard let parent = dialogParent else { return nil }
        shell?.bringForward(self)
        return parent
    }

    // MARK: - The keyboard after a close

    /// Content that had this window's keyboard has closed: `focused` — the
    /// pane the model focuses now — takes it in the same turn, or, with
    /// none in this window, the window keeps no focus at all. Not left to
    /// the panes' next render, which runs after the keys queued behind the
    /// close: Ctrl+Shift+W then typing sent the text to the closed pane's
    /// widget — into a closed editor's buffer — and none of it reached the
    /// pane selected next (`Workspace.contentClosed`). That render's own
    /// move then finds the keyboard in place (`PaneLayoutView.applyFocus`).
    private func handOffKeyboard(from closed: PaneContent, to focused: PaneContent?) {
        // The whole tile, not the surface alone: the keyboard on the closed
        // pane's header — Split Right, reached by Tab — is the closed pane's
        // too, and a Return queued behind the close would have split on it.
        guard let surfaceWidget = (closed.surface as? any PaneSurfaceWidget)?.widget else { return }
        let closedWidget = PaneLayoutView.tile(holding: surfaceWidget) ?? surfaceWidget
        guard Widgets.containsFocus(closedWidget, root: terminal_gtk_root(window.window)) else { return }
        // Off the closed view first, while it is still in the window: a
        // render below can take its page out, and GTK, moving focus on from
        // a widget no longer in the tree, left the next pane the window's
        // focus widget without `has-focus` — no key reached it, and the
        // layout, finding focus already there, never moved it again.
        gtk_window_set_focus(window.window, nil)
        guard let next = focused?.surface as? any PaneSurfaceWidget,
              gtk_widget_get_root(next.widget) == gtk_widget_get_root(window.widget) else { return }
        // A tab closed: the next pane is in the tab selected after it, whose
        // page the tab view has yet to switch to, and GTK gives no key to an
        // unmapped widget. Still unmapped after that, the layout focuses it
        // when it maps (`PaneLayoutView.mapped`).
        if gtk_widget_get_mapped(next.widget) == 0 { window.tabs.renderNow() }
        guard gtk_widget_get_mapped(next.widget) != 0 else { return }
        // Without its report of focus entering. The model focuses this pane
        // already, so the report would change nothing — unless the caller
        // selects something else in the same turn, as closing a project and
        // then selecting another does: the report, a turn later, selected
        // this pane's project and tab again over the caller's choice. The
        // editor and the terminal report on the main queue's next turn, so
        // the handler goes back after that report has been dropped.
        let handler = next.eventHandler
        next.eventHandler = { event in
            if case .focusChanged(true) = event { return }
            handler?(event)
        }
        next.focus()
        DispatchQueue.main.async { [weak next] in next?.eventHandler = handler }
    }

    // MARK: - Prompts

    /// Prompts open over this window now — the editor's and the diff's Save
    /// before closing, whoever asked: a tab's close, this window's, a quit.
    private(set) var openPrompts = 0
    /// Set by the shell while this window's own close asks about its
    /// unsaved documents, prompts and the gaps between them alike.
    var isConfirmingClose = false {
        didSet {
            if isConfirmingClose, !oldValue, openPrompts == 0 { keptSinceIdle = false }
            settleIfIdle()
        }
    }

    /// Whether a prompt about this window's documents is open, or this
    /// window's close is still asking.
    var isAsking: Bool { openPrompts > 0 || isConfirmingClose }

    /// Whether any prompt since this window last stopped asking was
    /// answered by keeping its document open.
    private var keptSinceIdle = false
    private var answeredWaiters: [CheckedContinuation<Bool, Never>] = []

    /// Runs one prompt about one of this window's documents, counted.
    private func asking(_ prompt: () async -> Bool) async -> Bool {
        if !isAsking { keptSinceIdle = false }
        openPrompts += 1
        let letGo = await prompt()
        openPrompts -= 1
        if !letGo { keptSinceIdle = true }
        settleIfIdle()
        return letGo
    }

    /// Waits until nothing is asking about this window's documents: true
    /// when every prompt in that time let its document go, false when one
    /// kept it — that Cancel then counts for whoever waited, rather than
    /// the same question being asked again.
    func untilAnswered() async -> Bool {
        guard isAsking else { return true }
        return await withCheckedContinuation { answeredWaiters.append($0) }
    }

    /// Answers the waiters once nothing is asking — one main-loop turn
    /// later: a batch close asks about its next document in the same turn
    /// its last prompt was answered, and that is the same question still.
    private func settleIfIdle() {
        guard !isAsking, !answeredWaiters.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isAsking else { return }
            let waiters = answeredWaiters
            let letGo = !keptSinceIdle
            answeredWaiters = []
            waiters.forEach { $0.resume(returning: letGo) }
        }
    }

    /// Brings this window forward with whatever prompt sits over it on top:
    /// what a close or a quit that has to wait for that prompt shows, so no
    /// request is swallowed without the reason in sight.
    func presentPrompts() {
        guard !isClosed else { return }
        shell?.bringForward(self)
        let toplevels = gtk_window_list_toplevels()
        defer { g_list_free(toplevels) }
        var node = toplevels
        while let current = node {
            // Settings may sit over this window too; it is no prompt.
            if let candidate = current.pointee.data.flatMap({ terminal_gtk_window($0) }),
               gtk_window_get_transient_for(candidate) == window.window,
               gtk_widget_get_visible(terminal_gtk_widget(candidate)) != 0,
               SettingsWindow.current.map({ terminal_gtk_window($0.window) != candidate }) ?? true {
                gtk_window_present(candidate)
            }
            node = current.pointee.next
        }
    }

    /// Whether session `id` is in one of this window's panes.
    func holds(sessionID id: UUID) -> Bool {
        workspace.projects.contains { project in project.sessions.contains { $0.id == id } }
    }

    /// The window's title, and which commands can run when it is in front.
    private func workspaceDidChange() {
        guard !isClosed, let shell, !shell.isQuitting else { return }
        if shell.frontWindow === self { shell.actions?.refresh() }
        window.updateTitle()
    }

    // MARK: - Going

    /// First at any close: no request reaches the palette, and the panels'
    /// timers, watchers and Git workers stop before the terminals they
    /// follow end.
    func stopFollowing() {
        isClosed = true
        palette.close()
        window.panelHost.close()
        // Nobody waits on a window that is going: what its prompts answered
        // stands — a close they let through is this one.
        let waiters = answeredWaiters
        let letGo = !keptSinceIdle
        answeredWaiters = []
        waiters.forEach { $0.resume(returning: letGo) }
    }

    /// Ends every terminal and closes every other surface.
    func endTerminals() {
        workspace.terminateAll()
    }

    /// Closes this window alone, once its unsaved documents were answered
    /// for: the panels, then the terminals — the ones that ignore the
    /// hangup are killed 120 ms later — then the window that holds their
    /// widgets.
    func close() {
        stopFollowing()
        endTerminals()
        window.destroy()
    }
}
