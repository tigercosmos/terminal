//
//  TerminalSession.swift
//  TerminalLinux
//
//  Ported in part from terminal/TerminalSession.swift and the
//  `TerminalCommandLifecycle` in terminal/TerminalBackend.swift at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// One terminal in the model: what it is running, what it last reported, and
/// the surface drawing it. The Linux counterpart of the macOS
/// `TerminalSession`, without the view: the surface is created by the app
/// (`PaneSurfaceFactory`) and talks back through `handle(_:)`.
///
/// Mutated only on the main actor, by its own `handle(_:)` and by the
/// `Project` that holds it. Views read the published state.
///
/// The launch plan, the shell's PID, the foreground job's directory and ssh
/// destination, and history capture are in `TerminalSession+Launch.swift`.
/// Where it is on the host it has ssh'd into — the remote root the panels
/// follow — is in `TerminalSession+Remote.swift`.
/// The agent fields macOS keeps here are the agent model's
/// (`AgentModel.AgentSessionState`, keyed by `id`), apart from the agent a
/// snapshot saves (`restoredAgent`).
public final class TerminalSession: nonisolated ObservableObject, nonisolated Identifiable {
    /// Chosen before the shell launches, because the shell's environment
    /// names it (`TERMINAL_SESSION_ID`, the automation token).
    public nonisolated let id: UUID
    /// What to run and where. Fixed for the session's life.
    public let launch: TerminalSessionLaunch
    /// Where the shell starts, resolved once when the session is made:
    /// `launch.workingDirectory`, or home when that is not an existing
    /// directory — a restored snapshot's directory deleted since, or a
    /// Mac's path. What the launch is handed, and what the model reports
    /// until the shell says otherwise, so the snapshot and the panels never
    /// name a directory the shell could not start in.
    public let startingDirectory: String

    /// OSC 0/2, or the shell's name until the first report.
    @Published public private(set) var title: String
    /// The last local directory the shell reported; nil until it reports one.
    /// Never a path on another machine — see `remoteWorkingDirectory`.
    @Published public private(set) var workingDirectory: String?
    /// The host and directory a shell reported from the far end of ssh.
    /// Never resolved on this machine.
    @Published public private(set) var remoteHost: String?
    @Published public private(set) var remoteWorkingDirectory: String?
    @Published public private(set) var commandLifecycle = TerminalCommandLifecycle()
    /// True once the process is gone or the session was terminated.
    @Published public private(set) var hasExited = false
    /// Why the shell could not start, when it could not.
    @Published public private(set) var launchFailure: String?

    /// The agent conversation a snapshot saves for this pane: what a restored
    /// snapshot said it was running, then what the agent model (`AgentModel`)
    /// keeps here — the live conversation while a resumable agent runs,
    /// nothing once it has gone or its resume was declined, as macOS saves
    /// `agentResumeSnapshot`. Without an agent model it is saved again
    /// unchanged. Published, so a change reaches autosave.
    @Published public var restoredAgent: SessionSnapshot.ProjectSnapshot.AgentSnapshot?
    /// The scrollback this session was restored with, or the last one
    /// captured; what a snapshot saves when no fresh capture is asked for, as
    /// on macOS.
    public internal(set) var lastHistorySnapshot: String?

    /// The surface drawing this session; nil without a factory.
    public private(set) var surface: (any TerminalPaneSurface)?
    /// Find state for the find bar. Exists while a surface does.
    public private(set) var find: TerminalFind?
    /// Republishes whether `find` has a query, which turns Find Next (Alt+G)
    /// on: only the change between empty and not, so typing a search does
    /// not re-render every view of the workspace.
    private var findQueryObservation: AnyCancellable?

    /// Called once when the process exits on its own (not after
    /// `terminate()`), so the owning project can drop the pane.
    var onExited: (@MainActor (TerminalSession) -> Void)?
    /// Bell and desktop notifications, routed to `Workspace.alerts`.
    var onAlert: (@MainActor (SessionAlert) -> Void)?

    private var commandStartedAt: UInt64?

    /// What `prepareLaunch(_:)` made, kept so a second call hands back the
    /// same plan and so the private directory can be removed when the
    /// session ends.
    var launchPlan: TerminalLaunchPlan?
    var launchDirectory: URL?
    /// The shell's PID once known; kept after exit, as on macOS, so a late
    /// reader still gets the PID the job had.
    var cachedShellPID: Int32?
    /// Recognizes the foreground job as an ssh client. A seam for tests,
    /// which have no ssh process to point at; the app never changes it.
    var resolveRemoteDestination: @MainActor (Int32) -> RemoteShellDestination? = {
        remoteShellDestination(foregroundPid: $0)
    }
    /// The ssh connection's ports and age, for asking the host which shell is
    /// this terminal's (`RemoteRoot.locate`). A seam for tests, like the one
    /// above. Sendable: it walks `/proc`, so it runs off the main actor.
    var resolveSSHConnection: @Sendable (Int32) -> SSHConnection? = { sshConnection(pid: $0) }
    /// Where this terminal was last established to be on its ssh host, and
    /// whether an enquiry is out; see `remoteRoot(on:)`. Not published: it is
    /// refreshed on the panels' own timer. `remoteLocationRevision` is, and
    /// moves only when the answer does.
    var remoteLocation: RemoteLocation?
    var isLocatingRemote = false
    /// Bumped when the established remote root changes, so the panels that
    /// read `remoteRoot(on:)` re-resolve at once rather than on their next
    /// tick.
    @Published public internal(set) var remoteLocationRevision: UInt = 0

