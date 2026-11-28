//
//  PersistenceTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// The workspace on disk: startup restore, autosave, the save at quit, and
/// projects opened from the command line. Every test roots `AppPaths` in a
/// temporary directory and drives the autosave by flushing it, never by
/// waiting.
struct PersistenceTests {
    /// A store over a fresh workspace with a fake surface factory.
    private func makeStore(
        _ temporary: TemporaryPaths, savesHistory: Bool = false
    ) -> (WorkspaceStore, FakeSurfaceFactory) {
        let factory = FakeSurfaceFactory()
        let workspace = Workspace()
        workspace.surfaceFactory = factory
        let store = WorkspaceStore(workspace: workspace, paths: temporary.paths) { savesHistory }
        return (store, factory)
    }

    // MARK: - Startup

    @Test func aSavedWindowRestoresFromDisk() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }

        let (first, factory) = makeStore(temporary, savesHistory: true)
        #expect(first.start() == .noSavedSession)
        let project = try #require(first.workspace.selectedProject)
        project.rename(to: "API")
        project.split(toward: .right)
        let session = try #require(project.sessions.first)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 4242
        surface.foregroundPID = 4242
        surface.scrollback = "$ make\r\nok\r\n"
        first.saveOnQuit()
        first.workspace.terminateAll()

        let (second, _) = makeStore(temporary, savesHistory: true)
        #expect(second.start() == .restored)
        defer { second.stopAutosave() }
        #expect(second.workspace.projects.map(\.name) == ["API"])
        let tab = try #require(second.workspace.tab)
        #expect(tab.allPanes.count == 2)
        // The scrollback captured at quit came back with its pane.
        #expect(tab.sessions.first?.launch.restoredHistory == "$ make\r\nok")
    }

    @Test func aMissingSnapshotStartsOneFreshProjectAndWritesNothingYet() {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (store, _) = makeStore(temporary)
        defer { store.stopAutosave() }

        #expect(store.start() == .noSavedSession)
        #expect(store.workspace.projects.count == 1)
        #expect(!store.hasPendingAutosave, "the startup project itself is not a change")
        #expect(!FileManager.default.fileExists(atPath: temporary.paths.sessionSnapshotFile.path))
    }

    /// macOS reads a snapshot it cannot decode as none and lets the next
    /// autosave replace it. Here the bytes are moved aside first, so a file
    /// written by a newer build survives this one.
    @Test func aCorruptSnapshotIsMovedAsideBeforeAnythingSavesOverIt() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let snapshotFile = temporary.paths.sessionSnapshotFile
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        let corrupt = Data(#"{"windows":[{"projects":[{"tabs":[{"layout":{"hologram":{}}}]}]}]}"#.utf8)
        try corrupt.write(to: snapshotFile)

        let (store, _) = makeStore(temporary)
        defer { store.stopAutosave() }
        let aside = temporary.paths.unreadableSessionSnapshotFile
        #expect(store.start() == .unreadable(preservedAt: aside))
        #expect(store.workspace.projects.count == 1)
        #expect(try Data(contentsOf: aside) == corrupt)

        store.workspace.newProject()
        store.flushAutosave()
        #expect(SessionSnapshotFile.load(from: snapshotFile).first?.projects.count == 2)
        #expect(try Data(contentsOf: aside) == corrupt)
    }

    @Test func aSnapshotThatCannotBeMovedAsideIsNeverOverwritten() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let state = temporary.paths.stateDirectory
        try AppPaths.createDirectory(at: state)
        let corrupt = Data("not json".utf8)
        try corrupt.write(to: temporary.paths.sessionSnapshotFile)
        // Read-only: the file cannot be renamed, nor replaced.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)

        let (store, _) = makeStore(temporary)
        defer { store.stopAutosave() }
        #expect(store.start() == .unreadable(preservedAt: nil))
        #expect(store.isSavingSuspended)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)
        store.workspace.newProject()
        store.flushAutosave()
        store.saveOnQuit()
        #expect(try Data(contentsOf: temporary.paths.sessionSnapshotFile) == corrupt)
        #expect(store.saveCount == 0)
    }

    /// A Mac's snapshot holding only browser panes restores them: nothing is
    /// moved aside, and the next save keeps the browser at its address.
    @Test func aSnapshotOfBrowsersRestores() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let snapshotFile = temporary.paths.sessionSnapshotFile
        let aside = temporary.paths.unrestorableSessionSnapshotFile
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        let browsers = Data(#"""
            {"windows":[{"projects":[{"tabs":[{"layout":{"pane":{"_0":{"content":{"browser":{"url":"https://example.com"}},"weight":1}}},"focusedPaneIndex":0}]}]}]}
            """#.utf8)
        try browsers.write(to: snapshotFile)

        let (first, _) = makeStore(temporary)
        #expect(first.start() == .restored)
        #expect(!FileManager.default.fileExists(atPath: aside.path))
        first.workspace.projects[0].rename(to: "fresh")
        first.flushAutosave()
        #expect(first.saveOnQuit().isSuccess)

        let (second, _) = makeStore(temporary)
        defer { second.stopAutosave() }
        #expect(second.start() == .restored)
        #expect(second.workspace.projects.map(\.name) == ["fresh"])
        guard case .browser(let browser)? = second.workspace.projects.first?.focusedContent else {
            Issue.record("expected the browser restored")
            return
        }
        #expect(browser.snapshotURL == "https://example.com")
    }

    /// Closing every project saves a snapshot with nothing in it; there is
    /// nothing to keep a copy of.
    @Test func anEmptySnapshotIsNotKept() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        try SessionSnapshotFile.save([SessionSnapshot(projects: [])], to: temporary.paths.sessionSnapshotFile)
        let (store, _) = makeStore(temporary)
        defer { store.stopAutosave() }
        #expect(store.start() == .nothingRestorable(preservedAt: nil))
        #expect(!store.isSavingSuspended)
        #expect(!FileManager.default.fileExists(atPath: temporary.paths.unrestorableSessionSnapshotFile.path))
    }

    /// State files kept in a dotfiles checkout stay links, and the files
    /// they point to get each save, privately.
    @Test func symlinkedStateFilesAreWrittenThroughTheirLinks() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let dotfiles = temporary.root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        let links = [temporary.paths.sessionSnapshotFile, temporary.paths.terminalHistoryFile]
        let targets = [dotfiles.appendingPathComponent("snapshot.json"), dotfiles.appendingPathComponent("history.json")]
        for (link, target) in zip(links, targets) {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        }

        let (first, factory) = makeStore(temporary, savesHistory: true)
        first.start()
        first.workspace.projects[0].rename(to: "linked")
        let surface = try #require(factory.surface(for: first.workspace.selectedSession))
        surface.childPID = 9
        surface.foregroundPID = 9
        surface.scrollback = "$ ls\r\n"
        #expect(first.saveOnQuit().isSuccess)
        for (link, target) in zip(links, targets) {
            #expect(PrivateFile.isSymbolicLink(link), "\(link.lastPathComponent)")
            #expect(try permissions(of: target) == 0o600, "\(target.lastPathComponent)")
        }
        #expect(SessionSnapshotFile.load(from: targets[0]).first?.projects.first?.customName == "linked")

        let (second, _) = makeStore(temporary, savesHistory: true)
        defer { second.stopAutosave() }
        #expect(second.start() == .restored)
        #expect(second.workspace.selectedSession?.launch.restoredHistory == "$ ls")
    }

    /// An unreadable snapshot behind a link is copied aside, not moved: the
    /// link stays, and the next save writes through it.
    @Test func anUnreadableSymlinkedSnapshotIsCopiedAside() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let target = temporary.root.appendingPathComponent("snapshot.json")
        try Data("not json".utf8).write(to: target)
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        try FileManager.default.createSymbolicLink(at: temporary.paths.sessionSnapshotFile, withDestinationURL: target)

        let (store, _) = makeStore(temporary)
        defer { store.stopAutosave() }
        let aside = temporary.paths.unreadableSessionSnapshotFile
        #expect(store.start() == .unreadable(preservedAt: aside))
        #expect(try Data(contentsOf: aside) == Data("not json".utf8))
        store.workspace.newProject()
        store.flushAutosave()
        #expect(PrivateFile.isSymbolicLink(temporary.paths.sessionSnapshotFile))
        #expect(SessionSnapshotFile.load(from: target).first?.projects.count == 2)
    }

    @Test func directoriesFromLaunchOpenBesideARestoredWindow() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (first, _) = makeStore(temporary)
        first.start()
        first.workspace.projects[0].rename(to: "kept")
        first.saveOnQuit()

        let (second, _) = makeStore(temporary)
        defer { second.stopAutosave() }
        #expect(second.start(openingDirectories: ["/usr", "/tmp"]) == .restored)
        #expect(second.workspace.projects.map(\.name) == ["kept", "usr", "tmp"])
        #expect(second.workspace.selectedProject?.name == "tmp")
    }

    @Test func directoriesFromLaunchReplaceTheFreshProject() {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (store, _) = makeStore(temporary)
        defer { store.stopAutosave() }
        store.start(openingDirectories: ["/usr"])
        #expect(store.workspace.projects.map(\.name) == ["usr"])
        #expect(store.workspace.projects[0].customDirectory == "/usr")
    }

    // MARK: - Saving

    @Test func changesCoalesceIntoOneAutosave() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (store, _) = makeStore(temporary)
        defer { store.stopAutosave() }
        store.start()
        #expect(store.autosaveDelay == .milliseconds(500))

        let project = try #require(store.workspace.selectedProject)
        project.rename(to: "one")
        project.split(toward: .right)
        project.newSession()
        store.workspace.isLeftSidebarVisible = false
        #expect(store.hasPendingAutosave)
        #expect(store.saveCount == 0)
        #expect(!FileManager.default.fileExists(atPath: temporary.paths.sessionSnapshotFile.path))

        store.flushAutosave()
        #expect(store.saveCount == 1)
        #expect(!store.hasPendingAutosave)
        store.flushAutosave()
        #expect(store.saveCount == 1, "nothing pending, nothing saved")

        let saved = try #require(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first)
        #expect(saved.projects.first?.customName == "one")
        #expect(saved.isLeftSidebarVisible == false)
        #expect(try permissions(of: temporary.paths.sessionSnapshotFile) == 0o600)
        #expect(try permissions(of: temporary.paths.stateDirectory) == 0o700)
    }

    /// An autosave whose files would hold what they hold already writes
    /// neither: a new title, which the snapshot does not record, costs no
    /// rewrite and no fsync. A change it records is written, beside the same
    /// scrollback. Each write replaces the file by a rename, so an unchanged
    /// inode is a file not written. Only the autosave skips: see
    /// `theSaveAtQuitIsAttemptedThoughNothingChanged`.
    @Test func anAutosaveThatChangesNothingOnDiskWritesNothing() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (store, factory) = makeStore(temporary, savesHistory: true)
        defer { store.stopAutosave() }
        store.start()
        let session = try #require(store.workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 9
        surface.foregroundPID = 9
        surface.scrollback = "$ one\r\n"
        store.save(captureTerminalHistory: true)
        func inode(_ url: URL) throws -> UInt64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try #require((attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
        }
        let snapshot = try inode(temporary.paths.sessionSnapshotFile)
        let history = try inode(temporary.paths.terminalHistoryFile)

        surface.report(.titleChanged("vim"))
        #expect(store.hasPendingAutosave)
        store.flushAutosave()
        #expect(store.saveCount == 2 && store.lastSaveError == nil)
        #expect(try inode(temporary.paths.sessionSnapshotFile) == snapshot)
        #expect(try inode(temporary.paths.terminalHistoryFile) == history)

        store.workspace.projects[0].rename(to: "renamed")
        store.flushAutosave()
        #expect(try inode(temporary.paths.sessionSnapshotFile) != snapshot, "a change the snapshot records is written")
        #expect(try inode(temporary.paths.terminalHistoryFile) == history, "and the scrollback beside it is the same")
        #expect(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first?.projects.first?.customName == "renamed")
        #expect(Array(TerminalHistoryStore(paths: temporary.paths).load().values) == ["$ one"])
    }

    /// The save at quit writes both files whatever the last save wrote:
    /// with nothing changed since an autosave that worked, it still finds —
    /// and reports, which is what the user is asked about — a snapshot the
    /// disk no longer takes, then scrollback it no longer takes. Once the
    /// disk takes them again, the next try writes.
    @Test func theSaveAtQuitIsAttemptedThoughNothingChanged() throws {
        let temporary = TemporaryPaths()
        let state = temporary.paths.stateDirectory
        let locked = temporary.root.appendingPathComponent("locked", isDirectory: true)
        defer {
            for directory in [state, locked] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            }
            temporary.remove()
        }
        let (store, factory) = makeStore(temporary, savesHistory: true)
        defer { store.stopAutosave() }
        store.start()
        let surface = try #require(factory.surface(for: store.workspace.selectedSession))
        surface.childPID = 9
        surface.foregroundPID = 9
        surface.scrollback = "$ one\r\n"
        store.save(captureTerminalHistory: true)
        store.workspace.projects[0].rename(to: "saved")
        store.flushAutosave()
        #expect(store.lastSaveError == nil)

        // The snapshot's directory refuses writes; nothing changed.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        guard case .failure(.snapshot) = store.saveOnQuit() else {
            Issue.record("expected the quit save to try the snapshot and say it failed")
            return
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)

        // Only the scrollback's file refuses writes; still nothing changed.
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try relocate(temporary.paths.terminalHistoryFile, into: locked)
        store.startAutosave()
        store.workspace.projects[0].rename(to: "saved again")
        store.flushAutosave()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        guard case .failure(.terminalHistory) = store.saveOnQuit() else {
            Issue.record("expected the quit save to try the scrollback and say it failed")
            return
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        #expect(store.saveOnQuit().isSuccess, "the retry writes once the disk takes it")
        let saved = try #require(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first)
        #expect(saved.projects.first?.customName == "saved again")
        #expect(Array(TerminalHistoryStore(paths: temporary.paths).load().values) == ["$ one"])
    }

    /// The autosave reads only what was last captured; the quit save
    /// captures every terminal fresh, and nothing saves after it.
    @Test func quittingCapturesLiveHistoryAndEndsSaving() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (store, factory) = makeStore(temporary, savesHistory: true)
        store.start()
        let session = try #require(store.workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 77
        surface.foregroundPID = 77
        surface.scrollback = "live output\r\n"

        store.workspace.isLeftSidebarVisible = false
        store.flushAutosave()
        #expect(TerminalHistoryStore(paths: temporary.paths).load().isEmpty)

        store.saveOnQuit()
        #expect(Array(TerminalHistoryStore(paths: temporary.paths).load().values) == ["live output"])
        #expect(try permissions(of: temporary.paths.terminalHistoryFile) == 0o600)

        let savesAtQuit = store.saveCount
        store.workspace.terminateAll()
        store.workspace.close(store.workspace.projects[0])
        #expect(!store.hasPendingAutosave)
        store.save(captureTerminalHistory: true)
        #expect(store.saveCount == savesAtQuit)
        #expect(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first?.projects.count == 1)
    }

    /// Saves a window whose terminal printed `output`, the way quitting
    /// does, and returns the history key its snapshot names.
    private func saveWindow(_ temporary: TemporaryPaths, output: String) throws -> String {
        let (store, factory) = makeStore(temporary, savesHistory: true)
        store.start()
        let surface = try #require(factory.surface(for: store.workspace.selectedSession))
        surface.childPID = 9
        surface.foregroundPID = 9
        surface.scrollback = output
        #expect(store.saveOnQuit().isSuccess)
        let snapshot = try #require(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first)
        return try #require(snapshot.historyKeys.first)
    }

    /// Moves the state file `url` into `directory` and links it back, so
    /// that making `directory` read-only fails that one file's writes.
    private func relocate(_ url: URL, into directory: URL) throws {
        let moved = directory.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: moved)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: moved)
    }

    /// The history write fails after the snapshot's would have succeeded:
    /// the layout is saved, and the scrollback it names is still there.
    @Test func aFailedHistoryWriteKeepsTheScrollbackTheSnapshotNames() throws {
        let temporary = TemporaryPaths()
        let locked = temporary.root.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            temporary.remove()
        }
        let key = try saveWindow(temporary, output: "$ one\r\n")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try relocate(temporary.paths.terminalHistoryFile, into: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)

        let (store, factory) = makeStore(temporary, savesHistory: true)
        #expect(store.start() == .restored)
        store.workspace.projects[0].rename(to: "renamed")
        store.flushAutosave()
        guard case .terminalHistory? = store.lastSaveError as? WorkspaceStore.SaveError else {
            Issue.record("expected the history write to fail, not \(String(describing: store.lastSaveError))")
            return
        }
        // The quit save captures new output that cannot be written; the
        // pane keeps pointing at what can be restored.
        let surface = try #require(factory.surface(for: store.workspace.selectedSession))
        surface.childPID = 9
        surface.foregroundPID = 9
        surface.scrollback = "$ two\r\n"
        guard case .failure(.terminalHistory) = store.saveOnQuit() else {
            Issue.record("expected the quit save to report the history")
            return
        }

        let snapshot = try #require(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first)
        #expect(snapshot.projects.first?.customName == "renamed", "the layout was saved")
        #expect(snapshot.historyKeys == [key])
        let (next, _) = makeStore(temporary, savesHistory: true)
        defer { next.stopAutosave() }
        #expect(next.start() == .restored)
        #expect(next.workspace.selectedSession?.launch.restoredHistory == "$ one")
    }

    /// The snapshot write fails after the history's succeeded: the snapshot
    /// on disk is the previous one, and its scrollback is still beside it.
    /// The quit save says so, stays retryable, and saves nothing meanwhile.
    @Test func aFailedSnapshotWriteKeepsThePreviousOneWhole() throws {
        let temporary = TemporaryPaths()
        let locked = temporary.root.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            temporary.remove()
        }
        _ = try saveWindow(temporary, output: "$ one\r\n")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try relocate(temporary.paths.sessionSnapshotFile, into: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)

        let (store, factory) = makeStore(temporary, savesHistory: true)
        #expect(store.start() == .restored)
        store.workspace.projects[0].rename(to: "unsaved")
        let surface = try #require(factory.surface(for: store.workspace.selectedSession))
        surface.childPID = 9
        surface.foregroundPID = 9
        surface.scrollback = "$ two\r\n"
        guard case .failure(.snapshot) = store.saveOnQuit() else {
            Issue.record("expected the quit save to fail")
            return
        }
        #expect(store.lastSaveError != nil)
        store.workspace.newProject()
        #expect(!store.hasPendingAutosave, "nothing saves over the last good snapshot while quitting")

        let (previous, _) = makeStore(temporary, savesHistory: true)
        #expect(previous.start() == .restored)
        previous.stopAutosave()
        #expect(previous.workspace.projects.map(\.customName) == [nil])
        #expect(previous.workspace.selectedSession?.launch.restoredHistory == "$ one")

        // The user stays: autosave resumes. Once the disk is back, a retry
        // saves everything.
        store.startAutosave()
        store.workspace.newProject()
        #expect(store.hasPendingAutosave)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        #expect(store.saveOnQuit().isSuccess)
        #expect(store.lastSaveError == nil)
        #expect(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first?.projects.count == 3)
        #expect(Array(TerminalHistoryStore(paths: temporary.paths).load().values) == ["$ two"], "the old one pruned")
    }

    @Test func historyIsNotSavedWhenTheSettingIsOff() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (store, factory) = makeStore(temporary, savesHistory: false)
        store.start()
        let surface = try #require(factory.surface(for: store.workspace.selectedSession))
        surface.childPID = 5
        surface.foregroundPID = 5
        surface.scrollback = "secret\r\n"
        store.saveOnQuit()
        #expect(!FileManager.default.fileExists(atPath: temporary.paths.terminalHistoryFile.path))
    }

    // MARK: - Opening projects

    @Test func aCLILaunchOpensAnUnpinnedProjectBesideTheSelection() throws {
        let (workspace, _) = makeWorkspace()
        let first = workspace.projects[0]
        let last = workspace.newProject()
        workspace.select(projectID: first.id)

        let project = workspace.newProject(cliLaunch: CLIProjectLaunch(
            arguments: ["git", "log"], directory: "/srv", path: "/opt/bin:/usr/bin"
        ))
        #expect(workspace.projects.map(\.id) == [first.id, project.id, last.id])
        #expect(workspace.selectedProjectID == project.id)
        #expect(project.customName == nil)
        #expect(project.customDirectory == nil)
        let launch = try #require(project.sessions.first?.launch)
        #expect(launch == TerminalSessionLaunch(
            workingDirectory: "/srv", commandArguments: ["git", "log"], environmentPath: "/opt/bin:/usr/bin"
        ))

        let shell = workspace.newProject(cliLaunch: CLIProjectLaunch(arguments: [], directory: "/srv", path: nil))
        #expect(shell.sessions.first?.launch.commandArguments == nil, "no argv runs the login shell")
    }

    @Test func openDirectoriesOpensOnePinnedProjectEach() {
        let workspace = Workspace()
        let opened = workspace.openDirectories(["/usr", "/srv/api"])
        #expect(opened.map(\.name) == ["usr", "api"])
        #expect(opened.map(\.customDirectory) == ["/usr", "/srv/api"])
        #expect(workspace.selectedProjectID == opened.last?.id)
    }

    @Test func commandLineArgumentsResolveToExistingDirectories() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let base = temporary.root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("api"), withIntermediateDirectories: true
        )
        try Data().write(to: base.appendingPathComponent("notes.txt"))

        let directories = Workspace.directories(
            fromArguments: ["api", "./api/../api/", base.path, "notes.txt", "missing", ""],
            currentDirectory: base.path
        )
        let api = base.appendingPathComponent("api").path
        #expect(directories == [api, api, base.path])
    }
}

extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
