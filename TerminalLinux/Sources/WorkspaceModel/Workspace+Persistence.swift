//
//  Workspace+Persistence.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalManager.swift (`init`'s startup load and
//  autosave, `saveAll`, the `willTerminateNotification` save,
//  `openDirectories`, `newProject(directory:)`, `newProject(cliLaunch:)`,
//  `openCLIProject`) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// Keeps the windows' workspaces on disk: restores them at launch from
/// `AppPaths.sessionSnapshotFile` and `AppPaths.terminalHistoryFile`, saves
/// them 500 ms after changes settle, and once more — with fresh scrollback —
/// at quit.
///
/// One per app, over every window's workspace in window order, which is the
/// order the snapshot lists them in. The app makes it right after the first
/// window's workspace and its surface factory, and adds each window it opens
/// after (`add`), and takes out each it closes while others stay (`remove`):
///
///     let store = WorkspaceStore(workspace: workspace, paths: paths) {
///         settings.restoreTerminalHistory
///     }
///     store.start(openingDirectories: launchDirectories) { position in openWindow(position).workspace }
///     // …and at quit, before any terminal is ended:
///     if case .failure(let error) = store.saveOnQuit() {
///         // Warn, and let the user keep working (`startAutosave()`) or
///         // quit anyway.
///     }
///     workspaces.forEach { $0.terminateAll() }
///
/// The macOS manager keeps this in statics shared by every window
/// (`registry`, `saveAll`); one object is the same thing, and can be tested.
///
/// Which windows there are, and their order, is the store's `windows`: the
/// app's window registry keeps its windows by that same `WindowOrder`
/// rather than a list of its own, and writes each window's geometry from
/// the list a save wrote (`onSnapshotWritten`), so the snapshot and the
/// geometry beside it can never be paired by two lists' indexes.
public final class WorkspaceStore {
    /// What `start` found on disk.
    public enum LoadOutcome: Equatable {
        /// No snapshot: a first launch, or the file was deleted.
        case noSavedSession
        /// The saved window came back.
        case restored
        /// A snapshot with nothing in it this build can show — no project
        /// with a tab. One that holds anything at all was moved
        /// to `preservedAt` before the fresh window could save over it; nil
        /// when it held nothing worth keeping, or when the move failed, in
        /// which case saving stays off for this run (`isSavingSuspended`).
        case nothingRestorable(preservedAt: URL?)
        /// The snapshot is there but could not be read or decoded. It was
        /// moved to `preservedAt` before anything could save over it; when
        /// that failed too, `preservedAt` is nil and saving stays off for
        /// this run (`isSavingSuspended`), so the file is never destroyed.
        case unreadable(preservedAt: URL?)
    }

    /// Why a save did not complete.
    public enum SaveError: Error {
        /// Nothing was saved: the snapshot on disk is still the previous
        /// one, and the scrollback it names is still beside it.
        case snapshot(any Error)
        /// The layout was saved but the new scrollback was not: each pane
        /// comes back with the scrollback saved for it last, if any.
        case terminalHistory(any Error)
    }

    /// What a window's close did to the saved session (`remove`).
    public enum Removal {
        /// The last window, or one the store does not hold: nothing changed.
        case kept
        /// No longer saved, and the snapshot on disk is without it — or
        /// saving is off this run (`isSavingSuspended`), so nothing was to
        /// be written.
        case removed
        /// No longer saved, but the snapshot on disk still holds it: the
        /// write failed. The next autosave tries again; until one works, a
        /// crash would bring the window back.
        case removedUnsaved(SaveError)
    }

