//
//  ProjectFileIndexTests.swift
//  TerminalLinux
//

import Foundation
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellPalette

/// The file index on throwaway trees and a throwaway repository: what it
/// lists, its bounds, symbolic links, and cancellation. No display needed.
@Suite(.serialized)
struct ProjectFileIndexTests {
    private func paths(_ files: [ProjectFile]) -> Set<String> { Set(files.map(\.relativePath)) }

    @Test func walkListsRegularFilesAndSkipsGitMetadata() throws {
        let root = try makeScratchDirectory("walk")
        try write("README.md", in: root)
        try write("src/main.swift", in: root)
        try write("src/deep/er/util.swift", in: root)
        try write(".git/config", in: root)
        try write("vendor/.git/HEAD", in: root)
        let files = ProjectFileIndex.walk(root, limits: .init())
        #expect(paths(files) == ["README.md", "src/main.swift", "src/deep/er/util.swift"])
        let main = try #require(files.first { $0.name == "main.swift" })
        #expect(main.absolutePath == root + "/src/main.swift")
    }

    /// The index orders its files as a file manager lists the paths, for the
    /// ranking's tie-break, without reordering what it listed.
    @Test func filesAreOrderedAsAFileManagerWould() throws {
        let root = try makeScratchDirectory("order")
        for name in ["file10.txt", "file2.txt", "File1.txt", "a/file3.txt"] { try write(name, in: root) }
        let listed = ProjectFileIndex.inListingOrder(ProjectFileIndex.load(root: root))
        #expect(listed.map(\.order) == [0, 1, 2, 3])
        let files = try #require(ProjectFileIndex.ordered(listed))
        #expect(files.map(\.relativePath) == listed.map(\.relativePath))
        let byOrder = files.sorted { $0.order < $1.order }.map(\.relativePath)
        #expect(byOrder == ["a/file3.txt", "File1.txt", "file2.txt", "file10.txt"])

        // Paths the comparison calls equal keep their listing order.
        let same = ProjectFileIndex.ordered([file("b.txt"), file("b.txt"), file("a.txt")])
        #expect(same?.map(\.order) == [1, 2, 0])
    }

    /// An index abandoned by a `cd` stops sorting part way: the ordering
    /// checks for cancellation between chunks of comparisons.
    @Test func orderingStopsWhenCancelled() async {
        let files = (0..<4000).map { file("dir\($0 % 97)/file\($0).txt") }
        let gate = Gate()
        let sorting = Task.detached { () -> [ProjectFile]? in
            gate.wait()
            return ProjectFileIndex.ordered(files)
        }
        sorting.cancel()
        gate.open()
        #expect(await sorting.value == nil)
        // Not cancelled, the same files are ordered in full.
        #expect(ProjectFileIndex.ordered(files)?.count == files.count)
    }

    /// The files reach the palette as soon as they are listed, ties ranking in
    /// listing order; the ordered list replaces them when the sort ends.
    @Test func listedFilesArriveBeforeTheyAreOrdered() async throws {
        let indexer = PaletteFileIndexer()
        indexer.load = { root, _ in
            ["file10.txt", "file2.txt", "file1.txt"].map { ProjectFile(relativePath: $0, root: root) }
        }
        let gate = Gate()
        indexer.order = { files in
            gate.wait()
            return ProjectFileIndex.ordered(files)
        }
        var changes = 0
        indexer.onChange = { changes += 1 }
        func ranked() -> [String] {
            var buffer = FuzzyBuffer()
            return PaletteRanking.matchingFiles(indexer.files, FuzzyQuery("file"), buffer: &buffer)
                .map(\.file.relativePath)
        }

        indexer.request("/r")
        await indexer.pendingTask?.value
        #expect(indexer.isOrdering)
        #expect(changes == 1)
        #expect(ranked() == ["file10.txt", "file2.txt", "file1.txt"])
        let revision = indexer.filesRevision

        gate.open()
        await indexer.waitUntilSettled()
        #expect(!indexer.isOrdering)
        #expect(changes == 2)
        #expect(indexer.filesRevision != revision)
        #expect(ranked() == ["file1.txt", "file2.txt", "file10.txt"])
    }

    /// An ordering still running when the root changes, or the palette
    /// closes, is cancelled and never delivered.
    @Test func anAbandonedOrderingIsNotDelivered() async throws {
        let indexer = PaletteFileIndexer()
        indexer.load = { root, _ in
            ["b\(root.dropFirst()).txt", "a\(root.dropFirst()).txt"].map { ProjectFile(relativePath: $0, root: root) }
        }
        let gate = Gate()
        let cancelled = LoadLog()
        indexer.order = { files in
            gate.wait()
            if Task.isCancelled { cancelled.begin(files[0].root) }
            return ProjectFileIndex.ordered(files)
        }
        var changes = 0
        indexer.onChange = { changes += 1 }

        indexer.request("/one")
        await indexer.pendingTask?.value
        #expect(indexer.isOrdering)
        indexer.cancel()
        #expect(!indexer.isOrdering)
        gate.open()
        // Long enough for the abandoned sort to end and try to deliver.
        try await Task.sleep(for: .milliseconds(200))
        #expect(cancelled.roots == ["/one"])
        #expect(changes == 1)
        #expect(indexer.files.map(\.relativePath) == ["bone.txt", "aone.txt"])
    }