    public init(id: UUID = UUID(), launch: TerminalSessionLaunch = TerminalSessionLaunch()) {
        self.id = id
        self.launch = launch
        startingDirectory = launch.startingDirectory()
        lastHistorySnapshot = launch.restoredHistory
        title = launch.programName
    }

    /// Adopts `surface` and starts find. Called by the project right after
    /// the factory makes it; the project also routes the surface's events,
    /// passing all but focus and split requests on to `handle(_:)`.
    func attach(_ surface: any TerminalPaneSurface) {
        self.surface = surface
        let find = TerminalFind(surface: surface)
        self.find = find
        findQueryObservation = find.$query.map(\.isEmpty).removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// Best-effort local directory: the shell's last report, else the
    /// kernel's view of the shell process, else where it was launched. What a
    /// new tab or split opens in, and what the snapshot saves.
    public var currentDirectoryPath: String {
        if let workingDirectory { return workingDirectory }
        if let pid = shellPID, let path = processWorkingDirectory(pid: pid) {
            return path
        }
        return startingDirectory
    }

    /// The sidebar's short label: the last path component of the directory.
    public var directoryLabel: String? {
        guard let workingDirectory else { return nil }
        let tail = (workingDirectory as NSString).lastPathComponent
        return tail.isEmpty ? nil : tail
    }

    /// Types `text` into the terminal; a trailing newline runs it.
    public func sendCommand(_ text: String) {
        surface?.sendText(text)
    }

    /// Clears screen and scrollback.
    public func clear() {
        surface?.clear()
    }

    /// Ends the process and releases the surface. The session stays readable;
    /// later surface events are ignored. Idempotent.
    ///
    /// The whole job ends, not just the shell: the surface's `close()` hangs
    /// up the shell and the foreground job, each by process group, and kills
    /// what is left 120 ms later — the macOS `beginTeardown`, which the pane
    /// owns on Linux (`TerminalJobTeardown`). The model's part is the PID
    /// file and replay directory, removed here.
    public func terminate() {
        guard !hasExited else { return }
        _ = shellPID // Cached before `hasExited` changes, as on macOS.
        hasExited = true
        surface?.close()
        removeLaunchDirectory()
    }

    // MARK: - Surface events

    /// Applies one event from the surface. Internal: the project routes
    /// focus and split requests itself and passes the rest here.
    func handle(_ event: PaneSurfaceEvent) {
        guard !hasExited else { return }
        switch event {
        case .titleChanged(let title):
            // Shells and agents send the same title again and again; each
            // assignment publishes, and wakes every view of the workspace.
            if !title.isEmpty, title != self.title { self.title = title }
        case .workingDirectoryChanged(let directory):
            apply(directory)
        case .bell:
            onAlert?(.bell(sessionID: id, paneHasFocus: surface?.hasFocus ?? false))
        case .shellIntegration(let event):
            apply(event)
        case .desktopNotification(let title, let body):
            // The same test macOS applies: a notification with nothing to
            // say is not worth interrupting anyone for.
            let message = body.isEmpty ? title : body
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            onAlert?(.notification(sessionID: id, title: title, body: body))
        case .exited:
            hasExited = true
            removeLaunchDirectory()
            onExited?(self)
        case .failedToStart(let message):
            launchFailure = message
        case .findStarted(let needle):
            find?.started(needle: needle)
        case .findEnded:
            find?.ended()
        case .findTotal(let total):
            find?.update(total: total)
        case .findSelected(let selected):
            find?.update(selected: selected)
        case .focusChanged, .requestedSplit, .requestedBrowser:
            // Layout events; the project handles them before this is called.
            break
        case .addressChanged, .loadingChanged, .faviconChanged:
            // A browser's; a terminal reports none.
            break
        }
    }

    /// A local report becomes the working directory. A report naming another
    /// machine is kept apart, so it can never be opened here — but only while
    /// the pane is inside ssh.
    ///
    /// A name that is not this machine's is not enough on its own to believe
    /// the shell is elsewhere. A shell captures its hostname when it starts,
    /// and the machine can be renamed under it (DHCP, `hostnamectl`), so a
    /// mismatch is at least as likely to be this machine under a name it no
    /// longer uses. Taking that for a remote report would freeze a local
    /// shell's directory wherever it was at the rename. Being inside ssh is
    /// the fact that settles it, as on macOS.
    ///
    /// While ssh is in front, no report is local, whatever it says: it comes
    /// from whatever runs on the far end, and believing it would let a
    /// remote program choose the local directory new splits start in. One
    /// naming a host is kept apart as the remote directory — this machine's
    /// own name included, since a hostile server can name it as easily as
    /// its own; what ssh back to this machine costs is panels that reach
    /// these files over ssh rather than directly. One naming no host is
    /// ignored, having no machine to file it under. macOS believes both a
    /// hostless report and one naming this machine even then; this is
    /// stricter on purpose. Outside ssh every report is the shell's, and
    /// local.
    ///
    /// A relative path cannot be resolved from here and is ignored; macOS
    /// stores it but never uses it as a directory either.
    private func apply(_ directory: PaneWorkingDirectory) {
        // The ssh process itself, not `remoteDestination`: an ssh the panels
        // refuse to follow is still ssh in front.
        if foregroundJobPID.flatMap({ resolveRemoteDestination($0) }) != nil {
            if let host = directory.host, !host.isEmpty {
                remoteHost = host
                remoteWorkingDirectory = directory.path
            }
            return
        }
        guard directory.path.hasPrefix("/") else { return }
        remoteHost = nil
        remoteWorkingDirectory = nil
        workingDirectory = directory.path
    }

    private func apply(_ event: PaneShellEvent) {
        var lifecycle = commandLifecycle
        switch event {
        case .promptStart:
            lifecycle.phase = .prompt
        case .commandStart:
            lifecycle.phase = .input
        case .commandExecuting:
            lifecycle.phase = .executing
            commandStartedAt = DispatchTime.now().uptimeNanoseconds
        case .commandFinished(let exitCode):
            let now = DispatchTime.now().uptimeNanoseconds
            lifecycle.phase = .idle
            lifecycle.lastExitCode = exitCode
            lifecycle.lastDurationNanos = commandStartedAt.flatMap { now >= $0 ? now - $0 : nil }
            lifecycle.completionSequence &+= 1
            commandStartedAt = nil
        }
        commandLifecycle = lifecycle
    }
}

/// What a session runs: the macOS `TerminalSession.init` arguments. The app
/// turns it into the pane's `TerminalPaneLaunch` through
/// `TerminalSession.prepareLaunch(_:)`, which adds the environment
/// (`TERMINAL_SESSION_ID`, the CLI variables, `PATH`), the PID file and the
/// history replay.
public nonisolated struct TerminalSessionLaunch: Equatable, Sendable {
    /// Where the shell starts; nil, or a path that is not a directory, means
    /// the home directory.
    public var workingDirectory: String?
    /// An argv to run instead of the login shell; nil runs the shell.
    public var commandArguments: [String]?
    /// Replaces `PATH` for the process when set and not empty.
    public var environmentPath: String?
    /// Scrollback to replay above the first prompt, from a restored snapshot.
    public var restoredHistory: String?

    public init(
        workingDirectory: String? = nil, commandArguments: [String]? = nil,
        environmentPath: String? = nil, restoredHistory: String? = nil
    ) {
        self.workingDirectory = workingDirectory
        self.commandArguments = commandArguments.flatMap { $0.isEmpty ? nil : $0 }
        self.environmentPath = environmentPath
        self.restoredHistory = restoredHistory
    }

    /// The program's name, the title until the shell sets one: the command's
    /// first word, else the login shell — found by the same rule as the
    /// launch (`UserDirectories.loginShell`), so a `$SHELL` that disagrees
    /// with the password database cannot name a shell that is not the one
    /// running.
    public var programName: String {
        let program = commandArguments?.first ?? UserDirectories.loginShell()
        return (program as NSString).lastPathComponent
    }

    /// Where the shell really starts: `workingDirectory` when it is an
    /// existing directory, else `home` — the pane's own rule
    /// (`UserDirectories.existingDirectory`).
    public func startingDirectory(home: String = AppPaths.home()) -> String {
        UserDirectories.existingDirectory(workingDirectory, orHome: home)
    }
}

/// OSC 133 state kept per session for completion notifications, the git
/// refresh after a command, and duration display. The macOS type unchanged.
public nonisolated struct TerminalCommandLifecycle: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case prompt
        case input
        case executing
    }

    public var phase: Phase = .idle
    public var lastExitCode: Int?
    public var lastDurationNanos: UInt64?
    /// Bumped on every finished command, so a consumer can react to two
    /// identical results in a row.
    public var completionSequence: UInt64 = 0

    public init() {}
}

/// Something a session wants the user to notice. The model cannot beep or
/// post a notification; the app subscribes to `Workspace.alerts` and
/// does both — `gtk_widget_error_bell`, and a `GNotification` whose default
/// action reveals the session (`Workspace.revealSession(id:)`).
public nonisolated enum SessionAlert: Equatable, Sendable {
    /// The bell. macOS beeps always and also notifies when the pane is not
    /// focused; `paneHasFocus` lets the app do the same.
    case bell(sessionID: UUID, paneHasFocus: Bool)
    /// OSC 9 / OSC 777, already checked to have something to say.
    case notification(sessionID: UUID, title: String, body: String)
}
