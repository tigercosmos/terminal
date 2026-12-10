//
//  FileTreeModelTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore

/// Removes the fixture trees a test made, at the end of that test (leaves
/// them in the temporary directory on Linux; see `ScratchCleanup`).
///
/// Not a `deinit` on the tree itself: a test that stops mentioning its tree
/// half way through — most of them do, since the model is what is being
/// driven — would otherwise have the directory deleted out from under the
/// model still reading it.
private final class TemporaryDirectories {
    var urls: [URL] = []
    deinit {
        for url in urls { ScratchCleanup.remove(url) }
    }
}

/// A throwaway directory tree, so renames, creates, and deletes run against a
/// real file system instead of a mocked one.
private final class FixtureTree {
    let url: URL

    init(_ layout: [String]) throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for entry in layout {
            let target = url.appendingPathComponent(entry)
            if entry.hasSuffix("/") {
                try FileManager.default.createDirectory(
                    at: target, withIntermediateDirectories: true
                )
            } else {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try Data(entry.utf8).write(to: target)
            }
        }
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(relativePath).path)
    }

    func path(_ relativePath: String) -> String {
        url.appendingPathComponent(relativePath).path
    }
}

/// Fills `directory` with `count` empty files, off the caller's actor.
///
/// The tests that need tens of thousands of files made them one Foundation
/// call at a time on the main actor, which every test in this suite shares.
/// On a four-core CI runner that held the actor for twenty to thirty-five
/// seconds, and the tests waiting on it with a wall-clock deadline ran out of
/// time without ever being given a turn. A bare `open` is also all an empty
/// file needs: Foundation's writers go through a temporary file and a rename.
private func fill(_ directory: URL, count: Int, name: @escaping @Sendable (Int) -> String) async throws {
    try await Task.detached {
        for index in 0..<count {
            let path = directory.path + "/" + name(index)
            let descriptor = open(path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            close(descriptor)
        }
    }.value
}

/// Renaming, creating, and deleting in the file tree touch the user's real
/// files, and every rejection they make is a message rather than a crash — so
/// "it refused, and said why" is the behavior, and it was previously only
/// observable by driving the sidebar with an alert on screen.
@MainActor
struct FileTreeModelTests {
    /// What the model would have put in an alert. Injected in place of the
    /// `NSAlert` the app supplies; see `FileTreeModel.FailureReporter`.
    private final class Failures {
        var reported: [(message: String, detail: String)] = []
    }

    private let temporary = TemporaryDirectories()

    private func makeTree(
        _ layout: [String]
    ) throws -> (FixtureTree, FileTreeModel, Failures) {
        let tree = try FixtureTree(layout)
        temporary.urls.append(tree.url)
        let failures = Failures()
        let model = FileTreeModel(reportFailure: { message, detail in
            failures.reported.append((message, detail))
        })
        model.sync(root: tree.url.path)
        return (tree, model, failures)
    }

    private func item(_ model: FileTreeModel, _ name: String) throws -> FileTreeModel.Item {
        try #require(
            model.items.first { $0.name == name },
            "no row named \(name) in \(model.items.map(\.name))"
        )
    }

    // MARK: - Rows

    @Test func theTreeListsWhatIsOnDisk() throws {
        let (_, model, _) = try makeTree(["b.txt", "a.txt", "sub/"])
        #expect(model.items.map(\.name).sorted() == ["a.txt", "b.txt", "sub"])
        #expect(try item(model, "sub").isDirectory)
        #expect(try !item(model, "a.txt").isDirectory)
        #expect(model.items.allSatisfy { $0.depth == 0 })
    }

    /// A directory's children appear only once it is expanded — the whole
    /// point of a lazily-expanded tree.
    @Test func expandingADirectoryRevealsItsChildren() throws {
        let (_, model, _) = try makeTree(["sub/inner.txt"])
        #expect(!model.items.contains { $0.name == "inner.txt" })

        model.toggle(try item(model, "sub"))
        #expect(model.isExpanded(try item(model, "sub")))
        let inner = try item(model, "inner.txt")
        #expect(inner.depth == 1)

        model.toggle(try item(model, "sub"))
        #expect(!model.items.contains { $0.name == "inner.txt" })
    }

    // MARK: - Renaming

    @Test func aRenameMovesTheFileAndReportsItsNewPath() throws {
        let (tree, model, failures) = try makeTree(["a.txt"])
        let renamed = model.rename(try item(model, "a.txt"), to: "b.txt")
        #expect(renamed == tree.path("b.txt"))
        #expect(tree.exists("b.txt"))
        #expect(!tree.exists("a.txt"))
        #expect(failures.reported.isEmpty)
        #expect(model.items.map(\.name) == ["b.txt"])
    }

    /// A name is one path component. Anything that would change *which*
    /// directory the file lands in is refused, with a reason.
    @Test func aNameThatWouldChangeDirectoriesIsRefused() throws {
        let (tree, model, failures) = try makeTree(["a.txt"])
        // Named uniquely so the check cannot be confused by anything else that
        // has ever been written beside the fixture.
        let escape = "escaped-\(UUID().uuidString).txt"
        for name in ["../\(escape)", "sub/a.txt", ".", ".."] {
            #expect(model.rename(try item(model, "a.txt"), to: name) == nil)
        }
        #expect(failures.reported.count == 4)
        #expect(failures.reported.allSatisfy { !$0.detail.isEmpty })
        #expect(tree.exists("a.txt"))
        #expect(!tree.exists("../\(escape)"))
    }

    /// Renaming onto a name that is taken would silently replace the other
    /// file, so it is refused instead.
    @Test func aRenameOntoAnExistingNameIsRefused() throws {
        let (tree, model, failures) = try makeTree(["a.txt", "b.txt"])
        #expect(model.rename(try item(model, "a.txt"), to: "b.txt") == nil)
        #expect(failures.reported.count == 1)
        #expect(tree.exists("a.txt"))
        #expect(tree.exists("b.txt"))
    }

    /// On a case-insensitive volume `foo` and `Foo` are the same file, so a
    /// case-only rename must not be read as a collision with itself.
    @Test func aCaseOnlyRenameIsNotACollision() throws {
        let (tree, model, failures) = try makeTree(["notes.txt"])
        #expect(model.rename(try item(model, "notes.txt"), to: "Notes.txt") != nil)
        #expect(failures.reported.isEmpty)
        #expect(tree.exists("Notes.txt"))
    }

    @Test func anEmptyOrUnchangedNameIsNotARenameAtAll() throws {
        let (_, model, failures) = try makeTree(["a.txt"])
        #expect(model.rename(try item(model, "a.txt"), to: "   ") == nil)
        #expect(model.rename(try item(model, "a.txt"), to: "a.txt") == nil)
        // Not an error either — the user simply did not change anything.
        #expect(failures.reported.isEmpty)
    }

    /// Expansion follows a renamed directory, including its expanded children,
    /// so the tree does not collapse under the user.
    @Test func expansionSurvivesADirectoryRename() throws {
        let (tree, model, _) = try makeTree(["sub/deeper/leaf.txt"])
        model.toggle(try item(model, "sub"))
        model.toggle(try item(model, "deeper"))
        #expect(model.items.contains { $0.name == "leaf.txt" })

        #expect(model.rename(try item(model, "sub"), to: "moved") != nil)
        #expect(model.isExpanded(try item(model, "moved")))
        #expect(model.isExpanded(try item(model, "deeper")))
        #expect(model.items.contains { $0.name == "leaf.txt" })
    }

    @Test func aRenameBeginsAndCancelsWithoutTouchingDisk() throws {
        let (tree, model, _) = try makeTree(["a.txt"])
        model.beginRename(try item(model, "a.txt"))
        #expect(model.renamingPath == tree.path("a.txt"))
        model.cancelRename()
        #expect(model.renamingPath == nil)
        #expect(tree.exists("a.txt"))
    }

    // MARK: - Creating

    @Test func aDraftBecomesAFileOnDisk() throws {
        let (tree, model, failures) = try makeTree([])
        model.beginNewFile(in: tree.url.path)
        #expect(model.draft?.isDirectory == false)
        #expect(model.items.contains { $0.isDraft })

        #expect(model.commitDraft(name: "new.txt") == tree.path("new.txt"))
        #expect(tree.exists("new.txt"))
        #expect(model.draft == nil)
        #expect(failures.reported.isEmpty)
    }

    @Test func aFolderDraftBecomesADirectory() throws {
        let (tree, model, _) = try makeTree([])
        model.beginNewFolder(in: tree.url.path)
        #expect(model.draft?.isDirectory == true)
        // A folder is created rather than opened, so nothing is returned.
        _ = model.commitDraft(name: "sub")
        #expect(tree.exists("sub"))
        #expect(try item(model, "sub").isDirectory)
    }

    @Test func aDraftIsRefusedTheSameNamesARenameIs() throws {
        let (tree, model, failures) = try makeTree(["taken.txt"])
        // Committing clears the draft either way, so each refusal needs its
        // own — which is also what the panel does after showing the alert.
        let escape = "escaped-\(UUID().uuidString).txt"
        model.beginNewFile(in: tree.url.path)
        #expect(model.commitDraft(name: "../\(escape)") == nil)
        model.beginNewFile(in: tree.url.path)
        #expect(model.commitDraft(name: "taken.txt") == nil)
        #expect(failures.reported.count == 2)
        #expect(!tree.exists("../\(escape)"))
    }

    @Test func aCancelledDraftLeavesNothingBehind() throws {
        let (tree, model, _) = try makeTree([])
        model.beginNewFile(in: tree.url.path)
        model.cancelDraft()
        #expect(model.draft == nil)
        #expect(!model.items.contains { $0.isDraft })
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.url.path).isEmpty)
    }

    // MARK: - Roots

    @Test func aTreeWithNoRootHasNoRows() throws {
        let (_, model, _) = try makeTree(["a.txt"])
        model.sync(root: "")
        #expect(model.items.isEmpty)
        #expect(model.rootPath.isEmpty)
    }

    /// The rows describe one machine. Pointing the tree at a host must not
    /// leave rows from wherever it was pointed before on screen, since those
    /// are not that host's files.
    @Test func movingToARemoteHostDropsTheLocalRows() throws {
        let (_, model, _) = try makeTree(["a.txt"])
        #expect(!model.items.isEmpty)
        #expect(model.isEditable)

        let destination = RemoteShellDestination(destination: "example.test", reachOptions: [])
        model.sync(remote: destination, directory: nil)
        #expect(model.items.isEmpty)
        #expect(model.remoteHost == "example.test")
        #expect(model.remoteDestination == destination)
        // Renaming and deleting are for this machine only.
        #expect(!model.isEditable)
    }

    /// Editing is refused wholesale on a remote tree rather than per action,
    /// so nothing can reach the file system with a path from another machine.
    @Test func aRemoteTreeRefusesEveryEdit() throws {
        let (tree, model, failures) = try makeTree(["a.txt"])
        let local = try item(model, "a.txt")
        model.sync(
            remote: RemoteShellDestination(destination: "example.test", reachOptions: []),
            directory: "/srv"
        )
        #expect(model.rename(local, to: "b.txt") == nil)
        model.moveToTrash(local)
        #expect(tree.exists("a.txt"))
        #expect(failures.reported.isEmpty)
    }

    // MARK: - Listing on a worker

    /// The tree as the Linux panel builds it: local listings read on a
    /// worker, a rebuild waiting at most `wait` for them.
    private func makeWorkerTree(
        _ layout: [String], wait: TimeInterval = 0.05
    ) throws -> (FixtureTree, FileTreeModel) {
        let tree = try FixtureTree(layout)
        temporary.urls.append(tree.url)
        let model = FileTreeModel(reportFailure: { _, _ in }, localListingWait: wait)
        model.sync(root: tree.url.path)
        return (tree, model)
    }

    /// Turns the main actor until `condition` holds or `seconds` pass.
    private func eventually(seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// A small folder is drawn in the same turn as ever: the wait covers it.
    @Test func aWorkerListingOfASmallFolderArrivesWithinTheWait() throws {
        let (_, model) = try makeWorkerTree(["b.txt", "a.txt", "sub/inner.txt", ".git/HEAD"], wait: 2)
        #expect(model.status == .ready)
        #expect(model.items.map(\.name) == ["sub", "a.txt", "b.txt"])
        model.toggle(try item(model, "sub"))
        #expect(model.items.map(\.name) == ["sub", "inner.txt", "a.txt", "b.txt"])
        #expect(!model.isLoading(try item(model, "sub")))
    }

    /// Opening a folder of tens of thousands of entries listed, stat'd and
    /// sorted them all on the main thread — about a second at fifty thousand,
    /// unbounded on a mount that stops answering — with the whole window
    /// frozen behind it. Read on a worker, the click returns at once, the
    /// folder says it is loading, and the main actor stays free to run until
    /// the rows land.
    @Test func aLargeFolderIsReadWithoutHoldingTheMainActor() async throws {
        let count = 40_000
        let (tree, model) = try makeWorkerTree(["small.txt", "big/"], wait: 0.01)
        let big = tree.url.appendingPathComponent("big", isDirectory: true)
        try await fill(big, count: count) { "file-\($0).txt" }
        #expect(model.items.map(\.name) == ["big", "small.txt"])

        let start = Date()
        model.toggle(try item(model, "big"))
        let blocked = Date().timeIntervalSince(start)
        #expect(blocked < 0.25, "opening the folder held the main actor for \(blocked)s")
        #expect(model.isLoading(try item(model, "big")))
        #expect(model.items.count == 2)

        // The main actor keeps turning while the listing is read.
        var turns = 0
        let arrived = await eventually {
            turns += 1
            return model.items.count == count + 2
        }
        #expect(arrived)
        #expect(turns > 1)
        #expect(!model.isLoading(try item(model, "big")))
        #expect(model.items[1].name == "file-0.txt" && model.items[1].depth == 1)
        // Finder's order, not byte order: file-2 before file-10.
        let names = model.items.map(\.name)
        #expect(try #require(names.firstIndex(of: "file-2.txt")) < #require(names.firstIndex(of: "file-10.txt")))
    }

    /// A root still being read says so, rather than look like an empty folder.
    @Test func aRootStillBeingReadIsLoading() async throws {
        let tree = try FixtureTree([])
        try await fill(tree.url, count: 20_000) { "file-\($0)" }
        temporary.urls.append(tree.url)
        let model = FileTreeModel(reportFailure: { _, _ in }, localListingWait: 0)
        model.sync(root: tree.url.path)
        #expect(model.status == .loading)
        #expect(model.items.isEmpty)
        #expect(await eventually { model.status == .ready && model.items.count == 20_000 })
    }

    /// A refresh shows what was there until the new listing lands, and a
    /// change the tree made itself is read again at once.
    @Test func aWorkerTreeFollowsTheDisk() async throws {
        let (tree, model) = try makeWorkerTree(["a.txt"], wait: 2)
        FileManager.default.createFile(atPath: tree.path("b.txt"), contents: nil)
        model.sync(root: tree.url.path)
        #expect(await eventually { model.items.map(\.name) == ["a.txt", "b.txt"] })
        #expect(model.rename(try item(model, "b.txt"), to: "c.txt") == tree.path("c.txt"))
        #expect(model.items.map(\.name) == ["a.txt", "c.txt"])
    }

    /// A folder slow to list is not re-read on every sync; its last listing
    /// is shown for a while instead. That listing predates the sync, and
    /// nothing read the folder again once the while was up, so the tree kept
    /// a pre-sync snapshot until some later sync happened to come. Here the
    /// small folder is made to count as slow, with a one-second window.
    @Test func aThrottledListingIsReadAgainWhenItsWindowEnds() async throws {
        let (tree, model) = try makeWorkerTree(["a.txt"], wait: 2)
        model.repeatWindow = { _ in 1 }
        FileManager.default.createFile(atPath: tree.path("b.txt"), contents: nil)
        model.sync(root: tree.url.path)
        // Within the window: the listing already held.
        #expect(model.items.map(\.name) == ["a.txt"])
        // After it, with no further sync.
        #expect(await eventually(seconds: 30) { model.items.map(\.name) == ["a.txt", "b.txt"] })
    }

    /// Revealing a file opens every folder on the way, though none of them
    /// is a row until the one above it has been read.
    @Test func revealingAFileOpensTheFoldersOnTheWay() async throws {
        let (tree, model) = try makeWorkerTree(["one/two/three/file.txt", "one/other.txt"], wait: 0)
        #expect(await eventually { model.items.map(\.name) == ["one"] })
        model.expandAncestors(of: tree.path("one/two/three/file.txt"))
        #expect(await eventually { model.items.contains { $0.path == tree.path("one/two/three/file.txt") } })
        #expect(model.items.map(\.name) == ["one", "two", "three", "file.txt", "other.txt"])
        // A path outside the tree opens nothing.
        model.expandAncestors(of: "/elsewhere/file.txt")
        #expect(model.items.count == 5)
    }
}
