//
//  AppShell.swift
//  TerminalLinux
//
//  The startup and quit order of terminal/TerminalManager.swift and
//  terminal/TerminalApp.swift at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import AutomationService
import CGtk
import Foundation
import GtkInterop
import PanelCompare
import PanelFiles
import PanelGit
import ShellBrowser
import ShellDiff
import ShellEditor
import ShellInterfaces
import ShellPalette
import ShellPanels
import ShellSessions
import ShellSettings
import TerminalCore
import TerminalPane
import WorkspaceModel

/// Where the app's effects on the desktop go. A value so the shell check can
/// put recorders here and never open a URL, reveal a file, ring a bell or
/// post a notification on the desktop it runs beside.
package struct AppEffects {
    package var surface: TerminalSurfaceEffects
    /// Nil: the desktop's, through the application (`SessionAlertEffects.desktop`).
    package var alerts: SessionAlertEffects?
    /// The agents' folders the integrations are installed into, and the
    /// agents' own files the monitor reads (AppShell+Agents.swift).
    package var agentLocations: AgentLocations = .user
    /// The checks' proxy for every browser request but those to loopback, a
    /// closed loopback port, so no page can reach past the machine. Nil: the
    /// desktop's proxy settings, as any browser.
    package var browserProxy: String?
    /// Told of each toast as a window shows it: the check's recorder, since
    /// a toast the overlay has queued or dismissed is in no widget tree to
    /// read back. Nil, as the app has it, and nothing is called or kept.
    package var toastShown: (@MainActor (_ window: MainWindow, _ text: String) -> Void)?

    /// The memberwise initializer, which is otherwise internal: how a check
    /// in another module makes its recorders the shell's effects.
    package init(
        surface: TerminalSurfaceEffects, alerts: SessionAlertEffects?, agentLocations: AgentLocations = .user,
        browserProxy: String? = nil, toastShown: (@MainActor (_ window: MainWindow, _ text: String) -> Void)? = nil
    ) {
        self.surface = surface
        self.alerts = alerts
        self.agentLocations = agentLocations
        self.browserProxy = browserProxy
        self.toastShown = toastShown
    }

    package static var desktop: AppEffects { AppEffects(surface: .desktop, alerts: nil) }
}

