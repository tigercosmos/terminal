//
//  WindowsPersistenceTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// More than one window on disk: every window's workspace in one snapshot,
/// in window order, each restored into a window of its own; the file of a
/// build with one window still restores; a window closed while others stay
/// is gone from the file at once.
///
/// The temporary directories are left behind for the system to clear: no
/// test here removes a tree.
struct WindowsPersistenceTests {
    /// A store over a fresh workspace, and a maker of further windows'
    /// workspaces on the same fake factory, as the app makes them.
    private func makeStore(
        _ temporary: TemporaryPaths, savesHistory: Bool = false
    ) -> (WorkspaceStore, FakeSurfaceFactory, () -> Workspace) {
        let factory = FakeSurfaceFactory()
        let workspace = Workspace()
        workspace.surfaceFactory = factory
        let store = WorkspaceStore(workspace: workspace, paths: temporary.paths) { savesHistory }
        let openWindow = {
            let opened = Workspace()
            opened.surfaceFactory = factory
            return opened
        }
        return (store, factory, openWindow)
    }

    @Test func everyWindowRoundTripsInOrderWithItsOwnProjectsAndScrollback() throws {
        let temporary = TemporaryPaths()
        let (first, factory, openWindow) = makeStore(temporary, savesHistory: true)
        #expect(first.start(openingDirectories: [], openWindow: { _ in openWindow() }) == .noSavedSession)
        first.workspace.projects[0].rename(to: "one")
        let second = openWindow()
        first.add(second)
        second.newProject().rename(to: "two")
        second.newProject().rename(to: "three")
        second.isLeftSidebarVisible = false
        let session = try #require(second.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 7
        surface.foregroundPID = 7
        surface.scrollback = "$ make\r\nwindow two\r\n"
        #expect(first.saveOnQuit().isSuccess)
        #expect(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).count == 2)

        let (relaunched, _, reopen) = makeStore(temporary, savesHistory: true)
        var opened: [Workspace] = []
        let outcome = relaunched.start(openingDirectories: []) { _ in
            let workspace = reopen()
            opened.append(workspace)
            return workspace
        }
        defer { relaunched.stopAutosave() }
        #expect(outcome == .restored)
        #expect(opened.count == 1, "one window opened for the second snapshot")
        #expect(relaunched.workspaces.count == 2)
        #expect(relaunched.workspaces.map { $0.projects.map(\.name) } == [["one"], ["two", "three"]])
        #expect(relaunched.workspaces[1] === opened.first)
        #expect(relaunched.workspaces[1].selectedProject?.name == "three")
        #expect(!relaunched.workspaces[1].isLeftSidebarVisible && relaunched.workspaces[0].isLeftSidebarVisible)
        #expect(relaunched.workspaces[1].selectedSession?.launch.restoredHistory == "$ make\r\nwindow two")
    }

