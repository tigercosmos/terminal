//
//  InfoPanel.swift
//  TerminalLinux
//
//  Ported from terminal/RightSidebarView.swift (`InfoPanel`, the Info half
//  of `syncModels`) and terminal/SessionInfoModel.swift (`sync`, `refresh`,
//  `kill`) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import Glibc
import GtkInterop
import ShellInterfaces
import ShellPanels
import TerminalCore
import WorkspaceModel

/// The Info panel: the focused terminal's shell — its current directory and
/// the project directory, the processes running under it with their CPU and
/// memory, and the TCP ports those processes listen on.
///
/// Port of the macOS `InfoPanel` and `SessionInfoModel`. What it does, and
/// where:
/// - **Directories**: the shell's current directory, shown only while it
///   differs from the project directory, and the project directory under a
///   title naming the rule that chose it. Each has Reveal in File Manager
///   (the app's reveal, through `PanelServices`), Open in VS Code when
///   `code` is on `PATH`, and Copy.
/// - **Processes and ports** come from `/proc` (`InfoReader`), where macOS
///   runs `ps` and `lsof`: the shell's descendants breadth-first, and the
///   listening sockets among their descriptors and the shell's. Read off
///   the main thread, on the host's two-second timer while the panel is on
///   screen and the window focused, when a command finishes, and on
///   Refresh — never while hidden, and not at all once the pane is gone.
///   What one read may cost is bounded (`InfoReader`), and a tick of the
///   timer while a read still runs is dropped rather than queued.
/// - **Signals** — Terminate, Force Kill, a port's Kill Process — go only to
///   the process the row showed, still alive and the user's own
///   (`ProcessSignaller`), never to the shell; the list is read again 0.3 s
///   later, as on macOS, so the row goes once the process has.
/// - **Inside ssh** the processes are still this machine's — the ssh
///   client and whatever else runs under the shell — as on macOS; a note
///   says the terminal is on another host, which macOS leaves unsaid.
///
/// Process names, arguments and paths are untrusted and drawn through
/// `UntrustedText`; every action uses the real value.
///
/// Ownership: `widget` owns this panel (attached at init; the host attaches
/// it again on register). The panel holds `services` strongly and its
/// widgets weakly; closures capture it weakly.
///
/// Threading: main actor; the `/proc` reads run detached and hand back their
/// result here.
public final class InfoPanel: Panel {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let kind = RightPanel.info
    public var title: String { PanelKind.title(of: .info) }
    public var iconName: String { PanelKind.iconName(of: .info) }
    /// Processes come and go with no event to say so: polled, as macOS
    /// polls this panel.
    public var wantsPeriodicRefresh: Bool { true }

    public let services: PanelServices

    /// Puts text on the clipboard. The default is the widget's display's
    /// clipboard.
    public var copyText: @MainActor (String) -> Void
    /// Opens an http URL in the browser: the app's URL opening. Unset, a
    /// port has no Open.
    public var openURL: (@MainActor (URL) -> Void)?
    /// Runs a program with these arguments, no shell between: how Open in
    /// VS Code starts `code`. Returns whether it started. Tests replace it.
    public var launch: @MainActor (_ argv: [String]) -> Bool = InfoPanel.spawn
    /// Where `code` is, looked up on `PATH` when the panel comes on screen;
    /// nil hides Open in VS Code. Tests set it.
    var editorPath: String?
    /// The `PATH` the editor is looked up on. Tests set it.
    var searchPath: String? = ProcessInfo.processInfo.environment["PATH"]

    var reader = InfoReader()
    var signaller = ProcessSignaller()
    /// How long after a signal the list is read again: macOS's 0.3 s.
    var rereadDelay: UInt32 = 300

    /// The macOS button's name for the editor, a product name.
    static let editorName = "VS Code"
    static let editorCommand = "code"
    static let actionPrefix = "info"