    /// The open windows' workspaces in window order, and which was last in
    /// front: the one list of them. `add` and `remove` are the only ways
    /// into and out of it.
    public let windows: WindowOrder
    /// Every window's workspace, in window order: the order they are saved
    /// in, and restored in at the next launch.
    public var workspaces: [Workspace] { windows.workspaces }
    /// The first window's workspace — the one the store was made with until
    /// that window closes.
    public var workspace: Workspace { workspaces.first ?? initialWorkspace }
    /// Runs after every write that put a snapshot on disk, with the
    /// workspaces it holds, in its order: where the app writes each
    /// window's geometry, so the two files always list the same windows.
    public var onSnapshotWritten: (@MainActor (_ workspaces: [Workspace]) -> Void)?
    public let paths: AppPaths
    /// How long changes must settle before an autosave.
    public let autosaveDelay: DispatchTimeInterval
    /// `AppSettings.restoreTerminalHistory`, read at every save.
    public var savesTerminalHistory: @MainActor () -> Bool

    public private(set) var loadOutcome: LoadOutcome?
    /// The last save's failure, a `SaveError`; nil once a save succeeds.
    /// The app may show it; the model only remembers it, since the next
    /// change retries.
    public private(set) var lastSaveError: (any Error)?
    /// True when a snapshot, or the history file beside it, had to be moved
    /// aside and could not be: saving would destroy it, so nothing is saved
    /// this run.
    public private(set) var isSavingSuspended = false
    public var hasPendingAutosave: Bool { pendingAutosave != nil }

    /// Saves made, for tests.
    private(set) var saveCount = 0
    private let initialWorkspace: Workspace
    /// One per workspace while autosave runs, keyed by the workspace.
    private var autosaveObservations: [ObjectIdentifier: AnyCancellable] = [:]
    private var isAutosaving = false
    private var pendingAutosave: DispatchWorkItem?
    /// Set by `saveOnQuit`, so nothing that happens while the app tears
    /// down — terminals ending, projects closing — saves over the final,
    /// complete snapshot.
    private var isQuitting = false
    /// The scrollback the snapshot on disk names, by key. Each save keeps
    /// these in the history file until the snapshot naming its own keys is
    /// on disk, so a failure between the two writes never leaves a
    /// snapshot whose scrollback is gone.
    private var committedHistories: [String: String] = [:]
    /// The key each terminal's scrollback has in the snapshot on disk, by
    /// session; empty until this run has saved one.
    private var committedKeys: [UUID: String] = [:]
    /// The bytes of the last snapshot this run wrote, nil before the first
    /// write that worked and after one that failed. Most changes — a title,
    /// a command finishing — touch nothing the snapshot holds, and an
    /// autosave whose bytes are these is not written again, as
    /// `WindowStateWriter` skips unchanged window sizes. A failed write is
    /// forgotten, so the next save tries again.
    ///
    /// Only the debounced autosave skips. Every other save — at quit, when
    /// a window closes, a caller's own `save` — writes whatever this says:
    /// its failure is what the user is asked about, and a save that skipped
    /// would say the session is on disk when nothing checked it can be.
    private var writtenSnapshot: Data?
    /// The keys of the history file this run last wrote, under the same
    /// rule. A key is reused only for the same scrollback, so the same keys
    /// are the same file and an autosave does not rewrite it.
    private var writtenHistoryKeys: Set<String>?
    /// Each restored workspace's place in the snapshot it came from.
    private var savedPositions: [ObjectIdentifier: Int] = [:]

    public init(
        workspace: Workspace, paths: AppPaths, autosaveDelay: DispatchTimeInterval = .milliseconds(500),
        savesTerminalHistory: @escaping @MainActor () -> Bool = { false }
    ) {
        windows = WindowOrder(workspace)
        initialWorkspace = workspace
        self.paths = paths
        self.autosaveDelay = autosaveDelay
        self.savesTerminalHistory = savesTerminalHistory
    }

    // MARK: - Windows

    /// A window opened: its workspace is saved after the others' from now
    /// on, and autosaved with them — and is the front one when `inFront`
    /// (New Window), else the last in recency (a restored window, behind).
    /// Saved soon, so a window just opened is not lost to a crash before its
    /// first change.
    public func add(_ workspace: Workspace, inFront: Bool = false) {
        guard windows.append(workspace, inFront: inFront) else { return }
        guard isAutosaving else { return }
        observe(workspace)
        scheduleAutosave()
    }