/// One run of the app: the settings, its windows — each an `AppWindow` with
/// its own workspace — and what they share, joined in the order each piece
/// needs the others, and taken down again on quit.
///
/// Startup, as the model's author laid it out: paths, settings, the surface
/// factory — terminals, the editor and the diff view behind one
/// `AppSurfaceFactory`, with the appearance the settings give, shared by
/// every window; the automation service, whose environment every terminal is
/// launched with; the store; the commands; the agents; the first window with
/// its right panels and palette; then the store restores the last session —
/// every saved window, each into a window of its own; terminals are made
/// from here on — and autosaves after.
///
/// Windows (macOS's `WindowGroup`, one `TerminalManager` each): New Window
/// opens one with a fresh project; each window's projects, tabs, panels and
/// size are its own and saved with it. Which windows are open, their order
/// and which was in front is the `WindowRegistry`'s alone. A command acts on
/// the front window — the one last active (`frontWindow`) — at the moment
/// it is dispatched, as macOS's act on the focused scene's manager; so does
/// whatever names no window: a second launch's directories, `terminal
/// <dir>`, the automation requests without a pane. From then on the window
/// is carried, not looked up again: what the command waits for — a Save
/// prompt, a close — is that window's (`AppWindow`). A notification, an
/// agent and the attention jump go to the window their pane is in, and
/// raise it.
///
/// Closing one window while others stay asks about its unsaved documents as
/// closing a project does, then ends its terminals; the others run on, and
/// the snapshot is saved without it (`close(_:)`). Closing the last window
/// is quitting — macOS keeps a windowless app running, which here would be
/// out of reach. A prompt blocks only the window it is about — each window
/// is a GTK window group of its own (`MainWindow`), and a modal dialog
/// holds input in its parent's group alone — so another window takes keys
/// and clicks, closes, or asks about its own documents, beside it; closing
/// the asking window again brings its prompt forward.
///
/// Quit, every way out — the Quit command, the last window's close button,
/// Close Pane with no project in the last window, a signal — goes through
/// `quit()`. Unsaved files and diffs in every window are asked about first,
/// window by window, one prompt each, and Cancel on any keeps everything
/// running (new on Linux: macOS quits and loses them). A prompt already
/// open when Quit comes is joined, not asked again: its answer is the
/// quit's for that document. Then it saves the
/// layout of every window with fresh scrollback *before* ending any
/// terminal, stops the automation socket, closes the palettes and the
/// panels, and ends every terminal through the model (hung up, then killed
/// 120 ms later if they ignored that) *before* the windows that hold their
/// widgets go. No confirmation about running processes: a product decision
/// kept from macOS. The other question is when the save fails (`quit(_:)`).
///
/// Ownership: the application (or the shell check) owns this; it owns the
/// windows (through `registry`), the store, the factory, the appearance and
/// the agents. Each
/// workspace holds the factory weakly, and the windows and the hooks hold
/// this weakly.
///
/// Threading: main actor.
package final class AppShell {
    let application: UnsafeMutablePointer<GtkApplication>
    let paths: AppPaths
    package let settings: AppSettings
    let effects: AppEffects
    /// The desktop's bell and notifications, or the check's recorders.
    let alertEffects: SessionAlertEffects
    package let factory: TerminalSurfaceFactory
    /// File panes, their find bar and the unsaved-changes prompt.
    let editors: FileEditors
    /// Diff and comparison panes.
    let diffs: DiffSurfaceFactory
    /// Browser panes, over one WebKit session.
    let browsers: BrowserSurfaceFactory
    /// The four above as the workspace's one factory.
    let surfaces: AppSurfaceFactory
    /// The `terminal` command's socket; nil when it could not start, and
    /// the app runs without it.
    package private(set) var automation: AutomationService?
    package let appearance: Appearance
    package let store: WorkspaceStore
    /// The open windows, their order and which is in front.
    package let registry: WindowRegistry
    package private(set) var actions: ActionTable!
    /// The coding agents in the panes (AppShell+Agents.swift).
    package private(set) var agents: AppAgents?
    package private(set) var isQuitting = false
    /// Runs once the window has gone at quit. The app needs nothing — the
    /// last window going ends `g_application_run` — but a check rebuilding
    /// the shell does.
    package var onQuit: (@MainActor () -> Void)?
    /// Runs, before `onQuit`, when the quit was Settings' Relaunch Terminal
    /// (AppShell+Relaunch.swift): the app then replaces its process once the
    /// main loop has ended.
    package var onRelaunch: (@MainActor () -> Void)?
    /// Whether the quit under way, if it gets through its prompts, is a
    /// relaunch. Set by each quit that starts, so a relaunch the user
    /// cancelled never turns a later Quit into one.
    private(set) var relaunchesAfterQuit = false

    /// Each window's saved state, in the order the snapshot beside it
    /// lists the windows, read at launch: a restored window gets the one at
    /// its place in the snapshot (`WorkspaceStore.savedPosition`).
    private let savedWindowStates: [WindowState]
    /// Writes the window-state file, skipping a save that changed nothing
    /// about the windows since the last write that worked.
    private var windowStateWriter = WindowStateWriter()
    /// The ssh destinations' watch, over every window (AppShell+Remote.swift).
    var remoteFollowing: RemoteFollowing?

    private let styleSheets: StyleSheets?
    private var settingsObservation: AnyCancellable?
    private var blameObservation: AnyCancellable?

    /// - Parameters:
    ///   - styleSheets: the app's providers, made once per display; nil
    ///     where there is none.
    ///   - automation: how the automation service is configured; nil
    ///     starts none. The default is the app's own.
    ///   - configureFactory: a last word on the terminals' launch, before
    ///     any is made; the shell check names its own shell here.
    package init(
        application: UnsafeMutablePointer<GtkApplication>, paths: AppPaths, styleSheets: StyleSheets?,
        effects: AppEffects, automation automationConfiguration: AutomationService.Configuration? = .init(),
        configureFactory: (TerminalSurfaceFactory) -> Void = { _ in }
    ) {
        self.application = application
        self.paths = paths
        self.styleSheets = styleSheets
        self.effects = effects
        // Before any window or popover: GTK 4.6's stale popover grab and
        // its drops' stray X times would otherwise strand the keyboard.
        FocusRepairs.install()
        settings = AppSettings(paths: paths)
        savedWindowStates = WindowState.loadAll(from: paths)
        // The first window's, made before it is: the automation service and
        // the store are made with it.
        let workspace = Workspace()

        // Sets libadwaita's colour scheme from the Theme setting, so the
        // factory below reads the right light or dark.
        appearance = Appearance(settings: settings, styleSheets: styleSheets)
        factory = TerminalSurfaceFactory(appearance: appearance.terminal, effects: effects.surface)
        factory.replaysHistory = appearance.replaysHistory
        // Agents in background tabs must resume at launch, so a restored
        // terminal starts its shell whether or not its tab is shown.
        factory.startUnshown = { $0.startShell() }
        editors = FileEditors(
            appearance: EditorAppearance(appearance.terminal),
            styleDirectory: paths.cacheDirectory.appendingPathComponent("editor-styles"), settings: settings
        )
        diffs = DiffSurfaceFactory(
            appearance: Self.diffAppearance(appearance, schemeID: editors.currentSchemeID),
            showsLineBlame: settings.compareLineBlame
        )
        browsers = BrowserSurfaceFactory(configuration: BrowserSurfaceFactory.Configuration(
            dataDirectory: paths.browserDataDirectory, cacheDirectory: paths.browserCacheDirectory,
            proxyForAllButLoopback: effects.browserProxy
        ))
        surfaces = AppSurfaceFactory(terminals: factory, editors: editors, diffs: diffs, browsers: browsers)
        workspace.surfaceFactory = surfaces

        // The environment each shell carries to reach the socket is fixed
        // when it launches, so the service starts before any terminal does.
        if let automationConfiguration {
            do {
                let service = try AutomationService(workspace: workspace, paths: paths, configuration: automationConfiguration)
                factory.cliEnvironment = service.cliEnvironment
                automation = service
            } catch {
                FileHandle.standardError.write(Data(
                    "terminal-linux: the terminal command is unavailable: \(Self.reason(error))\n".utf8
                ))
            }
        }
        // Last, so a check's launch sees the service's environment.
        configureFactory(factory)

        store = WorkspaceStore(workspace: workspace, paths: paths) { [settings] in settings.restoreTerminalHistory }
        registry = WindowRegistry(store: store)
        alertEffects = effects.alerts ?? .desktop(application: terminal_gtk_application(application))
        // A path printed in a terminal, opened from its context menu: in a
        // tab, or beside that very terminal, in its window.
        factory.openFile = { [weak self] file, toSide, session in
            guard let self, let window = session.flatMap({ self.window(holding: $0.id) }) ?? frontWindow else { return }
            // Inside ssh the path is the host's: a program there printed it,
            // so it opens there, over the terminal's own connection — never
            // this machine's file of the same name, which a save would then
            // overwrite. The surface decided which as its menu opened
            // (`TerminalSession.linkLocation`), and offers no file at all in
            // an ssh to a host Terminal will not reach.
            let confinement: FileConfinement?
            switch file {
            case .local(let local):
                // Checked as the menu item is chosen, and the document held
                // to the file found and its folder (`FileConfinement`).
                confinement = FileConfinement.forOpening(local.path, under: nil)
            case .remote, .detached:
                confinement = nil
            }
            if let session { window.workspace.revealSession(id: session.id) }
            if toSide {
                window.workspace.openFileToSide(file, confinement: confinement)
            } else {
                window.workspace.openFile(file, confinement: confinement)
            }
        }
        // A page's link to another application's scheme, which the user
        // clicked: asked first, showing where it really leads, as a terminal
        // link outside the browser is. Open in Default Browser is the
        // user's own button, for an http or https page.
        let surfaceEffects = effects.surface
        browsers.openOutside = { url, window in
            surfaceEffects.confirmURL(url, window) { surfaceEffects.openURL(url, window) }
        }
        browsers.openInDefaultBrowser = { url, window in surfaceEffects.openURL(url, window) }
        // The editor's own prompts — Save before closing — are each window's:
        // parented by the hook its window installs (`AppWindow`), never by
        // a window the app thinks current.
        automation?.router.workspaces = { [weak self] in self?.registry.open.map(\.workspace) ?? [] }
        automation?.router.currentWorkspace = { [weak self, workspace] in self?.workspace ?? workspace }
        // The geometry beside each snapshot lists the same windows.
        store.onSnapshotWritten = { [weak self] workspaces in self?.writeWindowStates(for: workspaces) }
        installRemoteFollowing()

        appearance.onChange = { [weak self] terminal in self?.apply(terminal) }
        appearance.onThemeColorsChange = { [weak self] _ in self?.applyDiffAppearance() }
        blameObservation = settings.$compareLineBlame.removeDuplicates().sink { [weak self] shows in
            // `sink` runs before the setting is stored; the value is the new one.
            self?.diffs.showsLineBlame = shows
        }
        appearance.onReplaysHistoryChange = { [weak factory] in factory?.replaysHistory = $0 }
        // The sidebar's font size is in the app's own sheet. After the
        // change: `objectWillChange` fires before it.
        settingsObservation = settings.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.applyInterfaceFont()
                self?.noteSettingsMovedAside()
                self?.noteSettingsSaveFailure()
                // The zoom commands are enabled by the font sizes, which
                // are settings, not the workspace: at a limit the key goes
                // to the terminal.
                self?.refreshActions()
            }
        }
        applyInterfaceFont()

        installRelaunch()
        automation?.presentWindow = { [weak self] in self?.present() }
        installThemeAutomation()

        actions = ActionTable.install(AppCommands.actionCommands(for: self), on: application)
        installRevealAction()
        installMenuSelectionActions()
        agents = AppAgents(shell: self, workspace: workspace, locations: effects.agentLocations)
        // Its palette installs the palette's hook, which enables
        // Ctrl+Shift+P: the refresh after it.
        let first = AppWindow(shell: self, workspace: workspace, state: savedWindowStates.first ?? WindowState())
        registry.register(first)
        actions.refresh()
        // Keys and clicks, before GTK runs a shortcut for them: input in a
        // window other than the one New Window just opened makes it the
        // front one again (`WindowRegistry.receivedInput`).
        WindowInput.watch(for: self)
    }

    // MARK: - Windows

    /// Every window, in the order they opened: the order they are saved
    /// in, and come back in (`WindowRegistry.windows`).
    package var windows: [AppWindow] { registry.windows }

    /// The window a command acts on when it is dispatched
    /// (`WindowRegistry.front`).
    package var frontWindow: AppWindow? { registry.front }

    /// The front window's workspace and window: what a command acts on, and
    /// with one window, simply its own.
    package var workspace: Workspace { frontWindow?.workspace ?? store.workspace }
    package var window: MainWindow { frontWindow!.window }

    /// The open window session `id` is in.
    package func window(holding id: UUID) -> AppWindow? {
        registry.window(holding: id)
    }

    /// A window became active: it is the front one, and the commands are
    /// enabled for its workspace.
    func windowBecameActive(_ window: AppWindow) {
        guard !isQuitting else { return }
        if registry.becameActive(window) { refreshActions() }
    }

    /// A key or a click reached `toplevel` — one of the windows, or a
    /// window over one — before GTK handles it.
    func windowReceivedInput(_ toplevel: UnsafeMutablePointer<GtkWindow>) {
        guard !isQuitting, let window = registry.window(for: toplevel) else { return }
        if registry.receivedInput(in: window) { refreshActions() }
    }

    private func bringToFront(_ window: AppWindow) {
        guard registry.bringToFront(window) else { return }
        refreshActions()
    }

    /// `window` to the front, and shown there: before a prompt about it, so
    /// the prompt is never behind another window, and names a pane the user
    /// can see.
    func bringForward(_ window: AppWindow) {
        guard !isQuitting, !window.isClosed else { return }
        bringToFront(window)
        window.window.present()
    }

    /// New Window: what macOS opens — a window with one fresh project, in
    /// the home directory — at the front window's size, not maximized. It
    /// is saved from now on, after the others.
    @discardableResult
    func openNewWindow() -> AppWindow? {
        guard !isQuitting else { return nil }
        var state = frontWindow?.window.currentState() ?? WindowState()
        state.isMaximized = false
        let window = AppWindow(shell: self, workspace: Workspace(), state: state)
        registry.opened(window)
        refreshActions()
        window.workspace.newProject()
        window.window.present()
        // Not in front for good on the app's word alone: if the desktop
        // never gives it the keyboard, the window that kept it is the
        // front one again after a moment (`WindowRegistry.front`).
        GLibTimeout.once(after: WindowRegistry.openingLimit) { [weak self, weak window] in
            guard let self, let window, !isQuitting, registry.openingTimedOut(window) else { return }
            refreshActions()
        }
        return window
    }

    /// Open Link in New Window: a new window, as New Window opens it, with
    /// the page as a browser tab beside its terminal. `source` is where the
    /// link came from, which decides whether it loads there
    /// (`BrowserLoadPolicy`): a local page's link to a local file loads,
    /// as it does in a new tab.
    func openBrowserWindow(_ url: String, source: BrowserURLSource) {
        openNewWindow()?.workspace.newBrowserTab(initialURL: url, source: source)
    }

    /// A saved window, at launch: opened behind the first, with the state
    /// saved at its place in the snapshot — not at its place among the
    /// windows restored, which skip any saved window with nothing to show.
    /// The store lists it once this returns.
    private func openRestoredWindow(savedPosition: Int) -> AppWindow {
        let window = AppWindow(shell: self, workspace: Workspace(), state: savedWindowState(at: savedPosition))
        registry.register(window)
        return window
    }

    private func savedWindowState(at position: Int) -> WindowState {
        savedWindowStates.indices.contains(position) ? savedWindowStates[position] : WindowState()
    }

    /// Closes `window` — its close button, or Close Pane with no project
    /// in it. The last window quits. Otherwise its unsaved files and diffs
    /// are asked about as closing a project asks (`confirmClosingUnsaved`),
    /// the window brought forward first and each prompt over it, Cancel
    /// keeping it open; then it goes with its terminals while the others
    /// run on — macOS's `windowClosed`, which also saves the rest.
    ///
    /// A prompt blocks only its own window. While one is open about this
    /// window's documents — its close's, a tab's, a quit's — closing it
    /// again brings that prompt forward instead: it is what the close waits
    /// on, and the request is never swallowed out of sight. Another
    /// window's close goes ahead beside it, asking over that window. Only
    /// the failed-save question of a quit holds every window's close: it is
    /// about them all. It blocks input to the window it sits over alone, as
    /// any prompt; the others' terminals ran on beside it before too.
    package func close(_ window: AppWindow) {
        guard !isQuitting, !window.isClosed else { return }
        if window.isAsking {
            window.presentPrompts()
            return
        }
        // The quit's save failed and the question is open: the session it
        // asks about stays as it is until it is answered, so the question
        // comes forward instead.
        if isAskingToQuit {
            (failedSaveWindow ?? window).presentPrompts()
            return
        }
        guard registry.open.count > 1 else { return quit() }
        guard window.workspace.projects.contains(where: \.hasUnsavedContent) else { return closeNow(window) }
        window.isConfirmingClose = true
        Task { [weak self, weak window] in
            guard let self, let window else { return }
            let confirmed = await window.workspace.confirmClosingUnsaved()
            window.isConfirmingClose = false
            // A signal while a prompt was open has quit already.
            guard confirmed, !isQuitting, !window.isClosed else { return }
            closeNow(window)
        }
    }

    /// `close(_:)` once nothing unsaved stands in the way.
    private func closeNow(_ window: AppWindow) {
        // The others closed meanwhile: this one's documents were answered
        // for, so it is the quit without asking again.
        guard registry.open.count > 1 else { return saveAndQuit(.user) }
        // Saved without it before its terminals end — the windows' states
        // with it, from the same list (`writeWindowStates`).
        let removal = registry.closed(window)
        // Settings is the app's: it moves to the window now in front
        // rather than going with this one.
        SettingsWindow.current?.parentWillClose(window.window.window, successor: frontWindow?.window.window)
        window.close()
        refreshActions()
        if case .removedUnsaved(let failure) = removal {
            frontWindow?.window.showToast(AppText.windowClosedSessionNotSaved(reason: Self.reason(failure)), timeout: 0)
        }
        // The desktop moves the keyboard to another window; a bare X server
        // with no window manager would leave it nowhere.
        frontWindow?.window.present()
    }

    /// The size, maximized state and sidebar widths of the windows a save
    /// just put in the snapshot, in its order: one record per window across
    /// the two files. Written only when one changed, or the last write
    /// failed.
    private func writeWindowStates(for workspaces: [Workspace]) {
        let states = workspaces.map { registry.window(for: $0)?.window.currentState() ?? WindowState() }
        windowStateWriter.write(states) { [paths] in WindowState.saveAll($0, to: paths) }
    }

    /// Selects session `id`'s project, tab and pane in the window it is in,
    /// puts the keyboard in it and raises that window — a notification's
    /// click, an agent's reveal; macOS's `revealSession(id:)`, which searches
    /// every window. A session closed since raises the front window alone.
    @discardableResult
    func reveal(sessionID id: UUID) -> Bool {
        guard !isQuitting else { return false }
        guard let window = window(holding: id) else {
            frontWindow?.window.present()
            return false
        }
        bringToFront(window)
        return window.alerts.reveal(sessionID: id)
    }

    /// `app.reveal-session`, which a notification's click runs with its
    /// session's ID: the one action for every window's notifications.
    private func installRevealAction() {
        installIDAction(SessionAlerts.revealActionName) { [weak self] id in self?.reveal(sessionID: id) }
    }

    /// The primary menu's numbered tab and project entries
    /// (`AppCommands.primaryMenu`), which carry the ID of the tab or project
    /// they were built for: the menu stays open while tabs close and
    /// projects move, and an entry acts on what it names — or on nothing
    /// once that has gone — never on whatever has its number by then.
    private func installMenuSelectionActions() {
        installIDAction(AppCommands.selectTabEntry) { [weak self] id in
            guard let self else { return }
            for window in registry.open {
                guard let project = window.workspace.projects.first(where: { $0.tabs.contains { $0.id == id } })
                else { continue }
                window.workspace.select(projectID: project.id)
                project.select(tabID: id)
                return
            }
        }
        installIDAction(AppCommands.selectProjectEntry) { [weak self] id in
            guard let self else { return }
            registry.open.first { $0.workspace.projects.contains { $0.id == id } }?.workspace.select(projectID: id)
        }
    }

    /// An application action taking one string, run with it read as a
    /// UUID. GIO has checked the parameter is a string; whether it is an ID
    /// is checked here, since anyone on the bus can send one.
    private func installIDAction(_ name: String, _ run: @escaping @MainActor (UUID) -> Void) {
        let type = g_variant_type_new("s")
        let action = g_simple_action_new(name, type)!
        g_variant_type_free(type)
        GObjectSignal.onActionActivate(UnsafeMutableRawPointer(action)) { parameter in
            guard let parameter, let text = g_variant_get_string(parameter, nil),
                  let id = UUID(uuidString: String(cString: text))
            else { return }
            run(id)
        }
        g_action_map_add_action(
            terminal_g_action_map(UnsafeMutableRawPointer(application)), terminal_g_action(UnsafeMutableRawPointer(action))
        )
        // The application holds the action from here on.
        g_object_unref(UnsafeMutableRawPointer(action))
    }

    /// Restores the last session — every saved window, the first into the
    /// window already open and each other into a new one behind it — or
    /// opens the first project, and opens `directories` in the first
    /// window. Tells the user, with a toast, when the saved
    /// session could not be read, or held nothing this build can show, and
    /// was moved aside — or could not be, and is not saved over this run.
    @discardableResult
    package func start(openingDirectories directories: [String]) -> WorkspaceStore.LoadOutcome {
        let outcome = store.start(openingDirectories: directories) { [unowned self] position in
            openRestoredWindow(savedPosition: position).workspace
        }
        // The first window was made before anything was read, with the
        // first saved state; a first saved window with nothing to show
        // makes the second saved one the first restored.
        if let first = windows.first, let position = store.savedPosition(of: first.workspace), position != 0 {
            first.window.apply(savedWindowState(at: position))
        }
        // The first window's toasts: it is the one in front.
        let window = windows[0].window
        switch outcome {
        case .unreadable(let preservedAt):
            window.showToast(AppText.unreadableSession(preservedAt: preservedAt?.path), timeout: 0)
        case .nothingRestorable(let preservedAt?):
            window.showToast(AppText.unrestorableSession(preservedAt: preservedAt.path), timeout: 0)
        case .nothingRestorable(nil) where store.isSavingSuspended:
            // It could not be moved aside, so nothing saves over it.
            window.showToast(AppText.unreadableSession(preservedAt: nil), timeout: 0)
        case .noSavedSession, .restored, .nothingRestorable:
            break
        }
        noteRecoveredCopies()
        return outcome
    }

    /// Shows every window not shown yet — the ones a launch restored — and
    /// the front window last, so it is the one on top with the keyboard.
    package func present() {
        guard !isQuitting, let front = frontWindow else { return }
        for window in windows where window !== front && gtk_widget_get_visible(window.window.widget) == 0 {
            window.window.present()
        }
        front.window.present()
    }

    /// A second launch's directories, handed over by GApplication: each
    /// opens as a project beside the others in the front window, which is
    /// presented — macOS opens them in its key window. A second launch
    /// with none presents the windows.
    ///
    /// While a quit is asking — about unsaved documents, or whether to
    /// quit with the session unsaved — they wait for the answer: the
    /// session it asks about must not change behind it, nor a project open
    /// in a window the quit has asked about already. They are opened if
    /// the answer is to keep working; a quit that goes ahead drops them.
    /// The launch brings the open question forward instead, so it is never
    /// a launch that seems to do nothing.
    package func open(handedOver directories: [String]) {
        guard !isQuitting, let front = frontWindow else { return }
        guard !isAskingToQuit, !isConfirmingQuit else {
            // For the window in front now, which they were handed to.
            if !directories.isEmpty {
                directoriesHeldForAnswer.append(HeldDirectories(directories: directories, window: front))
            }
            presentQuitPrompt()
            return
        }
        open(directories, in: front)
    }

    /// The question a quit under way waits on, brought forward: the
    /// failed-save prompt, or the unsaved-documents prompt open — and in
    /// the moment between two of those, the window the quit is asking
    /// about, whose prompt comes up over it next.
    private func presentQuitPrompt() {
        if isAskingToQuit {
            failedSaveWindow?.presentPrompts()
        } else if isConfirmingQuit {
            Self.windowToRaise(quitIsOn: quitConfirmingWindow, open: registry.open, isAsking: \.isAsking)?
                .presentPrompts()
        }
    }

    /// Which window a quit that is asking about unsaved documents brings
    /// forward when asked again: the one it is on, if a prompt is open over
    /// it; else any window with one open; else — between two prompts, when
    /// none is — still the one it is on, whose next prompt is about to come
    /// up over it, rather than none. Generic so a test can decide it over
    /// stand-ins for the windows.
    static func windowToRaise<Window: AnyObject>(
        quitIsOn current: Window?, open: [Window], isAsking: (Window) -> Bool
    ) -> Window? {
        if let current, isAsking(current) { return current }
        return open.first(where: isAsking) ?? current
    }

    /// The directories held while a quit asked, opened now that the answer
    /// was to keep working.
    private func openHeldDirectories() {
        let held = directoriesHeldForAnswer
        directoriesHeldForAnswer = []
        guard !isQuitting else { return }
        for entry in held {
            guard let window = entry.window ?? frontWindow else { continue }
            open(entry.directories, in: window)
        }
    }

    /// `directories` as projects in `window`, or in the front one if it has
    /// closed since they were handed over.
    private func open(_ directories: [String], in window: AppWindow) {
        let target = window.isClosed ? frontWindow : window
        target?.workspace.openDirectories(directories)
        if let target { bringToFront(target) }
        present()
    }

    // MARK: - Commands

    /// Close Pane: the model's, and with no project open in the front
    /// window it closes that window, as macOS's ⌘W does — which is quitting
    /// when it is the last (see `AppCommands.actionCommands`).
    func closePane() {
        guard let window = frontWindow else { return }
        if window.workspace.projects.isEmpty {
            close(window)
        } else {
            Command.named(.closePane)?.run(in: window.workspace)
        }
    }

    /// Who is asking to quit, which decides what a failed save does.
    package enum QuitRequest {
        /// The Quit command, the last window's close button, Close Pane with
        /// no project in it: someone is there to ask whether to quit anyway.
        case user
        /// A signal or a timer: nobody to ask, and the process must end. The
        /// reason goes to stderr, where a desktop app's log goes.
        case unattended
    }

    /// Asks about unsaved documents, saves, ends every terminal, then takes
    /// the windows down. Idempotent.
    ///
    /// A `.user` quit asks about each unsaved file and diff of every window
    /// first, window by window, each window brought forward before its
    /// prompts, as a batch close does (`Workspace.confirmClosingUnsaved`):
    /// Cancel on any leaves everything as it was. New on Linux: macOS quits
    /// and loses them. An `.unattended` quit has nobody to ask; it copies each unsaved
    /// buffer aside under the state directory (`UnsavedRecovery`), which
    /// the next launch tells of, and goes on.
    ///
    /// A window already asking when the quit reaches it — its own close,
    /// a tab's — is joined rather than asked again: the quit waits for
    /// those prompts, a close they let through closes that window, and a
    /// Cancel among them is the quit's Cancel too. A second Quit while the
    /// first is asking brings the open prompt forward — or, in the moment
    /// between two prompts, the window the next is for. A window opened
    /// while the quit asks is asked about too, after the others.
    ///
    /// When the save fails, a `.user` quit asks first — quit anyway, or
    /// keep working with every terminal still running — rather than ending
    /// the terminals with the session lost and nothing said. New on Linux:
    /// macOS quits silently whatever the save did. An `.unattended` quit,
    /// or one arriving while that question is open, logs the reason and
    /// quits.
    package func quit(_ request: QuitRequest = .user, relaunching: Bool = false) {
        guard !isQuitting else { return }
        // Asked already: the question in sight again, rather than a Quit
        // that seems to do nothing.
        if request == .user, isAskingToQuit || isConfirmingQuit {
            presentQuitPrompt()
            return
        }
        relaunchesAfterQuit = relaunching
        let unsaved = windows.flatMap { $0.workspace.projects.flatMap(\.unsavedContents) }
        let asking = registry.open.contains(where: \.isAsking)
        guard request == .user, !unsaved.isEmpty || asking else {
            if !unsaved.isEmpty { keepRecoveryCopies(of: unsaved) }
            return saveAndQuit(request)
        }
        isConfirmingQuit = true
        Task { [weak self] in
            guard let self else { return }
            var confirmed = true
            // Read again at each turn: another window takes input while
            // one is asked about, and New Window there opens one the quit
            // must ask about too.
            var visited: [AppWindow] = []
            while let window = windows.first(where: { window in !visited.contains { $0 === window } }) {
                visited.append(window)
                quitConfirmingWindow = window
                // A signal while a prompt was open has quit already, and a
                // joined close that was the last window has too.
                guard !isQuitting, !isAskingToQuit else { break }
                guard !window.isClosed else { continue }
                if window.isAsking {
                    window.presentPrompts()
                    guard await window.untilAnswered() else {
                        confirmed = false
                        break
                    }
                    guard !window.isClosed, !isQuitting else { continue }
                }
                guard window.workspace.projects.contains(where: \.hasUnsavedContent) else { continue }
                // In front, so the prompt names a pane the user can see.
                bringForward(window)
                guard await window.workspace.confirmClosingUnsaved() else {
                    confirmed = false
                    break
                }
            }
            isConfirmingQuit = false
            quitConfirmingWindow = nil
            guard confirmed, !isQuitting, !isAskingToQuit else {
                // Kept working: what a second launch handed over meanwhile
                // opens now — unless the failed-save question of a joined
                // close holds it on, or a signal has quit, which drops it.
                if !isAskingToQuit { openHeldDirectories() }
                return
            }
            saveAndQuit(.user)
            // Quitting drops what a second launch handed over meanwhile;
            // the failed-save question, if the save failed, holds it on.
            if isQuitting { directoriesHeldForAnswer = [] }
        }
    }

    /// Whether a quit's unsaved-documents prompts are open, or it is
    /// waiting on a window's.
    private(set) var isConfirmingQuit = false
    /// The window the quit is asking about, or about to: what a second Quit
    /// brings forward between two prompts.
    private weak var quitConfirmingWindow: AppWindow?

    /// An unattended quit's unsaved documents: nobody can be asked, so each
    /// buffer is copied under the state directory rather than lost, and the
    /// next launch says where (`noteRecoveredCopies`). The log says what
    /// was kept, and what could not be.
    private func keepRecoveryCopies(of unsaved: [PaneContent]) {
        let outcome = UnsavedRecovery.write(
            UnsavedRecovery.documents(of: unsaved), under: UnsavedRecovery.directory(in: paths)
        )
        var lines: [String] = []
        if let set = outcome.set, !outcome.written.isEmpty {
            lines.append("terminal-linux: quitting with unsaved changes; copies kept in \(set.path)")
        }
        for (path, reason) in outcome.skipped {
            lines.append("terminal-linux: quitting without saving \(path): \(reason)")
        }
        FileHandle.standardError.write(Data(lines.map { $0 + "\n" }.joined().utf8))
    }

    /// Tells, once, of copies an earlier quit by signal kept.
    private func noteRecoveredCopies() {
        let sets = UnsavedRecovery.pendingSets(under: UnsavedRecovery.directory(in: paths))
        guard let newest = sets.last else { return }
        // One toast: for one set its folder, for several the folder they
        // are all in.
        let folder = sets.count == 1 ? newest : newest.deletingLastPathComponent()
        windows.first?.window.showToast(AppText.recoveredUnsavedCopies(at: folder.path), timeout: 0)
        sets.forEach(UnsavedRecovery.markShown)
    }

    /// The quit once nothing unsaved stands in its way.
    private func saveAndQuit(_ request: QuitRequest) {
        // One failed-save question at a time; a signal's quit goes ahead
        // whatever it is waiting on.
        guard !isQuitting, request == .unattended || !isAskingToQuit else { return }
        // Order matters: the snapshot reads each terminal's scrollback, so
        // it is taken while they all still run. The windows' states are
        // written with it (`writeWindowStates`).
        if case .failure(let failure) = store.saveOnQuit() {
            switch request {
            case .user:
                askToQuitWithoutSaving(failure)
                return
            case .unattended:
                Self.logQuitWithoutSaving(failure)
            }
        }
        endTerminalsAndWindow()
    }

    /// Whether the failed-save prompt is open. The session it is about is
    /// to stay as it was while it is: a second launch's directories wait.
    private(set) var isAskingToQuit = false
    /// The window the failed-save prompt sits over while it is open.
    private weak var failedSaveWindow: AppWindow?
    private var directoriesHeldForAnswer: [HeldDirectories] = []

    /// A second launch's directories that arrived while a quit was asking
    /// (`open(handedOver:)`), with the window they were for.
    private struct HeldDirectories {
        let directories: [String]
        weak var window: AppWindow?
    }

    private static func logQuitWithoutSaving(_ failure: WorkspaceStore.SaveError) {
        let line = "terminal-linux: quitting, but the session could not be saved: \(reason(failure))\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    private func endTerminalsAndWindow() {
        isQuitting = true
        // First: no request may reach a workspace that is going away.
        automation?.stop()
        agents?.stop()
        // The palettes, and the panels' timers, watchers and Git workers,
        // before the terminals they follow end.
        windows.forEach { $0.stopFollowing() }
        windows.forEach { $0.endTerminals() }
        endRemoteFollowing()
        SettingsWindow.current?.close()
        windows.forEach { $0.window.destroy() }
        if relaunchesAfterQuit { onRelaunch?() }
        onQuit?()
    }

    private func askToQuitWithoutSaving(_ failure: WorkspaceStore.SaveError) {
        isAskingToQuit = true
        let layoutSaved = if case .terminalHistory = failure { true } else { false }
        // Over the window in front when the quit failed, for as long as it
        // is open — wherever focus goes meanwhile.
        failedSaveWindow = frontWindow
        Task { [weak self] in
            guard let self else { return }
            let answer = await Dialogs.confirm(
                parent: failedSaveWindow?.window.window, title: AppText.sessionNotSavedTitle,
                body: AppText.sessionNotSaved(layoutSaved: layoutSaved, reason: Self.reason(failure)),
                buttons: [
                    DialogButton(AppText.keepWorking, role: .cancel, isDefault: true),
                    DialogButton(AppText.quitAnyway, role: .destructive),
                ],
                type: GTK_MESSAGE_WARNING
            )
            isAskingToQuit = false
            failedSaveWindow = nil
            let heldDirectories = directoriesHeldForAnswer
            directoriesHeldForAnswer = []
            // A signal while the question was open has quit already.
            guard !isQuitting else { return }
            if answer == 1 {
                // The terminals ran on while the question was open, and
                // autosave did not: whatever changed meanwhile — a shell
                // exiting, a directory, a notification's reveal — is saved
                // if it can be now. The answer stands either way.
                if case .failure(let failure) = store.saveOnQuit() { Self.logQuitWithoutSaving(failure) }
                endTerminalsAndWindow()
            } else {
                // `saveOnQuit` left autosave stopped, for a quit; staying,
                // the session is saved again at the next change, and the
                // next quit tries the final save again.
                store.startAutosave()
                for held in heldDirectories {
                    guard let window = held.window ?? frontWindow else { continue }
                    open(held.directories, in: window)
                }
            }
        }
    }

    /// The system's reason a save failed, as a sentence for the prompt and
    /// the log.
    static func reason(_ failure: WorkspaceStore.SaveError) -> String {
        switch failure {
        case .snapshot(let error), .terminalHistory(let error): reason(error)
        }
    }

    /// The system's reason for any failed write.
    static func reason(_ error: any Error) -> String {
        // Foundation on Linux describes a bare POSIX error by its number,
        // and a failed file write by the file alone; the C library has the
        // words for the errno underneath.
        if let posix = error as? POSIXError { return String(cString: strerror(posix.code.rawValue)) + "." }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        if let underlying, underlying.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(underlying.code))) + "."
        }
        return error.localizedDescription
    }

    // MARK: - Following the model

    /// Which commands can run — a disabled action lets its key through to
    /// the focused terminal, so this is what keeps idle commands from
    /// eating keys. After any burst of the front window's changes
    /// (`AppWindow`), and whenever another window comes to the front.
    func refreshActions() {
        guard !isQuitting else { return }
        actions.refresh()
    }

    /// The settings' appearance for every terminal, running or not yet
    /// started: the factory applies it to each live surface.
    private func apply(_ terminal: TerminalAppearance) {
        factory.appearance = terminal
        // The editor and the diff draw in the terminal's font and colours.
        editors.appearance = EditorAppearance(terminal)
        applyDiffAppearance()
    }

    /// The diff's font from the terminals', its colours from the shell's,
    /// and the editor's generated style scheme for its syntax colours, so
    /// a file reads the same in both.
    static func diffAppearance(_ appearance: Appearance, schemeID: String?) -> DiffAppearance {
        let font = appearance.terminal.resolvedFont
        return DiffAppearance(
            fontFamily: font.family, fontSize: Double(font.size), colors: appearance.themeColors,
            isDark: appearance.isDark, styleSchemeID: schemeID
        )
    }

    /// After the font, the theme or light and dark changed. The editor's
    /// scheme follows the style manager on its own; read it after.
    func applyDiffAppearance() {
        diffs.appearance = Self.diffAppearance(appearance, schemeID: editors.currentSchemeID)
    }

    private var appliedInterfaceFontSize: Double?
    private var hasNotedSettingsMovedAside = false

    /// An unreadable settings file is moved aside at the first change, which
    /// is when the user hears of it — once.
    private func noteSettingsMovedAside() {
        guard !hasNotedSettingsMovedAside, !isQuitting, let aside = settings.movedAsideFile else { return }
        hasNotedSettingsMovedAside = true
        frontWindow?.window.showToast(AppText.unreadableSettings(preservedAt: aside.path), timeout: 0)
    }

    /// The reason last told for a settings write that failed, nil once one
    /// succeeds.
    private var reportedSettingsSaveFailure: String?

    /// A setting that could not be written still applies to this run, and
    /// would silently revert at the next launch, so the user hears of it —
    /// once per reason, and again after a write that worked, rather than at
    /// every change while the disk stays full. New on Linux: macOS's
    /// defaults have no failure to tell of.
    private func noteSettingsSaveFailure() {
        guard !isQuitting else { return }
        guard let error = settings.lastSaveError else {
            reportedSettingsSaveFailure = nil
            return
        }
        let reason = Self.reason(error)
        guard reason != reportedSettingsSaveFailure else { return }
        reportedSettingsSaveFailure = reason
        frontWindow?.window.showToast(AppText.settingsNotSaved(reason: reason), timeout: 0)
    }

    private func applyInterfaceFont() {
        guard let styleSheets, settings.sidebarFontSize != appliedInterfaceFontSize else { return }
        appliedInterfaceFontSize = settings.sidebarFontSize
        AppStyle.install(on: styleSheets, sidebarFontSize: settings.sidebarFontSize)
    }
}
