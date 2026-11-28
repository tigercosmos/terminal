//
//  PanelInterfaces.swift
//  TerminalLinux
//
//  The panel contract of terminal/RightSidebarView.swift (`syncModels`, the
//  closures each panel is built with) at c8401e4.
//

import Foundation
import ShellInterfaces
import TerminalCore
import TerminalSurface
import WorkspaceModel

// What the right-hand panels and their host agree on. The Files, Git and
// Compare panels are separate modules that import this one and nothing of
// one another's; each is a `Panel` the app registers with the `PanelHost`.
// The host decides when a panel is shown, what directory it follows and when
// it should refresh; the panel decides what to show there; `PanelServices`
// is everything a panel asks of the rest of the app.

// MARK: - The panel

/// One right-hand panel: Files, Git, Compare or Info.
///
/// The host calls, in this order: `follow(_:)` with where to look, then
/// `setActive(true)` when the panel comes on screen; `follow(_:)` again
/// whenever that changes, and `refresh(_:)` whenever something may have
/// changed on disk without moving it; `setActive(false)` when it goes off
/// screen; and `workspaceWillClose()` once, at quit. A panel never asks the
/// workspace where to look itself — the host resolves that once for every
/// panel (`PanelLocation`), as macOS's `syncModels` does.
///
/// While inactive a panel is not told about moves or refreshes unless it
/// asks to be (`followsWhileHidden`), and on activation it is told the
/// current location first if that moved meanwhile. That keeps a hidden panel
/// from reading anything: macOS drops the hidden sidebar's models outright.
///
/// Ownership: the host keeps each registered panel strongly for the life of
/// the host (and attaches it to its widget, as `ShellView` asks), and puts
/// `widget` in its own stack. A panel holds the `PanelServices` it was given
/// strongly and the host not at all. Main actor throughout.
public protocol Panel: ShellView {
    /// Which panel this is: the model's `RightPanel` value, which the
    /// switcher, the toggle commands and the session snapshot name it by.
    /// Fixed for the panel's life.
    var kind: RightPanel { get }
    /// The switcher's label, localized: "Files", "Git", "Compare", "Info".
    /// `PanelKind.title(of:)` has the macOS text for each.
    var title: String { get }
    /// A symbolic icon name from the icon theme, for the switcher.
    /// `PanelKind.iconName(of:)` has the default for each.
    var iconName: String { get }

    /// True for a panel whose model must stay current while the panel is
    /// hidden — the Git model, which the bottom toolbar shows whether or not
    /// the Git panel is open (macOS keeps it in the window for that reason).
    /// Such a panel gets `follow(_:)` and `refresh(_:)` while inactive too;
    /// `.periodic` still only while active. Read on every delivery, so it may
    /// change. Default false.
    var followsWhileHidden: Bool { get }
    /// Whether the panel wants `refresh(.periodic)` every
    /// `PanelHost.pollInterval` while active and the window is focused: true
    /// for Files and Info, which have no events to refresh on; for Git and
    /// Compare only while the location is on another machine, where no
    /// command completes to refresh them (macOS's `pollsSelectedPanel`).
    /// Read at every tick, so it may change. Default false.
    var wantsPeriodicRefresh: Bool { get }

    /// Where to look now: the directory, the rule that chose it, and the
    /// session it came from. Nil when there is nothing to follow — no project
    /// open, or a project with no terminal. Called only when the location
    /// differs from the last one this panel was given, so a panel may treat
    /// every call as a move; macOS's models re-check anyway (`sync(root:)`
    /// is cheap when nothing moved), and so may a panel.
    func follow(_ location: PanelLocation?)
    /// The panel came on screen (true) — the right sidebar is open and this
    /// panel is selected — or left it (false). Start and stop timers,
    /// watchers and listings here. Called only on a change.
    func setActive(_ isActive: Bool)
    /// Something may have changed under the current location; re-read it.
    /// Never called with a new location — that is `follow(_:)`, which comes
    /// first when both happen at once. Default does nothing.
    func refresh(_ reason: PanelRefreshReason)
    /// The workspace is going away (the app is quitting): release what
    /// outlives a widget — background work, an ssh control connection, a
    /// file watcher. Called once, after `setActive(false)`; the panel gets no
    /// further calls. Default does nothing.
    func workspaceWillClose()
}