    /// Links are never followed out of the root, and a linked directory is
    /// never descended into, even inside it.
    @Test func walkNeverFollowsLinksOutOfTheRoot() throws {
        let outside = try makeScratchDirectory("outside")
        try write("secret.txt", in: outside)
        try write("tree/other.txt", in: outside)
        let root = try makeScratchDirectory("links")
        try write("real/inside.txt", in: root)
        let manager = FileManager.default
        try manager.createSymbolicLink(atPath: root + "/to-secret.txt", withDestinationPath: outside + "/secret.txt")
        try manager.createSymbolicLink(atPath: root + "/to-tree", withDestinationPath: outside + "/tree")
        try manager.createSymbolicLink(atPath: root + "/to-inside.txt", withDestinationPath: root + "/real/inside.txt")
        try manager.createSymbolicLink(atPath: root + "/to-real", withDestinationPath: root + "/real")
        try manager.createSymbolicLink(atPath: root + "/dangling", withDestinationPath: root + "/nothing-here")
        let files = ProjectFileIndex.walk(root, limits: .init())
        #expect(paths(files) == ["real/inside.txt", "to-inside.txt"])
    }

    @Test func walkStopsAtItsBounds() throws {
        let root = try makeScratchDirectory("bounds")
        for index in 0..<20 { try write("flat/f\(index).txt", in: root) }
        try write("a/b/c/d/e/deep.txt", in: root)

        var limits = ProjectFileIndex.Limits()
        limits.maxFiles = 5
        #expect(ProjectFileIndex.walk(root, limits: limits).count == 5)

        limits = ProjectFileIndex.Limits()
        limits.maxDepth = 3
        #expect(!paths(ProjectFileIndex.walk(root, limits: limits)).contains("a/b/c/d/e/deep.txt"))
        limits.maxDepth = 6
        #expect(paths(ProjectFileIndex.walk(root, limits: limits)).contains("a/b/c/d/e/deep.txt"))

        limits = ProjectFileIndex.Limits()
        limits.maxDirectories = 1
        // Only the root itself is read: no file below it.
        #expect(ProjectFileIndex.walk(root, limits: limits).isEmpty)
    }

    /// Git's list: tracked and untracked files, not ignored ones, not a
    /// tracked file deleted since, and no link pointing out of the root.
    @Test func gitListsTrackedAndUntrackedButNotIgnoredFiles() throws {
        let outside = try makeScratchDirectory("git-outside")
        try write("secret.txt", in: outside)
        let root = try makeRepository("repo")
        try write(".gitignore", in: root, contents: "*.log\nbuild/\n")
        try write("src/app.swift", in: root)
        try write("gone.txt", in: root)
        try FileManager.default.createSymbolicLink(atPath: root + "/escape", withDestinationPath: outside + "/secret.txt")
        try FileManager.default.createSymbolicLink(atPath: root + "/alias.swift", withDestinationPath: root + "/src/app.swift")
        try git(["add", "-A"], in: root)
        try git(["commit", "-q", "-m", "initial"], in: root)
        #expect(unlink(root + "/gone.txt") == 0)
        try write("notes.md", in: root)
        try write("debug.log", in: root)
        try write("build/out.o", in: root)

        let files = ProjectFileIndex.load(root: root)
        #expect(paths(files) == [".gitignore", "src/app.swift", "alias.swift", "notes.md"])
    }

    @Test func gitOutputIsBoundedByTheFileLimit() throws {
        let root = try makeRepository("repo-limit")
        for index in 0..<12 { try write("f\(index).txt", in: root) }
        var limits = ProjectFileIndex.Limits()
        limits.maxFiles = 4
        #expect(ProjectFileIndex.load(root: root, limits: limits).count == 4)
    }

    @Test func anIndexCancelledBeforeItRunsListsNothing() async throws {
        let root = try makeScratchDirectory("cancel")
        for index in 0..<50 { try write("d\(index % 5)/f\(index).txt", in: root) }
        let task = Task.detached { () -> [ProjectFile] in
            while !Task.isCancelled { await Task.yield() }
            return ProjectFileIndex.walk(root, limits: .init())
        }
        task.cancel()
        #expect(await task.value.isEmpty)

        let repository = try makeRepository("cancel-repo")
        try write("a.txt", in: repository)
        let gitTask = Task.detached { () -> [ProjectFile] in
            while !Task.isCancelled { await Task.yield() }
            return ProjectFileIndex.load(root: repository)
        }
        gitTask.cancel()
        #expect(await gitTask.value.isEmpty)
    }