    /// The file a build with one window wrote — one window's snapshot, not
    /// the list — restores into the first window and is saved back as a
    /// list.
    @Test func aSingleWindowSnapshotStillRestores() throws {
        let temporary = TemporaryPaths()
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        let single = Data(#"""
            {"projects":[{"customName":"old","tabs":[{"layout":{"pane":{"_0":{"content":{"session":{"workingDirectory":"/tmp"}},"weight":1}}},"focusedPaneIndex":0}]}],"selectedProjectIndex":0}
            """#.utf8)
        try single.write(to: temporary.paths.sessionSnapshotFile)

        let (store, _, openWindow) = makeStore(temporary)
        var opened = 0
        #expect(store.start(openingDirectories: []) { _ in opened += 1; return openWindow() } == .restored)
        defer { store.stopAutosave() }
        #expect(opened == 0)
        #expect(store.workspaces.map { $0.projects.map(\.name) } == [["old"]])
        store.workspace.newProject()
        store.flushAutosave()
        let data = try Data(contentsOf: temporary.paths.sessionSnapshotFile)
        #expect(String(decoding: data, as: UTF8.self).hasPrefix(#"{"windows":["#))
        #expect(SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile).first?.projects.count == 2)
    }

    /// A damaged file with several windows is moved aside whole, as one
    /// window's is, and no window is opened for it.
    @Test func aCorruptSnapshotOfSeveralWindowsIsMovedAsideAndOpensOneWindow() throws {
        let temporary = TemporaryPaths()
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        let corrupt = Data(#"{"windows":[{"projects":[]},{"projects":[{"tabs":[{"layout":{"hologram":{}}}]}]}]}"#.utf8)
        try corrupt.write(to: temporary.paths.sessionSnapshotFile)

        let (store, _, openWindow) = makeStore(temporary)
        var opened = 0
        let outcome = store.start(openingDirectories: []) { _ in opened += 1; return openWindow() }
        defer { store.stopAutosave() }
        #expect(outcome == .unreadable(preservedAt: temporary.paths.unreadableSessionSnapshotFile))
        #expect(opened == 0 && store.workspaces.count == 1 && store.workspace.projects.count == 1)
        #expect(try Data(contentsOf: temporary.paths.unreadableSessionSnapshotFile) == corrupt)
    }

    /// A Mac's browser window restores as a window of its own; a window
    /// with no tab at all opens none.
    @Test func aBrowserWindowRestoresAndAnEmptyOneDoesNot() throws {
        let temporary = TemporaryPaths()
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        let mixed = Data(#"""
            {"windows":[{"projects":[{"customName":"web","tabs":[{"layout":{"pane":{"_0":{"content":{"browser":{"url":"https://example.com"}},"weight":1}}},"focusedPaneIndex":0}]}]},{"projects":[{"tabs":[]}]},{"projects":[{"customName":"shell","tabs":[{"layout":{"pane":{"_0":{"content":{"session":{"workingDirectory":"/tmp"}},"weight":1}}},"focusedPaneIndex":0}]}]}]}
            """#.utf8)
        try mixed.write(to: temporary.paths.sessionSnapshotFile)

        let (store, _, openWindow) = makeStore(temporary)
        var positions: [Int] = []
        #expect(store.start(openingDirectories: []) { position in
            positions.append(position)
            return openWindow()
        } == .restored)
        defer { store.stopAutosave() }
        #expect(store.workspaces.map { $0.projects.map(\.name) } == [["web"], ["shell"]])
        // The window opened is the snapshot's third, not the second: what
        // else was saved by place — its size — must be the third's.
        #expect(positions == [2], "the window opened is told its place in the snapshot (\(positions))")
        #expect(store.workspaces.map(store.savedPosition(of:)) == [0, 2])
    }

    /// The first saved window empty: the first restored is the second saved.
    @Test func theFirstWindowRestoredKnowsItsPlaceWhenTheFirstSavedWasEmpty() throws {
        let temporary = TemporaryPaths()
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        let session = #""tabs":[{"layout":{"pane":{"_0":{"content":{"session":{"workingDirectory":"/tmp"}},"weight":1}}},"focusedPaneIndex":0}]"#
        let snapshot = Data(#"{"windows":[{"projects":[]},{"projects":[{"customName":"b",\#(session)}]},{"projects":[{"customName":"c",\#(session)}]}]}"#.utf8)
        try snapshot.write(to: temporary.paths.sessionSnapshotFile)

        let (store, _, openWindow) = makeStore(temporary)
        var positions: [Int] = []
        #expect(store.start(openingDirectories: []) { position in
            positions.append(position)
            return openWindow()
        } == .restored)
        defer { store.stopAutosave() }
        #expect(store.workspaces.map { $0.projects.map(\.name) } == [["b"], ["c"]])
        #expect(positions == [2] && store.savedPosition(of: store.workspace) == 1)
        // A window this run opens has no saved place.
        let later = openWindow()
        store.add(later)
        #expect(store.savedPosition(of: later) == nil)
    }

    /// Launch directories open in the first window, never in a restored one.
    @Test func launchDirectoriesOpenInTheFirstWindow() throws {
        let temporary = TemporaryPaths()
        let (first, _, openWindow) = makeStore(temporary)
        first.start(openingDirectories: [], openWindow: { _ in openWindow() })
        first.workspace.projects[0].rename(to: "a")
        let second = openWindow()
        first.add(second)
        second.newProject().rename(to: "b")
        #expect(first.saveOnQuit().isSuccess)

        let (relaunched, _, reopen) = makeStore(temporary)
        relaunched.start(openingDirectories: ["/usr"], openWindow: { _ in reopen() })
        defer { relaunched.stopAutosave() }
        #expect(relaunched.workspaces.map { $0.projects.map(\.name) } == [["a", "usr"], ["b"]])
    }

    /// Each window's changes autosave, a window opened later's too, and one
    /// closed while another stays is written out of the file at once.
    @Test func addedWindowsAutosaveAndARemovedOneLeavesTheFileAtOnce() throws {
        let temporary = TemporaryPaths()
        let (store, _, openWindow) = makeStore(temporary)
        store.start(openingDirectories: [], openWindow: { _ in openWindow() })
        defer { store.stopAutosave() }
        let second = openWindow()
        store.add(second)
        #expect(store.hasPendingAutosave, "a window just opened is saved soon")
        second.newProject().rename(to: "second")
        store.flushAutosave()
        var saved = SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile)
        #expect(saved.count == 2 && saved[1].projects.first?.customName == "second")

        if case .removed = store.remove(second) {} else { Issue.record("the window is removed, and the snapshot written") }
        saved = SessionSnapshotFile.load(from: temporary.paths.sessionSnapshotFile)
        #expect(saved.count == 1, "the closed window is gone from the file without waiting for a change")
        // Its changes no longer save.
        second.newProject()
        #expect(!store.hasPendingAutosave)
        if case .kept = store.remove(store.workspace) {} else {
            Issue.record("the last window is not removed: closing it is quitting")
        }
        #expect(store.workspaces.count == 1)
    }

    /// A close whose write fails is said, never passed off as saved, and
    /// the next autosave — already scheduled — writes the window out.
    @Test func aRemovalWhoseWriteFailsIsReportedAndRetried() throws {
        let temporary = TemporaryPaths()
        let (store, _, openWindow) = makeStore(temporary)
        store.start(openingDirectories: [], openWindow: { _ in openWindow() })
        defer { store.stopAutosave() }
        let second = openWindow()
        store.add(second)
        second.newProject().rename(to: "second")
        store.flushAutosave()
        let snapshotFile = temporary.paths.sessionSnapshotFile
        #expect(SessionSnapshotFile.load(from: snapshotFile).count == 2)

        // Nothing can be renamed over a directory, whoever runs the test.
        try FileManager.default.moveItem(at: snapshotFile, to: snapshotFile.appendingPathExtension("before"))
        try FileManager.default.createDirectory(at: snapshotFile, withIntermediateDirectories: false)
        guard case .removedUnsaved(.snapshot) = store.remove(second) else {
            Issue.record("a failed write is reported as one")
            return
        }
        #expect(store.workspaces.count == 1, "the window still leaves the saved set")
        #expect(store.lastSaveError != nil)
        // The directory goes by `rmdir`, which removes nothing but an empty one.
        #expect(rmdir(snapshotFile.path) == 0)
        try FileManager.default.moveItem(at: snapshotFile.appendingPathExtension("before"), to: snapshotFile)
        #expect(SessionSnapshotFile.load(from: snapshotFile).count == 2, "until a write works, the file still holds it")
        #expect(store.hasPendingAutosave, "a retry is scheduled, not left to the next change")
        store.flushAutosave()
        #expect(SessionSnapshotFile.load(from: snapshotFile).count == 1, "the retry writes the window out")
        #expect(store.lastSaveError == nil)
    }

    /// Every write that puts a snapshot on disk hands over the windows it
    /// lists, in its order: what the app writes the geometry from.
    @Test func eachWrittenSnapshotNamesItsWindowsInOrder() throws {
        let temporary = TemporaryPaths()
        let (store, _, openWindow) = makeStore(temporary)
        var written: [[ObjectIdentifier]] = []
        store.onSnapshotWritten = { written.append($0.map(ObjectIdentifier.init)) }
        store.start(openingDirectories: [], openWindow: { _ in openWindow() })
        defer { store.stopAutosave() }
        let second = openWindow()
        store.add(second)
        store.flushAutosave()
        _ = store.remove(second)
        let first = ObjectIdentifier(store.workspace)
        #expect(written == [[first, ObjectIdentifier(second)], [first]])
    }

    /// The one list of windows: opening order for saving, recency for the
    /// front one, both kept by the same calls.
    @Test func theWindowOrderKeepsOpeningOrderAndRecencyTogether() {
        let temporary = TemporaryPaths()
        let (store, _, openWindow) = makeStore(temporary)
        let first = store.workspace
        let restored = openWindow()
        store.add(restored)
        let opened = openWindow()
        store.add(opened, inFront: true)
        #expect(store.windows.workspaces.map(ObjectIdentifier.init) == [first, restored, opened].map(ObjectIdentifier.init))
        #expect(store.windows.recency.map(ObjectIdentifier.init) == [opened, first, restored].map(ObjectIdentifier.init))
        #expect(store.windows.bringToFront(restored) && !store.windows.bringToFront(restored))
        #expect(store.windows.recency.first === restored)
        _ = store.remove(restored)
        #expect(!store.windows.contains(restored) && store.windows.recency.map(ObjectIdentifier.init) == [opened, first].map(ObjectIdentifier.init))
        #expect(!store.windows.bringToFront(restored), "a window gone cannot come to the front")
        store.add(first)
        #expect(store.workspaces.count == 2, "a window is listed once")
    }
}
