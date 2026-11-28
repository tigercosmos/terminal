//
//  StateFileTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// What the app reads back at launch — the snapshot, the scrollback, the
/// settings — when something hostile or broken sits at the path, and the
/// files it writes them with.
struct StateFileTests {
    private func makeStore(_ temporary: TemporaryPaths) -> WorkspaceStore {
        let workspace = Workspace()
        workspace.surfaceFactory = FakeSurfaceFactory()
        return WorkspaceStore(workspace: workspace, paths: temporary.paths) { true }
    }

    /// A FIFO at `url`, with no writer: reading it blocks forever.
    private func makeFIFO(at url: URL) throws {
        try #require(mkfifo(url.path, 0o600) == 0)
    }

    /// A file `size` bytes long that takes no space: past every bound, and
    /// reading it whole would take that much memory.
    private func makeSparseFile(at url: URL, size: UInt64) throws {
        #expect(FileManager.default.createFile(atPath: url.path, contents: Data("{".utf8)))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: size)
        try handle.close()
    }

    // MARK: - Reading

    @Test func onlyABoundedRegularFileIsRead() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        func code(_ url: URL) -> POSIXErrorCode? {
            do {
                _ = try PrivateFile.readRegularFile(at: url, maximumSize: 1024)
                return nil
            } catch {
                return (error as? POSIXError)?.code
            }
        }
        let file = temporary.root.appendingPathComponent("file")
        try Data("hello".utf8).write(to: file)
        #expect(try PrivateFile.readRegularFile(at: file, maximumSize: 5) == Data("hello".utf8))
        #expect(code(file) == nil)

        let large = temporary.root.appendingPathComponent("large")
        try makeSparseFile(at: large, size: 1025)
        #expect(code(large) == .EFBIG)

        let fifo = temporary.root.appendingPathComponent("fifo")
        try makeFIFO(at: fifo)
        #expect(code(fifo) == .EINVAL, "refused at once, not waited on")

        #expect(code(temporary.root) == .EISDIR)

        let zero = temporary.root.appendingPathComponent("zero")
        try FileManager.default.createSymbolicLink(atPath: zero.path, withDestinationPath: "/dev/zero")
        #expect(code(zero) == .EINVAL, "a link is followed to what it names")