    /// A window closed while others stay open: it is no longer saved, and
    /// the snapshot is written without it at once, as macOS's `windowClosed`
    /// saves the remaining windows — a window the user closed must not come
    /// back at the next launch. Its terminals' scrollback leaves the history
    /// file with that save. The last window is never removed (`.kept`):
    /// closing it is quitting, whose save keeps it.
    ///
    /// A write that fails is said (`.removedUnsaved`), never passed off as
    /// done: the window is still the user's to close, so it leaves the
    /// saved set either way, and the next autosave — scheduled now, not
    /// left to the next change — writes the snapshot without it.
    @discardableResult
    public func remove(_ workspace: Workspace) -> Removal {
        guard workspaces.count > 1, windows.remove(workspace) else { return .kept }
        autosaveObservations[ObjectIdentifier(workspace)] = nil
        savedPositions[ObjectIdentifier(workspace)] = nil
        guard !isSavingSuspended, !isQuitting else { return .removed }
        do {
            try write(captureTerminalHistory: false)
            return .removed
        } catch {
            if isAutosaving { scheduleAutosave() }
            return .removedUnsaved(error)
        }
    }

    /// Where `workspace` was in the snapshot it was restored from — its
    /// window's place in the saved geometry too — or nil for a window this
    /// run opened, and for every window when nothing was restored.
    public func savedPosition(of workspace: Workspace) -> Int? {
        savedPositions[ObjectIdentifier(workspace)]
    }

    // MARK: - Startup

    /// Restores the saved windows — the first into the store's own empty
    /// workspace, each other into the empty workspace `openWindow` returns,
    /// which the store adds after the others — opens a project for each of
    /// `directories` (the launch arguments) in the first, and starts
    /// autosaving. With nothing restored and no directories, opens one fresh
    /// project, so the window is never empty. Set the first workspace's
    /// surface factory first: restored terminals are made here, and
    /// `openWindow`'s are to have theirs too.
    ///
    /// A saved window with nothing this build can show — no project with a
    /// tab — opens no window. Only when no window has anything to show is
    /// the file moved aside (`nothingRestorable`). So the n-th window
    /// restored need not be the n-th saved: `openWindow` is told the place
    /// in the snapshot of the window it opens, and `savedPosition(of:)`
    /// answers it for the first too, for whatever else was saved by that
    /// place — the window's geometry.
    @discardableResult
    public func start(
        openingDirectories directories: [String] = [], openWindow: ((_ savedPosition: Int) -> Workspace)? = nil
    ) -> LoadOutcome {
        let outcome = restoreSavedSession(openWindow: openWindow ?? { [workspace] _ in
            let opened = Workspace()
            opened.surfaceFactory = workspace.surfaceFactory
            return opened
        })
        loadOutcome = outcome
        if outcome != .restored, directories.isEmpty {
            workspace.newProject()
        }
        workspace.openDirectories(directories)
        // After the restore, as on macOS: rebuilding the saved layout is not
        // a change worth writing back.
        startAutosave()
        return outcome
    }