    /// A request for a new root drops the one in progress, whose answer is
    /// never shown; the new root is indexed once that run has ended.
    @Test func theIndexerDropsAnswersForARootNoLongerWanted() async throws {
        let indexer = PaletteFileIndexer()
        let gate = Gate()
        let started = LoadLog()
        indexer.load = { root, _ in
            started.begin(root)
            defer { started.end() }
            if root == "/slow" { gate.wait() }
            return [ProjectFile(relativePath: root == "/slow" ? "slow.txt" : "fast.txt", root: root)]
        }
        var changes = 0
        indexer.onChange = { changes += 1 }

        indexer.request("/slow")
        #expect(indexer.isIndexing)
        indexer.request("/fast")
        #expect(indexer.isIndexing)
        #expect(indexer.files.isEmpty)
        gate.open()
        await indexer.waitUntilSettled()
        #expect(indexer.files.map(\.relativePath) == ["fast.txt"])
        #expect(changes == 1)
        #expect(started.roots == ["/slow", "/fast"])

        // The same root again is not indexed twice; after `cancel` it is.
        indexer.request("/fast")
        #expect(indexer.pendingTask == nil || !indexer.isIndexing)
        indexer.cancel()
        #expect(indexer.root == nil && !indexer.isIndexing)
    }

    /// A program changing its directory over and over while the palette is
    /// open: one index runs at a time — an abandoned Git listing is not
    /// killed, so a new one waits for it — and of the roots asked for
    /// meanwhile only the latest is indexed.
    @Test func rapidRootChangesRunOneIndexAtATime() async throws {
        let indexer = PaletteFileIndexer()
        let gate = Gate()
        let log = LoadLog()
        indexer.load = { root, _ in
            log.begin(root)
            defer { log.end() }
            if root == "/r0" { gate.wait() }
            return [ProjectFile(relativePath: "\(root.dropFirst()).txt", root: root)]
        }
        for index in 0..<20 { indexer.request("/r\(index)") }
        // Give a second run every chance to start, were it going to.
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.roots == ["/r0"])
        gate.open()
        await indexer.waitUntilSettled()
        #expect(log.roots == ["/r0", "/r19"])
        #expect(log.mostAtOnce == 1)
        #expect(indexer.files.map(\.relativePath) == ["r19.txt"])

        // Closed and opened again while a run is still going: the reopened
        // palette's root is indexed afresh once it ends.
        let again = Gate()
        let first = LoadLog()
        indexer.load = { root, _ in
            log.begin(root)
            first.begin(root)
            defer { log.end() }
            // Only the first run is held; the one after it runs through.
            if first.roots.count == 1 { again.wait() }
            return [ProjectFile(relativePath: "\(root.dropFirst()).txt", root: root)]
        }
        indexer.request("/held")
        indexer.cancel()
        indexer.request("/held")
        again.open()
        await indexer.waitUntilSettled()
        #expect(indexer.files.map(\.relativePath) == ["held.txt"])
        #expect(log.roots.suffix(2) == ["/held", "/held"])
        #expect(log.mostAtOnce == 1)
    }

    @Test func theRootIsTheProjectsPinButNeverHome() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let pinned = try makeScratchDirectory("pinned")
        project.setCustomDirectory(pinned)
        #expect(ProjectFileIndex.root(for: workspace) == pinned)
        // The app's home (`$HOME` first), which a throwaway `HOME` moves;
        // `NSHomeDirectory()` on Linux would name the real one.
        let home = AppPaths.home()
        #expect(ProjectFileIndex.localRoot(home) == nil)
        #expect(ProjectFileIndex.localRoot(home + "/") == nil)
        #expect(ProjectFileIndex.root(for: Workspace()) == nil)
    }
}

/// Holds a background index until the test lets it go.
final class Gate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    nonisolated func wait() { semaphore.wait() }
    nonisolated func open() { semaphore.signal() }
}

/// Which roots a test's index ran for, and how many ran at once at most.
final class LoadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var started: [String] = []
    private var running = 0
    private var most = 0

    nonisolated func begin(_ root: String) {
        lock.lock()
        started.append(root)
        running += 1
        most = max(most, running)
        lock.unlock()
    }

    nonisolated func end() {
        lock.lock()
        running -= 1
        lock.unlock()
    }

    nonisolated var roots: [String] {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    nonisolated var mostAtOnce: Int {
        lock.lock()
        defer { lock.unlock() }
        return most
    }
}