public extension Panel {
    var followsWhileHidden: Bool { false }
    var wantsPeriodicRefresh: Bool { false }
    func refresh(_ reason: PanelRefreshReason) {}
    func workspaceWillClose() {}
}

/// Why a panel is asked to refresh. Mirrors the triggers of macOS's
/// `syncModels`; `polling` there is `.periodic` here.
public enum PanelRefreshReason: Equatable, Sendable {
    /// A command finished in one of the selected project's terminals (OSC
    /// 133), in any pane — every terminal of the project can change the same
    /// repository. What keeps Git and Compare current for a local repository.
    case commandFinished
    /// The window became active again: whatever happened outside the app
    /// meanwhile is worth a look.
    case windowActivated
    /// The host's timer, every `PanelHost.pollInterval`, only for a panel
    /// that wants it (`wantsPeriodicRefresh`). The TerminalCore models'
    /// `sync(root:polling: true)` is meant for exactly this.
    case periodic
    /// Someone asked for it: `PanelHost.refresh()`, from the app or another
    /// panel (a commit in the Git panel that the Files badges should show).
    case requested
}

// MARK: - Where a panel looks

/// What the panels follow: the directory the model resolves for the focused
/// terminal, and why.
///
/// Resolved by the host from the selected project's selected session with
/// `Project.panelRoot(followingSessionAt:foregroundAt:)`: the pinned
/// project directory when there is one, else the repository the terminal's
/// foreground job moved to (an agent's worktree), else the closest
/// repository around the shell's directory, else that directory itself.
///
/// Not named `PanelRoot` because TerminalCore has that already — the
/// `.local` / `.remote` enum this carries as `root`, and what
/// `GitStatusModel.sync(root:)`, `GitCompareModel.sync(root:)` and
/// `FileTreeModel` take — and both modules are imported side by side.
public struct PanelLocation: Equatable {
    /// Where to look: `.local(path)`, or `.remote(root, destination)` while
    /// the terminal is inside ssh and the panels follow it to that host, as
    /// macOS's do (`PanelHost.resolveRemoteRoot`, which the app sets). Never
    /// remote while the project is pinned — a pin is an explicit choice about
    /// what these panels show, and it is on this machine.
    public var root: PanelRoot
    /// Which rule chose `root`, for the Files header's badge ("worktree",
    /// "job"). Describes the local resolution even when `root` is remote.
    public var source: Project.PanelRootSource
    /// The shell's own directory on this machine, which `root` may be above
    /// (the repository's top) or beside (an agent's worktree). What Info
    /// shows as the current directory.
    public var shellDirectory: String
    /// The project and the terminal the location was resolved from.
    /// `PanelServices.followedSession` finds the session again.
    public var projectID: UUID
    public var sessionID: UUID

    public init(
        root: PanelRoot, source: Project.PanelRootSource, shellDirectory: String,
        projectID: UUID, sessionID: UUID
    ) {
        self.root = root
        self.source = source
        self.shellDirectory = shellDirectory
        self.projectID = projectID
        self.sessionID = sessionID
    }

    /// The root on this machine, or nil when it is on another one.
    public var localPath: String? {
        if case .local(let path) = root { return path }
        return nil
    }

    /// `path`, found under the root, on the root's machine: what a panel
    /// hands `PanelServices` for a file it shows.
    public func file(atPath path: String) -> LocatedFile {
        root.file(atPath: path)
    }

    /// The ssh connection the root is behind, or nil when it is local.
    public var remote: RemoteShellDestination? { root.remote }

    /// The root as TerminalCore's git helpers take it.
    public var gitDirectory: GitDirectory {
        switch root {
        case .local(let path): GitDirectory(path)
        case .remote(let remoteRoot, let destination):
            GitDirectory(remoteRoot.locatedPath ?? ".", on: destination)
        }
    }
}