        #expect(code(temporary.root.appendingPathComponent("missing")) == .ENOENT)
    }

    /// Launch must finish whatever sits where the snapshot should be, and
    /// what sits there is kept, never read whole or destroyed.
    @Test func aSnapshotPathHoldingNoReadableFileIsMovedAsideUnread() throws {
        for kind in ["fifo", "directory", "oversized"] {
            let temporary = TemporaryPaths()
            defer { temporary.remove() }
            let snapshotFile = temporary.paths.sessionSnapshotFile
            try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
            switch kind {
            case "fifo":
                try makeFIFO(at: snapshotFile)
            case "directory":
                try FileManager.default.createDirectory(at: snapshotFile, withIntermediateDirectories: false)
                try Data("inside".utf8).write(to: snapshotFile.appendingPathComponent("note"))
            default:
                try makeSparseFile(at: snapshotFile, size: UInt64(SessionSnapshotFile.maximumFileSize) + 1)
            }
            #expect(SessionSnapshotFile.load(from: snapshotFile).isEmpty)

            let store = makeStore(temporary)
            defer { store.stopAutosave() }
            let aside = temporary.paths.unreadableSessionSnapshotFile
            #expect(store.start() == .unreadable(preservedAt: aside), "\(kind)")
            #expect(!store.isSavingSuspended)
            #expect(FileManager.default.fileExists(atPath: aside.path), "\(kind) kept")
            if kind == "directory" {
                #expect(FileManager.default.fileExists(atPath: aside.appendingPathComponent("note").path))
            }
            store.flushAutosave()
            store.workspace.newProject()
            store.flushAutosave()
            #expect(SessionSnapshotFile.load(from: snapshotFile).first?.projects.count == 2, "\(kind)")
        }
    }

    /// A link to a device cannot be copied aside — and is never read whole
    /// trying — so this run saves nothing over it.
    @Test func aSnapshotLinkedToADeviceSuspendsSaving() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        try FileManager.default.createSymbolicLink(
            atPath: temporary.paths.sessionSnapshotFile.path, withDestinationPath: "/dev/zero"
        )
        let store = makeStore(temporary)
        defer { store.stopAutosave() }
        #expect(store.start() == .unreadable(preservedAt: nil))
        #expect(store.isSavingSuspended)
        #expect(PrivateFile.isSymbolicLink(temporary.paths.sessionSnapshotFile))
    }

    @Test func settingsThatAreNoReadableFileLoadTheDefaultsWithoutHanging() throws {
        for kind in ["fifo", "oversized"] {
            let temporary = TemporaryPaths()
            defer { temporary.remove() }
            let file = temporary.paths.settingsFile
            try FileManager.default.createDirectory(at: temporary.paths.configDirectory, withIntermediateDirectories: true)
            if kind == "fifo" {
                try makeFIFO(at: file)
            } else {
                try makeSparseFile(at: file, size: UInt64(AppSettings.maximumFileSize) + 1)
            }
            let settings = AppSettings(paths: temporary.paths)
            #expect(settings.loadError != nil, "\(kind)")
            #expect(settings.fontSize == AppSettings.defaultFontSize)
            // The first change moves it aside, whatever it is, then writes.
            settings.fontSize = 15
            #expect(settings.movedAsideFile != nil, "\(kind)")
            #expect(AppSettings(paths: temporary.paths).fontSize == 15)
        }
    }

    // MARK: - History beside a snapshot kept aside

    /// Saves a window whose terminal has scrollback; returns the history
    /// file's bytes.
    private func saveWindowWithHistory(_ temporary: TemporaryPaths, output: String) throws -> Data {
        let factory = FakeSurfaceFactory()
        let workspace = Workspace()
        workspace.surfaceFactory = factory
        let store = WorkspaceStore(workspace: workspace, paths: temporary.paths) { true }
        store.start()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 4242
        surface.foregroundPID = 4242
        surface.scrollback = output
        #expect(store.saveOnQuit().isSuccess)
        workspace.terminateAll()
        return try Data(contentsOf: temporary.paths.terminalHistoryFile)
    }

    /// The first autosave after an unreadable snapshot knows none of its
    /// keys; without this it pruned the history the snapshot points into.
    @Test func anUnreadableSnapshotTakesItsHistoryAsideWithIt() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let history = try saveWindowWithHistory(temporary, output: "$ old work\r\n")
        let corrupt = Data(#"{"windows":[{"future":true}]}"#.utf8)
        try corrupt.write(to: temporary.paths.sessionSnapshotFile)

        let store = makeStore(temporary)
        #expect(store.start() == .unreadable(preservedAt: temporary.paths.unreadableSessionSnapshotFile))
        #expect(try Data(contentsOf: temporary.paths.unreadableTerminalHistoryFile) == history)
        store.workspace.newProject()
        store.flushAutosave()
        #expect(store.saveOnQuit().isSuccess)
        store.workspace.terminateAll()
        #expect(try Data(contentsOf: temporary.paths.unreadableTerminalHistoryFile) == history)
        #expect(try Data(contentsOf: temporary.paths.unreadableSessionSnapshotFile) == corrupt)

        // Next time, one pair aside: the newer one, replacing the older.
        let newer = try saveWindowWithHistory(temporary, output: "$ new work\r\n")
        try corrupt.write(to: temporary.paths.sessionSnapshotFile)
        let again = makeStore(temporary)
        defer { again.stopAutosave() }
        #expect(again.start() == .unreadable(preservedAt: temporary.paths.unreadableSessionSnapshotFile))
        #expect(try Data(contentsOf: temporary.paths.unreadableTerminalHistoryFile) == newer)
        let names = try FileManager.default.contentsOfDirectory(atPath: temporary.paths.stateDirectory.path)
        let histories = Set(names.filter { $0.hasPrefix("terminal-history") })
        #expect(histories.isSubset(of: ["terminal-history.json", "terminal-history.json.unreadable"]))
    }

    /// A snapshot of browsers alone restores: its history file is not
    /// taken aside with it.
    @Test func aSnapshotOfBrowsersLeavesItsHistoryBe() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let history = Data(#"{"browser-key":"$ kept"}"#.utf8)
        try AppPaths.createDirectory(at: temporary.paths.stateDirectory)
        try history.write(to: temporary.paths.terminalHistoryFile)
        let browsers = Data(#"""
            {"windows":[{"projects":[{"tabs":[{"layout":{"pane":{"_0":{"content":{"browser":{"url":"https://example.com"}},"weight":1}}},"focusedPaneIndex":0}]}]}]}
            """#.utf8)
        try browsers.write(to: temporary.paths.sessionSnapshotFile)

        let store = makeStore(temporary)
        defer { store.stopAutosave() }
        #expect(store.start() == .restored)
        #expect(!FileManager.default.fileExists(atPath: temporary.paths.unrestorableTerminalHistoryFile.path))
        #expect(!FileManager.default.fileExists(atPath: temporary.paths.unrestorableSessionSnapshotFile.path))
    }

    /// A damaged history file was read as empty and replaced by the next
    /// save. It is moved aside once; the snapshot still restores.
    @Test func aDamagedHistoryFileIsMovedAsideOnce() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        _ = try saveWindowWithHistory(temporary, output: "$ work\r\n")
        let damaged = Data(#"{"key":"$ recoverable","#.utf8)
        try damaged.write(to: temporary.paths.terminalHistoryFile)

        let store = makeStore(temporary)
        #expect(store.start() == .restored)
        #expect(!store.isSavingSuspended)
        #expect(try Data(contentsOf: temporary.paths.damagedTerminalHistoryFile) == damaged)
        store.workspace.newProject()
        store.flushAutosave()
        #expect(store.saveOnQuit().isSuccess)
        store.workspace.terminateAll()

        // The next launch reads the fresh history and leaves the copy be.
        let again = makeStore(temporary)
        defer { again.stopAutosave() }
        #expect(again.start() == .restored)
        #expect(try Data(contentsOf: temporary.paths.damagedTerminalHistoryFile) == damaged)
        if case .unreadable = TerminalHistoryStore(paths: temporary.paths).read() {
            Issue.record("the history saved after the damaged one reads")
        }
    }

    // MARK: - Writing

    /// `mkstemp`'s 0600 is filtered by the umask; a mask clearing the
    /// owner's bits made snapshots no later launch could read.
    @Test func temporaryFilesAre0600WhateverTheUmask() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let destination = temporary.root.appendingPathComponent("snapshot.json")
        // Only around the one call, which does no I/O worth the name: the
        // mask is the whole process's, and other tests run beside this one.
        let previous = umask(0o600)
        let made = Result { try PrivateFile.makeTemporaryFile(beside: destination) }
        umask(previous)
        let (descriptor, path) = try made.get()
        defer {
            close(descriptor)
            unlink(path)
        }
        var status = stat()
        #expect(fstat(descriptor, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o600)
    }

    /// The kernel follows up to 40 links; so does a write through them.
    @Test func aChainOfFortyLinksIsWrittenThrough() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let target = temporary.root.appendingPathComponent("target")
        func link(_ number: Int) -> URL { temporary.root.appendingPathComponent("link-\(number)") }
        // link-1 → link-2 → … → link-41 → target, so link-1 starts a chain
        // of 41 links and link-2 one of exactly 40.
        try FileManager.default.createSymbolicLink(atPath: link(41).path, withDestinationPath: target.lastPathComponent)
        for number in (1...40).reversed() {
            try FileManager.default.createSymbolicLink(
                atPath: link(number).path, withDestinationPath: link(number + 1).lastPathComponent
            )
        }
        try PrivateFile.write(Data("forty".utf8), to: link(2))
        #expect(try String(contentsOf: target, encoding: .utf8) == "forty")
        #expect(PrivateFile.isSymbolicLink(link(2)))
        #expect(throws: POSIXError.self) { try PrivateFile.write(Data("41".utf8), to: link(1)) }
    }
}