    private func restoreSavedSession(openWindow: (Int) -> Workspace) -> LoadOutcome {
        switch SessionSnapshotFile.read(from: paths.sessionSnapshotFile) {
        case .missing:
            return .noSavedSession
        case .windows(let windows):
            // Scrollback is read to hand to the restore, and kept only as
            // far as the snapshot on disk names it: the sessions share the
            // same strings, so this costs nothing beyond them.
            let histories = loadHistories()
            let named = windows.reduce(into: Set<String>()) { $0.formUnion($1.historyKeys) }
            committedHistories = histories.filter { named.contains($0.key) }
            // Decided before any window is made, so a window that would
            // come up empty never opens. Each keeps its place in the
            // snapshot, which is how the rest saved for it is found.
            let restorable = windows.enumerated().filter { $0.element.hasRestorableContent }
            guard let first = restorable.first, workspace.restore(from: first.element, histories: histories) else {
                // The fresh window's first autosave would replace the file,
                // and with it whatever this build could not restore. A snapshot with no tabs at all has nothing to
                // lose — it is what closing every project leaves.
                committedHistories = [:]
                guard windows.contains(where: { $0.projects.contains { !$0.tabs.isEmpty } }) else {
                    return .nothingRestorable(preservedAt: nil)
                }
                return .nothingRestorable(preservedAt: moveSnapshotAside(
                    to: paths.unrestorableSessionSnapshotFile, historyTo: paths.unrestorableTerminalHistoryFile
                ))
            }
            savedPositions[ObjectIdentifier(workspace)] = first.offset
            for (position, window) in restorable.dropFirst() {
                let opened = openWindow(position)
                add(opened)
                savedPositions[ObjectIdentifier(opened)] = position
                opened.restore(from: window, histories: histories)
            }
            return .restored
        case .unreadable:
            // macOS reads an undecodable snapshot as none and lets the next
            // autosave — within a second of launch, when the first shell
            // names itself — replace it. That loses the user's layout for
            // good when the file was merely written by a newer build, so the
            // bytes are moved aside first.
            return .unreadable(preservedAt: moveSnapshotAside(
                to: paths.unreadableSessionSnapshotFile, historyTo: paths.unreadableTerminalHistoryFile
            ))
        }
    }

    /// The scrollback to restore with. A history file that exists but
    /// cannot be used is moved to `AppPaths.damagedTerminalHistoryFile`
    /// first, once — the next save then writes a fresh one — rather than
    /// read as empty and replaced, as macOS does. When it cannot be moved,
    /// saving is suspended for this run, so it is never destroyed.
    private func loadHistories() -> [String: String] {
        switch TerminalHistoryStore(paths: paths).read() {
        case .missing:
            return [:]
        case .histories(let histories):
            return histories
        case .unreadable:
            do {
                try PrivateFile.moveAside(
                    paths.terminalHistoryFile, to: paths.damagedTerminalHistoryFile,
                    maximumSize: TerminalHistoryStore.maximumFileSize
                )
            } catch {
                isSavingSuspended = true
            }
            return [:]
        }
    }

    /// Puts the snapshot at `aside` and the scrollback it points into at
    /// `historyAside`, each replacing what was there (`PrivateFile.moveAside`),
    /// and returns `aside`. Without the history, the first autosave — which
    /// knows no keys of the old snapshot — would prune or replace the file,
    /// and the snapshot kept aside would come back without its scrollback.
    /// When either move fails, saving is suspended for this run — nothing is
    /// ever destroyed — and nil returned.
    private func moveSnapshotAside(to aside: URL, historyTo historyAside: URL) -> URL? {
        do {
            // The history first: should the snapshot then fail to move, the
            // next launch moves it to the same name, beside its history.
            // The other order would leave the history under its usual name
            // for the next launch's first save to destroy. With no history
            // file, the one already aside is left alone for the same
            // reason: it may be this snapshot's, from such a launch.
            if FileManager.default.fileExists(atPath: paths.terminalHistoryFile.path) {
                try PrivateFile.moveAside(
                    paths.terminalHistoryFile, to: historyAside, maximumSize: TerminalHistoryStore.maximumFileSize
                )
            }
            try PrivateFile.moveAside(
                paths.sessionSnapshotFile, to: aside, maximumSize: SessionSnapshotFile.maximumFileSize
            )
            return aside
        } catch {
            isSavingSuspended = true
            return nil
        }
    }

    // MARK: - Saving

    /// Saves after every change to any window's workspace — projects, tabs,
    /// layouts, session titles and directories — once 500 ms pass without
    /// another. `start` calls it; call it directly only when restoring by
    /// hand.
    public func startAutosave() {
        isAutosaving = true
        autosaveObservations = [:]
        workspaces.forEach(observe)
    }