// MARK: - What a panel asks of the shell

/// Where `PanelServices.openFile` puts a file.
public enum PanelFilePlacement: Equatable, Sendable {
    /// A tab of its own, or the tab already showing it (macOS "Open").
    case tab
    /// A pane beside the focused one in the current tab (macOS "Open to the
    /// Side"); a tab when the current tab cannot be split.
    case side
}

/// A side-by-side comparison to open: a Git panel diff, or a file against
/// the revision picked in the Compare panel. The app opens a `.compare` pane
/// for `.revision` sides and a `.diff` pane for the rest, reusing one that
/// already shows the same file and sides — macOS's `openDiff`,
/// `openCommitDiff` and `openCompare` in one request.
public struct PanelComparison: Equatable {
    /// The repository's top directory, and the machine it is on.
    public var repository: GitDirectory
    /// Repository-relative path of the file.
    public var path: String
    /// The path before a rename, for a renamed file.
    public var origPath: String?
    /// What the two columns read: `.unstaged`, `.staged` and `.untracked`
    /// from the Git panel's lists, `.commit` from a recent commit's files,
    /// `.revision` from the Compare panel.
    public var sides: CompareSides

    public init(repository: GitDirectory, path: String, origPath: String? = nil, sides: CompareSides) {
        self.repository = repository
        self.path = path
        self.origPath = origPath
        self.sides = sides
    }

    /// Whether this opens as a `.compare` pane rather than a `.diff`.
    public var isRevisionCompare: Bool {
        if case .revision = sides { return true }
        return false
    }
}

/// A question before something that cannot be undone — discarding changes,
/// reverting a file, moving a file to the trash. Shown verbatim, never as
/// markup: the body usually names a file.
public struct PanelConfirmation: Equatable {
    public var title: String
    public var body: String
    /// The destructive button: "Discard Changes", "Revert", "Move to Trash".
    public var confirmLabel: String
    /// Defaults to the localized "Cancel".
    public var cancelLabel: String?

    public init(title: String, body: String, confirmLabel: String, cancelLabel: String? = nil) {
        self.title = title
        self.body = body
        self.confirmLabel = confirmLabel
        self.cancelLabel = cancelLabel
    }
}

/// Everything a panel asks of the rest of the app. One per host, handed to
/// each panel at construction (`PanelHost.services`); the app fills in the
/// closures once its own pieces exist.
///
/// A closure left nil means the feature is not there yet: the matching
/// method returns false and does nothing, so a panel can grey out a menu
/// item with `canOpenFiles` and the like instead of offering what would do
/// nothing. The terminal ones (`changeDirectory`, `insertInTerminal`) and
/// `confirm` work out of the box; the app may replace `confirm`, and tests
/// must, since a check never puts a dialog on a display.
///
/// Ownership: the host owns this; panels hold it strongly. It holds the
/// workspace strongly (the app owns both, and the workspace never refers
/// back) and the host weakly. Main actor.
public final class PanelServices {
    public let workspace: Workspace

    /// Opens a file in the selected project, on its machine — the panel's
    /// model says which (`FileTreeModel.file(atPath:)`,
    /// `GitStatusModel.file(for:)`, `PanelLocation.file(atPath:)`). Set by
    /// the app; nil in tests that build a panel without it.
    public var openFileHandler: (@MainActor (_ file: LocatedFile, _ placement: PanelFilePlacement) -> Void)?
    /// Opens a diff or comparison in the selected project. Set by the app;
    /// nil in tests that build a panel without it.
    public var openComparisonHandler: (@MainActor (PanelComparison) -> Void)?
    /// Shows a file on this machine in the desktop's file manager, selected
    /// (`org.freedesktop.FileManager1.ShowItems`). Never opens the file.
    /// A `LocalFile`, so a remote row cannot be passed: its path would
    /// select whatever this machine has there.
    public var revealHandler: (@MainActor (_ file: LocalFile) -> Void)?
    /// Opens a file on this machine with the desktop's default application.
    /// The app asks the user first whenever the file could run something: a
    /// file name is untrusted, and the desktop's default for it might be an
    /// interpreter.
    public var openExternallyHandler: (@MainActor (_ file: LocalFile) -> Void)?
    /// Shows a short message over the panes (an `AdwToast`). Plain text: the
    /// app escapes it, so a file name in it cannot restyle the toast.
    public var toastHandler: (@MainActor (_ message: String) -> Void)?
    /// Asks before something destructive; true to go ahead. The default is a
    /// `GtkMessageDialog` over the host's window with Cancel as the default
    /// answer; tests replace it.
    public var confirmHandler: @MainActor (PanelConfirmation) async -> Bool