    // Widgets
    let titleLabel: UnsafeMutablePointer<GtkWidget>
    let subtitleLabel: UnsafeMutablePointer<GtkWidget>
    let refreshButton: UnsafeMutablePointer<GtkWidget>
    let remoteNote: UnsafeMutablePointer<GtkWidget>
    let currentSection: InfoSection
    let currentGroup = InfoDirectoryGroup()
    let projectSection: InfoSection
    let projectGroup = InfoDirectoryGroup()
    let processSection: InfoSection
    let processList: UnsafeMutablePointer<GtkWidget>
    let noProcesses: UnsafeMutablePointer<GtkWidget>
    /// Under the list while the poll stopped short of the whole tree.
    let moreProcesses: UnsafeMutablePointer<GtkWidget>
    let portSection: InfoSection
    let portList: UnsafeMutablePointer<GtkWidget>
    let noPorts: UnsafeMutablePointer<GtkWidget>
    /// Under the list while some descriptors went unread.
    let morePorts: UnsafeMutablePointer<GtkWidget>
    private(set) var actions: ActionTable!

    // State
    public private(set) var location: PanelLocation?
    public private(set) var isActive = false
    private(set) var isClosed = false
    /// What the rows show now.
    private(set) var snapshot = InfoSnapshot.empty
    private var samples = InfoReadState()
    /// The shell the panel reads under; 0 for none.
    private(set) var shellPID: pid_t = 0
    /// The session that shell is the location's, which the PID alone does
    /// not tell: a shell that exits gives its PID back, and another pane's
    /// new shell can be handed it.
    private var shellSession: UUID?
    /// When that shell started, once a read has seen it: a later read that
    /// finds another start time at the PID found another process there,
    /// the followed shell gone.
    private var shellStart: UInt64?
    /// Moves whenever the panel follows another shell — another session, or
    /// another PID — so a read that finishes afterwards is dropped rather
    /// than shown for the shell it was not of: macOS's
    /// `guard self.shellPid == pid`, which the PID alone does not make
    /// safe.
    private(set) var followGeneration = 0
    /// The followed shell as last resolved (`resolveFollowedShell`), at the
    /// start of each refresh: one workspace search and ssh lookup serves the
    /// header and the read, rather than one each — and one more at every
    /// render a finished read makes.
    private var followed: FollowedShell?
    private var isReading = false
    /// Another read was asked for while one ran.
    private var readAgain = false
    /// Counts reads started, for tests and measurement.
    private(set) var readCount = 0
    /// Called on the reading thread once a read is done, before it is
    /// handed to the main actor: lets a test hold it there while the panel
    /// moves.
    var readFinished: (@Sendable () -> Void)?
    private var processRows: [ProcessIdentity: InfoProcessRow] = [:]
    private var portRows: [String: InfoPortRow] = [:]
    /// The menu's target while one is open.
    var menuTarget: InfoTarget?
    var menuSerial = 0
    private var reread: GLibTimeout?