    public func stopAutosave() {
        isAutosaving = false
        autosaveObservations = [:]
        pendingAutosave?.cancel()
        pendingAutosave = nil
    }

    private func observe(_ workspace: Workspace) {
        autosaveObservations[ObjectIdentifier(workspace)] = workspace.objectWillChange
            .sink { [weak self] _ in self?.scheduleAutosave() }
    }

    /// Runs a pending autosave now instead of when its delay ends. Does
    /// nothing when none is pending.
    public func flushAutosave() {
        guard let pending = pendingAutosave else { return }
        pending.cancel()
        pendingAutosave = nil
        autosave()
    }

    /// The final save, with fresh scrollback from every terminal. Call it at
    /// quit while the shells are still running, and look at the result
    /// before ending them.
    ///
    /// - Success: the window is on disk — or saving is suspended this run
    ///   (`isSavingSuspended`) and nothing was meant to be saved. Nothing is
    ///   saved after it, so tearing the window down cannot overwrite it;
    ///   calling it again does nothing.
    /// - Failure: `.snapshot` when nothing was saved, `.terminalHistory`
    ///   when the layout was saved without some scrollback. Also left in
    ///   `lastSaveError`. Autosave stays stopped, so quitting anyway saves
    ///   nothing over the last good snapshot; to keep working instead, call
    ///   `startAutosave()`. Calling `saveOnQuit()` again retries.
    @discardableResult
    public func saveOnQuit() -> Result<Void, SaveError> {
        guard !isQuitting else { return .success(()) }
        stopAutosave()
        guard !isSavingSuspended else {
            isQuitting = true
            return .success(())
        }
        do {
            try write(captureTerminalHistory: true)
        } catch {
            return .failure(error)
        }
        isQuitting = true
        return .success(())
    }

    /// Writes the snapshot and the scrollback beside it. Without
    /// `captureTerminalHistory` the scrollback is each terminal's last
    /// capture: the autosave never reads live terminal contents. A failure
    /// is left in `lastSaveError`.
    public func save(captureTerminalHistory: Bool) {
        guard !isSavingSuspended, !isQuitting else { return }
        try? write(captureTerminalHistory: captureTerminalHistory) // Kept in `lastSaveError`.
    }

    /// The debounced save after a change: the last captures, and only a file
    /// whose contents would change is written (`writtenSnapshot`).
    private func autosave() {
        guard !isSavingSuspended, !isQuitting else { return }
        try? write(captureTerminalHistory: false, skippingUnchanged: true) // Kept in `lastSaveError`.
    }

    /// With `skippingUnchanged` — the autosave's — a file this run last
    /// wrote with the same contents is not written again. Without it both
    /// writes are attempted whatever was written before, so a failure is
    /// found and reported.
    private func write(captureTerminalHistory: Bool, skippingUnchanged: Bool = false) throws(SaveError) {
        saveCount += 1
        do {
            try writeSnapshotAndHistory(
                captureTerminalHistory: captureTerminalHistory, skippingUnchanged: skippingUnchanged
            )
            lastSaveError = nil
        } catch {
            lastSaveError = error
            throw error
        }
    }