    weak var host: PanelHost?

    /// The host makes the app's one; a panel's own tests may make another,
    /// which has no location (and so no terminal) until a host owns it.
    public init(workspace: Workspace) {
        self.workspace = workspace
        confirmHandler = { _ in false }
        confirmHandler = { [weak self] confirmation in
            await self?.presentConfirmation(confirmation) ?? false
        }
    }

    // MARK: Asking

    public var canOpenFiles: Bool { openFileHandler != nil }
    public var canOpenComparisons: Bool { openComparisonHandler != nil }
    public var canReveal: Bool { revealHandler != nil }
    public var canOpenExternally: Bool { openExternallyHandler != nil }

    @discardableResult
    public func openFile(_ file: LocatedFile, placement: PanelFilePlacement = .tab) -> Bool {
        guard let openFileHandler else { return false }
        openFileHandler(file, placement)
        return true
    }

    @discardableResult
    public func openComparison(_ comparison: PanelComparison) -> Bool {
        guard let openComparisonHandler else { return false }
        openComparisonHandler(comparison)
        return true
    }

    @discardableResult
    public func reveal(_ file: LocalFile) -> Bool {
        guard let revealHandler else { return false }
        revealHandler(file)
        return true
    }

    @discardableResult
    public func openExternally(_ file: LocalFile) -> Bool {
        guard let openExternallyHandler else { return false }
        openExternallyHandler(file)
        return true
    }

    public func showToast(_ message: String) {
        toastHandler?(message)
    }

    public func confirm(_ confirmation: PanelConfirmation) async -> Bool {
        await confirmHandler(confirmation)
    }

    // MARK: The followed terminal

    /// The location every panel is following now; nil when there is none.
    public var location: PanelLocation? { host?.location }

    /// The terminal the panels follow: the session `location` came from,
    /// while it is still open.
    public var followedSession: TerminalSession? {
        guard let sessionID = location?.sessionID else { return nil }
        if let selected = workspace.selectedSession, selected.id == sessionID { return selected }
        return workspace.projects.lazy.flatMap(\.sessions).first { $0.id == sessionID }
    }

    /// Types `cd '<path>'` and Return into the followed terminal — the file
    /// tree's "cd Here". False, sending nothing, when there is no terminal or
    /// the path holds a control character (see `insertInTerminal`).
    @discardableResult
    public func changeDirectory(to path: String) -> Bool {
        guard let session = followedSession, !session.hasExited, ShellText.isSafeToType(path) else { return false }
        session.sendCommand("cd " + ShellText.quoted(path) + "\n")
        return true
    }

    /// Types `text` at the followed terminal's prompt without running it —
    /// the Git panel's "insert path". False, sending nothing, when there is no
    /// terminal or `text` holds a control character.
    ///
    /// Typed input goes through the terminal's line discipline and the
    /// shell's line editor, which act on control characters: a file named
    /// `a<Ctrl-U>rm -rf ~<Return>` would erase the line and run what follows.
    /// File names are untrusted, so anything with a C0 or C1 control or
    /// DEL is refused rather than escaped — no quoting survives the line
    /// editor. macOS sends the text as it is.
    @discardableResult
    public func insertInTerminal(_ text: String) -> Bool {
        guard let session = followedSession, !session.hasExited, ShellText.isSafeToType(text) else { return false }
        session.sendCommand(text)
        return true
    }
}