    public init(services: PanelServices) {
        self.services = services
        InfoStyle.sheet.installOnce()

        let icon = gtk_image_new_from_icon_name("dialog-information-symbolic")!
        Widgets.addClasses(icon, [InfoStyle.headerIcon])
        titleLabel = Widgets.label("", classes: [InfoStyle.title])
        subtitleLabel = Widgets.label("", classes: [InfoStyle.subtitle, CSSClass.numeric])
        let titles = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [titleLabel, subtitleLabel])
        gtk_widget_set_hexpand(titles, 1)
        gtk_widget_set_valign(titles, GTK_ALIGN_CENTER)
        refreshButton = Widgets.button(
            icon: "view-refresh-symbolic", tooltip: InfoText.refresh, accessibleLabel: InfoText.refresh,
            classes: [CSSClass.flat, InfoStyle.headerButton]
        ) {}
        gtk_widget_set_valign(refreshButton, GTK_ALIGN_CENTER)
        let header = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [icon, titles, refreshButton], classes: [InfoStyle.header])

        remoteNote = Widgets.label("", classes: [InfoStyle.note], wraps: true)
        gtk_widget_set_visible(remoteNote, 0)

        currentSection = InfoSection(body: currentGroup.widget)
        projectSection = InfoSection(body: projectGroup.widget)

        processList = Self.makeList()
        noProcesses = Widgets.label(InfoText.noProcesses, classes: [InfoStyle.empty])
        moreProcesses = Widgets.label(InfoText.moreProcesses, classes: [InfoStyle.empty], wraps: true)
        processSection = InfoSection(body: Widgets.box(GTK_ORIENTATION_VERTICAL, [processList, noProcesses, moreProcesses]))
        portList = Self.makeList()
        gtk_list_box_set_activate_on_single_click(terminal_gtk_list_box(portList), 1)
        noPorts = Widgets.label(InfoText.noPorts, classes: [InfoStyle.empty])
        morePorts = Widgets.label(InfoText.morePorts, classes: [InfoStyle.empty], wraps: true)
        portSection = InfoSection(body: Widgets.box(GTK_ORIENTATION_VERTICAL, [portList, noPorts, morePorts]))

        let content = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [
            currentSection.header, currentSection.body, projectSection.header, projectSection.body,
            processSection.header, processSection.body, portSection.header, portSection.body,
        ], classes: [InfoStyle.content])
        let scrolled = Widgets.scrolled(content)
        gtk_widget_set_vexpand(scrolled, 1)
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [header, remoteNote, scrolled], classes: [InfoStyle.panel])

        let workspace = services.workspace
        followedShell = { location in
            Self.session(at: location, in: workspace).map {
                FollowedShell(pid: $0.shellPID ?? 0, remoteHost: $0.remoteDestination?.host)
            }
        }
        copyText = { _ in }
        copyText = { [weak self] text in
            guard let self else { return }
            gdk_clipboard_set_text(gtk_widget_get_clipboard(self.widget), text)
        }

        currentGroup.panel = self
        projectGroup.panel = self
        Ownership.attach(self, to: widget)
        connectSignals()
        actions = ActionTable.installLocal(makeActions(), on: widget, prefix: Self.actionPrefix)
        render()
    }

    private static func makeList() -> UnsafeMutablePointer<GtkWidget> {
        let list = gtk_list_box_new()!
        gtk_list_box_set_selection_mode(terminal_gtk_list_box(list), GTK_SELECTION_NONE)
        Widgets.addClasses(list, [InfoStyle.list])
        return list
    }

    private func connectSignals() {
        GObjectSignal.connect(refreshButton, "clicked") { [weak self] in self?.refreshNow() }
        GObjectSignal.onObject(portList, "row-activated") { [weak self] row in
            guard let self, let row, let item = Ownership.controller(of: row, as: InfoPortRow.self) else { return }
            self.open(item.port)
        }
        GObjectSignal.connect(widget, "destroy") { [weak self] in self?.workspaceWillClose() }
    }

    // MARK: - Panel

    public func follow(_ location: PanelLocation?) {
        guard !isClosed else { return }
        self.location = location
        guard isActive else { return }
        resolveFollowedShell()
        render()
        refreshNow(resolvingShell: false)
    }

    public func setActive(_ isActive: Bool) {
        guard !isClosed, isActive != self.isActive else { return }
        self.isActive = isActive
        if isActive {
            editorPath = Self.executable(named: Self.editorCommand, onPath: searchPath)
            resolveFollowedShell()
            render()
            refreshNow(resolvingShell: false)
        } else {
            cancelReread()
        }
    }

    public func refresh(_ reason: PanelRefreshReason) {
        guard !isClosed, isActive else { return }
        // The directories can move without a new location — the shell's
        // directory before its first report — so they are re-rendered too.
        resolveFollowedShell()
        render()
        refreshNow(queueing: reason != .periodic, resolvingShell: false)
    }

    public func workspaceWillClose() {
        guard !isClosed else { return }
        isClosed = true
        cancelReread()
    }

    // MARK: - Reading

    /// The shell of the terminal `location` names, while it runs: its PID,
    /// and the host its ssh is connected to while it is inside one. Tests
    /// replace it, since a check's panel follows no real terminal.
    var followedShell: @MainActor (PanelLocation) -> FollowedShell? = { _ in nil }

    /// The session `location` came from, while it is open and running —
    /// what `PanelServices.followedSession` finds, for the location this
    /// panel was last given.
    static func session(at location: PanelLocation, in workspace: Workspace) -> TerminalSession? {
        let session = workspace.projects.first { $0.id == location.projectID }?.sessions.first { $0.id == location.sessionID }
        guard let session, !session.hasExited else { return nil }
        return session
    }

    /// Resolves the followed shell for the refresh starting now.
    private func resolveFollowedShell() {
        followed = location.flatMap(followedShell)
    }

    /// Reads the processes and ports under the shell now, off the main
    /// thread. A read asked for while one runs runs once it is done, unless
    /// `queueing` is false — the periodic poll's. Without `resolvingShell`
    /// the caller has just resolved the shell itself.
    func refreshNow(queueing: Bool = true, resolvingShell: Bool = true) {
        guard !isClosed, isActive else { return }
        if resolvingShell { resolveFollowedShell() }
        let pid = followed?.pid ?? 0
        let session = pid > 1 ? location?.sessionID : nil
        if pid != shellPID || session != shellSession {
            shellPID = pid
            shellSession = session
            shellStart = nil
            samples = InfoReadState()
            followGeneration += 1
        }
        guard pid > 1 else {
            apply(.empty, samples: InfoReadState())
            return
        }
        guard !isReading else {
            // The timer's next tick is no reason to read again at once: a
            // read that takes longer than the interval would otherwise be
            // followed by another and another, and the worker never rest.
            // Anything else — a new location, a finished command, Refresh,
            // the re-read after a signal — is worth one more read.
            if queueing { readAgain = true }
            return
        }
        isReading = true
        readCount += 1
        let reader = reader
        let previous = samples
        let generation = followGeneration
        let finished = readFinished
        Task { [weak self] in
            let (snapshot, samples) = await Task.detached(priority: .utility) {
                let read = reader.read(shellPID: pid, previous: previous)
                finished?()
                return read
            }.value
            guard let self else { return }
            isReading = false
            // The panel may have moved to another shell, or closed, while
            // the read ran.
            if !isClosed, isActive, generation == followGeneration {
                if let shellStart, snapshot.shellStart != shellStart {
                    // The PID is another process's now: the shell followed
                    // is gone, and nothing under it is listed.
                    apply(.empty, samples: InfoReadState())
                } else {
                    if let start = snapshot.shellStart { shellStart = start }
                    apply(snapshot, samples: samples)
                }
            }
            if readAgain {
                readAgain = false
                refreshNow()
            }
        }
    }

    /// Waits for the reads asked for so far to land: for tests, which
    /// cannot wait on the main loop otherwise.
    func settled() async {
        while isReading || readAgain {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func apply(_ snapshot: InfoSnapshot, samples: InfoReadState) {
        self.samples = samples
        guard snapshot != self.snapshot else { return }
        self.snapshot = snapshot
        render()
    }

    // MARK: - Rendering

    /// Pushes the location and the last read into the widgets.
    func render() {
        renderHeader()
        renderDirectories()
        renderProcesses()
        renderPorts()
        actions?.refresh()
    }

    private func renderHeader() {
        let name = snapshot.shellName.isEmpty ? InfoText.session : UntrustedText.singleLine(snapshot.shellName)
        setLabel(titleLabel, name)
        // macOS writes "pid 1234" verbatim, untranslated.
        setLabel(subtitleLabel, snapshot.shellPID > 0 ? "pid \(snapshot.shellPID)" : "")
        gtk_widget_set_visible(subtitleLabel, snapshot.shellPID > 0 ? 1 : 0)
        if let host = remoteHost {
            setLabel(remoteNote, InfoText.remoteSession(host: UntrustedText.singleLine(host)))
            gtk_widget_set_visible(remoteNote, 1)
        } else {
            gtk_widget_set_visible(remoteNote, 0)
        }
    }

    /// The host the terminal's ssh is connected to, while it is.
    var remoteHost: String? {
        guard isActive, location != nil else { return nil }
        return followed?.remoteHost
    }

    private func renderDirectories() {
        let (current, project) = directories
        let canReveal = services.canReveal
        let hasEditor = editorPath != nil
        currentSection.set(title: InfoText.currentDirectory, count: nil)
        currentGroup.update(path: current, canReveal: canReveal, hasEditor: hasEditor)
        // Hidden while the shell sits at the project directory: it earns its
        // row once the two differ, as on macOS.
        currentSection.setVisible(!current.isEmpty && current != project)
        projectSection.set(title: projectDirectoryTitle, count: nil, help: InfoText.projectDirectoryHelp)
        projectGroup.update(path: project, canReveal: canReveal, hasEditor: hasEditor)
        projectSection.setVisible(!project.isEmpty)
    }

    /// The shell's directory and the project directory on this machine.
    /// While the panels follow the terminal onto another host the location's
    /// root is there, so the project directory is resolved here again, as
    /// macOS's `syncModels` hands Info the local root whatever the others
    /// follow.
    var directories: (current: String, project: String) {
        guard let location else { return ("", "") }
        if let path = location.localPath { return (location.shellDirectory, path) }
        guard let project = services.workspace.projects.first(where: { $0.id == location.projectID }),
              let session = Self.session(at: location, in: services.workspace)
        else { return (location.shellDirectory, "") }
        let (root, _) = project.panelRoot(
            followingSessionAt: session.currentDirectoryPath, foregroundAt: session.foregroundDirectoryPath
        )
        return (location.shellDirectory, root)
    }

    /// Names the rule behind the project directory, as macOS's title does.
    var projectDirectoryTitle: String {
        switch location?.source ?? .shell {
        case .pinned: InfoText.projectDirectory
        case .shell: InfoText.projectDirectoryAuto
        case .foreground(let isWorktree): isWorktree ? InfoText.projectDirectoryWorktree : InfoText.projectDirectoryJob
        }
    }

    private func renderProcesses() {
        let processes = snapshot.processes
        processSection.set(title: InfoText.processes, count: processes.count)
        gtk_widget_set_visible(processList, processes.isEmpty ? 0 : 1)
        gtk_widget_set_visible(noProcesses, processes.isEmpty ? 1 : 0)
        gtk_widget_set_visible(moreProcesses, snapshot.listsEveryProcess ? 0 : 1)
        var rows: [UnsafeMutablePointer<GtkWidget>] = []
        var kept: [ProcessIdentity: InfoProcessRow] = [:]
        for process in processes {
            let row = processRows[process.identity] ?? InfoProcessRow(process, panel: self)
            row.update(process)
            kept[process.identity] = row
            rows.append(row.row)
        }
        for (identity, row) in processRows where kept[identity] == nil {
            gtk_list_box_remove(terminal_gtk_list_box(processList), row.row)
        }
        processRows = kept
        Self.arrange(rows, in: processList)
    }

    private func renderPorts() {
        let ports = snapshot.ports
        portSection.set(title: InfoText.ports, count: ports.count)
        gtk_widget_set_visible(portList, ports.isEmpty ? 0 : 1)
        // "None" only when every descriptor and the whole of the machine's
        // TCP tables were read; otherwise the note, saying which fell short.
        let isWhole = snapshot.listsEveryPort && snapshot.readEveryConnection
        gtk_widget_set_visible(noPorts, ports.isEmpty && isWhole ? 1 : 0)
        gtk_widget_set_visible(morePorts, isWhole ? 0 : 1)
        if !isWhole { setLabel(morePorts, snapshot.listsEveryPort ? InfoText.moreConnections : InfoText.morePorts) }
        var rows: [UnsafeMutablePointer<GtkWidget>] = []
        var kept: [String: InfoPortRow] = [:]
        for port in ports {
            let key = "\(port.owner.pid):\(port.owner.startTicks):\(port.port)"
            let row = portRows[key] ?? InfoPortRow(port, panel: self)
            row.update(port)
            kept[key] = row
            rows.append(row.row)
        }
        for (key, row) in portRows where kept[key] == nil {
            gtk_list_box_remove(terminal_gtk_list_box(portList), row.row)
        }
        portRows = kept
        Self.arrange(rows, in: portList)
    }

    /// Puts `rows` in `list` in this order, moving only the ones out of
    /// place, so a row keeps focus and hover across a poll.
    private static func arrange(_ rows: [UnsafeMutablePointer<GtkWidget>], in list: UnsafeMutablePointer<GtkWidget>) {
        let box = terminal_gtk_list_box(list)
        for (index, row) in rows.enumerated() {
            if gtk_widget_get_parent(row) == list {
                guard gtk_list_box_row_get_index(terminal_gtk_list_box_row(row)) != Int32(index) else { continue }
                // Held across the move: the list holds the only reference.
                g_object_ref(row)
                gtk_list_box_remove(box, row)
                gtk_list_box_insert(box, row, Int32(index))
                g_object_unref(row)
            } else {
                gtk_list_box_insert(box, row, Int32(index))
            }
        }
    }

    private func setLabel(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String) {
        let current = gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) }
        if current != text { gtk_label_set_text(terminal_gtk_label(label), text) }
    }

    // MARK: - Acting

    /// Whether a row may offer Terminate and Force Kill: the user's own
    /// process, and not the shell (which is never listed) or init.
    func canSignal(_ process: InfoProcess) -> Bool {
        process.isOwned && process.pid > 1 && process.pid != snapshot.shellPID
    }

    func canSignal(_ port: InfoPort) -> Bool {
        !port.isShell && port.pid > 1 && port.pid != snapshot.shellPID
    }

    /// SIGTERM, or SIGKILL when `force`, to the process the row showed; then
    /// the list again shortly, so the row goes once the process has.
    func signal(_ process: InfoProcess, force: Bool) {
        guard canSignal(process) else { return }
        send(force ? SIGKILL : SIGTERM, to: process.identity, name: process.name)
    }

    func kill(_ port: InfoPort) {
        guard canSignal(port) else { return }
        send(SIGTERM, to: port.owner, name: port.processName)
    }

    private func send(_ signal: Int32, to target: ProcessIdentity, name: String) {
        let shown = UntrustedText.singleLine(name)
        switch signaller.signal(target, signal, sparing: snapshot.shellPID) {
        case .success:
            break
        case .failure(.gone):
            services.showToast(InfoText.exited(shown))
        case .failure(.notOwned):
            services.showToast(InfoText.notOwned(shown))
        case .failure(.failed(let step, let error)):
            services.showToast(InfoText.signalFailed(shown, at: step, reason: String(cString: strerror(error))))
        case .failure(.notOffered):
            return
        }
        scheduleReread()
    }

    private func scheduleReread() {
        cancelReread()
        reread = GLibTimeout.once(after: rereadDelay) { [weak self] in
            self?.reread = nil
            self?.refreshNow()
        }
    }

    private func cancelReread() {
        reread?.cancel()
        reread = nil
    }

    func open(_ port: InfoPort) {
        guard let url = port.url else { return }
        openURL?(url)
    }

    func reveal(_ directory: LocalFile) {
        guard !directory.path.isEmpty else { return }
        services.reveal(directory)
    }

    /// Opens `directory` in VS Code: `code` from `PATH` with the path as its
    /// one argument, no shell between. Only an absolute path, which no
    /// program can take for an option; only one on this machine, which is
    /// where `code` runs.
    func openInEditor(_ directory: LocalFile) {
        guard let editorPath, directory.path.hasPrefix("/") else { return }
        _ = launch([editorPath, directory.path])
    }

    /// The first `name` on `path` that is an executable file; relative
    /// entries are skipped, so a `.` on `PATH` cannot pick a program out of
    /// whatever directory the app was started in.
    static func executable(named name: String, onPath path: String?) -> String? {
        for directory in (path ?? "").split(separator: ":") where directory.hasPrefix("/") {
            let candidate = "\(directory)/\(name)"
            var info = stat()
            guard stat(candidate, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(candidate, X_OK) == 0 else { continue }
            return candidate
        }
        return nil
    }

    /// `g_spawn_async` with `argv` as it is: no shell, no `PATH` search, the
    /// child reaped by GLib, its output dropped.
    static func spawn(_ argv: [String]) -> Bool {
        guard !argv.isEmpty else { return false }
        let copies = argv.map { strdup($0) }
        defer { copies.forEach { free($0) } }
        var array: [UnsafeMutablePointer<gchar>?] = copies + [nil]
        var error: UnsafeMutablePointer<GError>?
        let flags = GSpawnFlags(rawValue: G_SPAWN_STDOUT_TO_DEV_NULL.rawValue | G_SPAWN_STDERR_TO_DEV_NULL.rawValue)
        let started = array.withUnsafeMutableBufferPointer { words in
            ChildProcessSignals.spawning { g_spawn_async(nil, words.baseAddress, nil, flags, nil, nil, nil, &error) != 0 }
        }
        if let error { g_error_free(error) }
        return started
    }
}

/// The terminal's shell as the panel reads it.
struct FollowedShell: Equatable {
    var pid: pid_t
    var remoteHost: String?
}

/// What a menu acts on.
enum InfoTarget {
    case process(InfoProcess)
    case port(InfoPort)
    case directory(String)
}