    /// The history first, then the snapshot naming it. The history file
    /// keeps the previous generation's entries beside the new ones until
    /// the snapshot is on disk, so whichever write fails, the snapshot on
    /// disk names only entries the history file holds. Writing the snapshot
    /// first, as macOS does, loses every pane's scrollback when the history
    /// write after it fails.
    private func writeSnapshotAndHistory(captureTerminalHistory: Bool, skippingUnchanged: Bool) throws(SaveError) {
        let historyEnabled = savesTerminalHistory()
        let committed = committedHistories
        // Scrollback the file already holds keeps its key, so a save that
        // captured nothing new names exactly what is on disk — and still
        // does when the history write fails.
        let durableKeys = Dictionary(committed.map { ($0.value, $0.key) }) { first, _ in first }
        var sessionKeys: [UUID: String] = [:]
        // A new key → the key its terminal has on disk: what the pane
        // points at instead when the new scrollback cannot be written.
        var fallbackKeys: [String: String] = [:]
        let keysOnDisk = committedKeys
        let entry: (TerminalSession) -> (key: String, text: String)? = { session in
            let previous = session.lastHistorySnapshot
            guard let text = session.serializedHistory(
                captureLive: captureTerminalHistory, isEnabled: historyEnabled
            ), !text.isEmpty else { return nil }
            let key = durableKeys[text] ?? UUID().uuidString
            sessionKeys[session.id] = key
            if let onDisk = keysOnDisk[session.id] ?? previous.flatMap({ durableKeys[$0] }) {
                fallbackKeys[key] = onDisk
            }
            return (key, text)
        }
        // One snapshot per window, in window order; the scrollback of all
        // of them in the one history file, whose keys are unique per pane.
        var snapshots: [SessionSnapshot] = []
        var histories: [String: String] = [:]
        let written = workspaces
        for workspace in written {
            let saved = workspace.makeSnapshot(historyEntry: entry)
            snapshots.append(saved.snapshot)
            histories.merge(saved.histories) { _, new in new }
        }

        let store = TerminalHistoryStore(paths: paths)
        let combined = histories.merging(committed) { new, _ in new }
        var historyError: (any Error)?
        let combinedKeys = Set(combined.keys)
        do {
            // The ordinary autosave captures nothing new: the file this run
            // last wrote holds exactly these entries already.
            if !skippingUnchanged || combinedKeys != writtenHistoryKeys {
                writtenHistoryKeys = nil
                try store.save(combined)
                writtenHistoryKeys = combinedKeys
            }
        } catch {
            // The file is as the last save left it, holding at least what
            // the snapshot on disk names: point only at that.
            historyError = error
            let durable: (String) -> String? = { committed[$0] != nil ? $0 : fallbackKeys[$0] }
            snapshots = snapshots.map { $0.mappingHistoryKeys(durable) }
            sessionKeys = sessionKeys.compactMapValues(durable)
            let named = snapshots.reduce(into: Set<String>()) { $0.formUnion($1.historyKeys) }
            histories = committed.filter { named.contains($0.key) }
        }

        do {
            let data = try SessionSnapshotFile.encode(snapshots)
            if !skippingUnchanged || data != writtenSnapshot {
                writtenSnapshot = nil
                try SessionSnapshotFile.write(data, to: paths.sessionSnapshotFile)
                writtenSnapshot = data
            }
        } catch {
            throw .snapshot(error)
        }
        committedHistories = histories
        committedKeys = sessionKeys
        // The layout on disk lists exactly these windows now, whatever
        // became of the scrollback.
        onSnapshotWritten?(written)
        if let historyError { throw .terminalHistory(historyError) }
        // Prune the previous generation now that nothing names it. Best
        // effort: if it fails, the extra entries are harmless and go at the
        // next save.
        if combined.count != histories.count {
            let kept = Set(histories.keys)
            writtenHistoryKeys = (try? store.save(histories)) != nil ? kept : nil
        }
    }

    /// Restarts the delay: the debounce macOS gets from Combine, on the main
    /// queue directly so this needs no scheduler dependency.
    private func scheduleAutosave() {
        guard !isQuitting else { return }
        pendingAutosave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingAutosave != nil else { return }
                self.pendingAutosave = nil
                self.autosave()
            }
        }
        pendingAutosave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autosaveDelay, execute: work)
    }
}

// MARK: - Window order

/// The open windows' workspaces, twice over: in the order the windows
/// opened — the order the snapshot lists them in and the next launch
/// restores them in — and in the order they were last in front, the front
/// one first. A window joins and leaves through its store (`add`, `remove`),
/// which saves accordingly; coming to the front is the app's to say.
///
/// One per app, the store's: the app's window registry finds its windows
/// through it, so there is a single list of them to keep right.
public final class WindowOrder {
    /// Opening order.
    public private(set) var workspaces: [Workspace]
    /// The same workspaces, the one last in front first.
    public private(set) var recency: [Workspace]

    init(_ first: Workspace) {
        workspaces = [first]
        recency = [first]
    }

    public func contains(_ workspace: Workspace) -> Bool {
        workspaces.contains { $0 === workspace }
    }

    /// Makes `workspace` the front one. False when it already was, or is
    /// not here.
    @discardableResult
    public func bringToFront(_ workspace: Workspace) -> Bool {
        guard recency.first !== workspace, contains(workspace) else { return false }
        recency.removeAll { $0 === workspace }
        recency.insert(workspace, at: 0)
        return true
    }

    /// False when it is here already.
    func append(_ workspace: Workspace, inFront: Bool) -> Bool {
        guard !contains(workspace) else { return false }
        workspaces.append(workspace)
        if inFront { recency.insert(workspace, at: 0) } else { recency.append(workspace) }
        return true
    }

    /// False when it is not here.
    func remove(_ workspace: Workspace) -> Bool {
        guard contains(workspace) else { return false }
        workspaces.removeAll { $0 === workspace }
        recency.removeAll { $0 === workspace }
        return true
    }
}

// MARK: - Opening projects

/// A project the bundled `terminal` command asked for: run `arguments` (or
/// the login shell, when empty) in `directory`, with the caller's `PATH`.
public nonisolated struct CLIProjectLaunch: Equatable, Sendable {
    public var arguments: [String]
    public var directory: String
    public var path: String?

    public init(arguments: [String], directory: String, path: String?) {
        self.arguments = arguments
        self.directory = directory
        self.path = path
    }
}

extension Workspace {
    /// Opens one project per directory — from the command line, or a second
    /// launch handing its arguments to this instance. Each is named after
    /// its directory, pinned to it, and starts its terminal there; the last
    /// one ends up selected.
    @discardableResult
    public func openDirectories(_ directories: [String]) -> [Project] {
        directories.map { newProject(directory: $0) }
    }

    /// Opens a project for the bundled `terminal` command, beside the
    /// selected one. Unlike a directory it is neither named nor pinned: it is
    /// one command's terminal, and follows the shell like any other.
    @discardableResult
    public func newProject(cliLaunch launch: CLIProjectLaunch) -> Project {
        let project = makeProject()
        project.newSession(
            directory: launch.directory,
            commandArguments: launch.arguments.isEmpty ? nil : launch.arguments,
            environmentPath: launch.path
        )
        insertNextToSelected(project)
        return project
    }

    /// The directories among command-line `arguments`: relative paths are
    /// taken from `currentDirectory`, and anything that is not an existing
    /// directory is dropped, so a mistyped argument opens nothing rather
    /// than a project rooted nowhere.
    public nonisolated static func directories(
        fromArguments arguments: [String],
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        home: String = AppPaths.home()
    ) -> [String] {
        arguments.compactMap { argument in
            guard !argument.isEmpty else { return nil }
            let expanded = expandingTilde(argument, home: home)
            let absolute = expanded.hasPrefix("/")
                ? expanded : (currentDirectory as NSString).appendingPathComponent(expanded)
            let path = (absolute as NSString).standardizingPath
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return path
        }
    }

    /// `argument` with a leading `~` resolved by the one rule a link in a
    /// terminal also follows (`UserDirectories.expandingTilde`): `~`, `~/…`
    /// and the current account's own `~name` by the app's home, as a shell
    /// under that `HOME` would — under a throwaway home `~me` must not open
    /// the real one — and any other `~name` by that account's home, which
    /// only the database knows. `account` stands in for the database in
    /// tests.
    nonisolated static func expandingTilde(
        _ argument: String, home: String,
        account: (String) -> (uid: uid_t, home: String)? = UserDirectories.passwordDatabaseAccount(named:)
    ) -> String {
        UserDirectories.expandingTilde(argument, home: home, account: account)
    }
}
