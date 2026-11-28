//
//  ConfinementTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// A file the user chose, held to what it was checked to be: a swap made
/// after the check — the file, or a directory above it, replaced by a link
/// out of the project — is refused at the read and at the save rather than
/// followed. Each test has a project directory and an "outside" directory
/// of its own under the temporary directory, left behind rather than
/// deleted.
struct ConfinementTests {
    let project: String
    let outside: String

    init() throws {
        let base = ScratchDirectory.make(prefix: "confinement").path
        project = base + "/project"
        outside = base + "/outside"
        for directory in [project + "/sub", outside + "/sub"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
    }

    private func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func contents(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    /// Replaces `path` by a link to `target`, the way an agent would: a
    /// rename over it, so there is no moment without either.
    private func swap(_ path: String, forLinkTo target: String) {
        let link = path + ".link"
        #expect(symlink(target, link) == 0)
        #expect(rename(link, path) == 0)
    }

    // MARK: - The check

    @Test func theCheckTakesOnlyARegularFileInsideTheRoot() throws {
        try write("inside\n", to: project + "/a.txt")
        try write("secret\n", to: outside + "/secret.txt")
        symlink(outside + "/secret.txt", project + "/out.txt")
        symlink("a.txt", project + "/in.txt")
        let root = try #require(FileConfinement.resolved(project))
        #expect(FileConfinement.file(project + "/a.txt", inside: project)?.root == root)
        #expect(FileConfinement.file(project + "/in.txt", inside: project) != nil, "a link that stays inside")
        #expect(FileConfinement.file(project + "/out.txt", inside: project) == nil)
        #expect(FileConfinement.file(project + "/sub", inside: project) == nil, "not a directory")
        #expect(FileConfinement.file(project + "/missing", inside: project) == nil)

        // The Files panel and a terminal's link: a link out of the root,
        // which the user saw and chose, is held to where it leads.
        let resolvedOutside = try #require(FileConfinement.resolved(outside))
        #expect(FileConfinement.forOpening(project + "/out.txt", under: project).root == resolvedOutside)
        #expect(FileConfinement.forOpening(project + "/a.txt", under: project).root == root)
        #expect(FileConfinement.forOpening(project + "/sub/new.txt", under: project).root == root,
                "nothing there yet: still the root")
        #expect(FileConfinement.forOpening(project + "/a.txt", under: nil).root == root, "a link's own folder")
    }

    // MARK: - Reading

    /// The file swapped between the check and the first read: the read
    /// opens the link's target, sees it is not the file checked, and shows
    /// nothing of it.
    @Test func aFileSwappedAfterTheCheckIsNotRead() async throws {
        let path = project + "/a.txt"
        try write("inside\n", to: path)
        try write("secret\n", to: outside + "/secret.txt")
        let confinement = try #require(FileConfinement.file(path, inside: project))
        swap(path, forLinkTo: outside + "/secret.txt")

        let document = FileDocument(path: path, confinement: confinement)
        await document.loadIfNeeded()?.value
        #expect(document.content == .unavailable(FileConfinement.replacedMessage))
        #expect(document.text.isEmpty)
    }

    /// A directory above it swapped after the first read: a later read is
    /// refused for leading outside, even to a file that looks the same.
    @Test func aDirectorySwappedAfterTheFirstReadIsNotFollowed() async throws {
        let path = project + "/sub/config"
        try write("inside\n", to: path)
        try write("outside\n", to: outside + "/sub/config")
        let document = FileDocument(path: path, confinement: try #require(FileConfinement.file(path, inside: project)))
        await document.loadIfNeeded()?.value
        #expect(document.content == .text && document.text == "inside\n")

        #expect(rename(project + "/sub", project + "/sub.old") == 0)
        #expect(symlink(outside + "/sub", project + "/sub") == 0)
        await document.reloadFromDiskIfClean()?.value
        #expect(document.content == .unavailable(FileConfinement.outsideMessage))
    }

    /// An agent's atomic save gives the file a new inode: once the chosen
    /// file has been read, that is an ordinary reload, not a refusal.
    @Test func anAtomicReplaceInsideTheRootStillReloads() async throws {
        let path = project + "/a.txt"
        try write("one\n", to: path)
        let document = FileDocument(path: path, confinement: try #require(FileConfinement.file(path, inside: project)))
        await document.loadIfNeeded()?.value
        try write("two\n", to: project + "/a.txt.new")
        #expect(rename(project + "/a.txt.new", path) == 0)
        await document.reloadFromDiskIfClean()?.value
        #expect(document.content == .text && document.text == "two\n")
    }

    // MARK: - Saving

    /// The directory swapped after the read: even Overwrite, which skips the
    /// conflict check, does not write the file the link leads to.
    @Test func aSaveIsNotCarriedOutOfTheRoot() async throws {
        let path = project + "/sub/config"
        try write("inside\n", to: path)
        try write("outside\n", to: outside + "/sub/config")
        let document = FileDocument(path: path, confinement: try #require(FileConfinement.file(path, inside: project)))
        await document.loadIfNeeded()?.value
        document.setText("mine\n")

        #expect(rename(project + "/sub", project + "/sub.old") == 0)
        #expect(symlink(outside + "/sub", project + "/sub") == 0)
        #expect(!document.saveOverwritingChanges())
        #expect(document.saveError == FileConfinement.outsideMessage)
        #expect(contents(outside + "/sub/config") == "outside\n", "the outside file is untouched")
        #expect(contents(project + "/sub.old/config") == "inside\n")
        #expect(document.isDirty)
    }

    /// A confined save goes through the directory's descriptor and lands
    /// where an ordinary one would — by a rename, or in place for a file
    /// with another hard link — and reports the file's fingerprint.
    @Test(arguments: [false, true])
    func aConfinedSaveWritesTheFile(hardLinked: Bool) async throws {
        let path = project + "/sub/notes.txt"
        try write("old\n", to: path)
        if hardLinked { link(path, project + "/notes-link.txt") }
        let document = FileDocument(path: path, confinement: try #require(FileConfinement.file(path, inside: project)))
        await document.loadIfNeeded()?.value
        document.setText("new\n")
        if hardLinked {
            // Asked first (`aFileWithOtherHardLinksAsksBeforeItsFirstSave`).
            #expect(!document.save())
            #expect(document.saveOverwritingChanges(), "\(document.saveError ?? "")")
        } else {
            #expect(document.save(), "\(document.saveError ?? "")")
        }
        #expect(contents(path) == "new\n")
        if hardLinked { #expect(contents(project + "/notes-link.txt") == "new\n") }
        #expect(!document.isDirty && document.outsideChange(at: path) == .none)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: project + "/sub")) ?? []) == ["notes.txt"])
    }

    /// The name swapped for a link between the save's own look and the
    /// writer's: the writer refuses, before a byte is written.
    @Test func theWriterRefusesANameThatIsNoLongerTheFileExpected() throws {
        let path = project + "/a.txt"
        try write("inside\n", to: path)
        try write("secret\n", to: outside + "/secret.txt")
        var info = stat()
        #expect(stat(path, &info) == 0)
        let expected = FileWriter.Expectation.file(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
        swap(path, forLinkTo: outside + "/secret.txt")
        #expect(throws: FileConfinement.Violation.replaced) {
            try FileWriter.write(Data("mine\n".utf8), toResolved: path, expecting: expected)
        }
        #expect(contents(outside + "/secret.txt") == "secret\n")
        // A deleted file made again, but something appeared there meanwhile.
        try write("theirs\n", to: project + "/new.txt")
        #expect(throws: FileConfinement.Violation.replaced) {
            try FileWriter.write(Data("mine\n".utf8), toResolved: project + "/new.txt", expecting: .nothing)
        }
        #expect(contents(project + "/new.txt") == "theirs\n")
    }

    /// The Files panel's own rename may take the file out of the old root:
    /// the user's move, so the document follows it there.
    @Test func aRenameByTerminalMovesTheConfinementWithIt() async throws {
        let path = project + "/a.txt"
        try write("inside\n", to: path)
        let document = FileDocument(path: path, confinement: try #require(FileConfinement.file(path, inside: project)))
        await document.loadIfNeeded()?.value
        #expect(rename(path, outside + "/a.txt") == 0)
        document.updatePath(outside + "/a.txt")
        #expect(document.confinement?.root == FileConfinement.resolved(outside))
        document.setText("moved\n")
        #expect(document.save(), "\(document.saveError ?? "")")
        #expect(contents(outside + "/a.txt") == "moved\n")
    }

    // MARK: - Opening

    /// The open entry point hands the check to the document — a new one, or
    /// one already open for that path that has not been read yet.
    @Test func openingAFileHandsTheCheckToItsDocument() throws {
        let path = project + "/a.txt"
        try write("inside\n", to: path)
        let confinement = try #require(FileConfinement.file(path, inside: project))
        let (workspace, _) = makeWorkspace()
        let file = try #require(workspace.openFile(path, confinement: confinement))
        #expect(file.document.confinement == confinement)

        let other = project + "/b.txt"
        try write("b\n", to: other)
        let unread = try #require(workspace.openFile(other))
        #expect(unread.document.confinement?.root == FileConfinement.resolved(project), "opened unchecked: its own folder")
        let checked = try #require(FileConfinement.file(other, inside: project))
        #expect(workspace.openFile(other, confinement: checked) === unread)
        #expect(unread.document.confinement == checked, "adopted before its first read")
    }

    // MARK: - Every way a document is made

    /// Moves `project/sub` aside and puts a link to `outside/sub` in its
    /// place, as an agent could at any moment.
    private func swapSubForALinkOut() {
        #expect(rename(project + "/sub", project + "/sub.old") == 0)
        #expect(symlink(outside + "/sub", project + "/sub") == 0)
    }

    /// A comparison's working-tree column — editable — is held to its
    /// repository from the start: a directory in the tree swapped for a
    /// link out of it carries no save there, from the diff or from an
    /// editor tab that shares the document.
    @Test func aComparisonsWorkingFileIsHeldToItsRepository() async throws {
        let path = project + "/sub/config"
        try write("inside\n", to: path)
        try write("outside\n", to: outside + "/sub/config")
        let (workspace, _) = makeWorkspace()
        let compare = try #require(workspace.selectedProject).openDiff(
            repository: GitDirectory(project), path: "sub/config", staged: false, untracked: false
        )
        #expect(compare.document.confinement?.root == FileConfinement.resolved(project))
        await compare.document.loadIfNeeded()?.value
        #expect(compare.document.text == "inside\n")
        let editor = try #require(workspace.openFile(path))
        #expect(editor.document === compare.document, "one document")
        compare.document.setText("mine\n")

        swapSubForALinkOut()
        #expect(!compare.save())
        #expect(!editor.document.saveOverwritingChanges())
        #expect(compare.document.saveError == FileConfinement.outsideMessage)
        #expect(contents(outside + "/sub/config") == "outside\n", "the outside file is untouched")
    }

    /// A restored tab is held to its project — its pinned directory, or the
    /// directory its terminals were in — and a file outside every one of
    /// them to its own directory.
    @Test func aRestoredFileIsHeldToItsProject() async throws {
        let inside = project + "/sub/config", elsewhere = outside + "/notes.txt"
        try write("inside\n", to: inside)
        try write("outside\n", to: outside + "/sub/config")
        try write("notes\n", to: elsewhere)
        func tab(_ content: ProjectSnapshot.PaneContentSnapshot) -> ProjectSnapshot.TabSnapshot {
            ProjectSnapshot.TabSnapshot(layout: .pane(ProjectSnapshot.PaneSnapshot(content: content, weight: 1)), focusedPaneIndex: 0)
        }
        func file(_ path: String) -> ProjectSnapshot.PaneContentSnapshot {
            .file(path: path, editorState: nil, remoteHost: nil)
        }
        let snapshot = SessionSnapshot(projects: [
            ProjectSnapshot(customName: nil, customDirectory: project, tabs: [tab(file(inside)), tab(file(elsewhere))]),
            // Its file's tab first, its terminal's after.
            ProjectSnapshot(customName: nil, customDirectory: nil, tabs: [
                tab(file(project + "/sub/config")), tab(.session(workingDirectory: project)),
            ]),
        ])
        let workspace = Workspace()
        workspace.surfaceFactory = FakeSurfaceFactory()
        #expect(workspace.restore(from: snapshot))
        let documents = workspace.projects.flatMap { $0.tabs.flatMap(\.allContents) }.compactMap(\.editedDocument)
        try #require(documents.count == 3)
        #expect(documents[0] === documents[2], "the two tabs of one file share a document")
        #expect(documents[0].confinement?.root == FileConfinement.resolved(project))
        #expect(documents[1].confinement?.root == FileConfinement.resolved(outside))
        #expect(Project.restoreRoots(of: snapshot.projects[1]) == [project])

        let restored = documents[0]
        await restored.loadIfNeeded()?.value
        restored.setText("mine\n")
        swapSubForALinkOut()
        #expect(!restored.saveOverwritingChanges())
        #expect(restored.saveError == FileConfinement.outsideMessage)
        #expect(contents(outside + "/sub/config") == "outside\n")
    }

    /// A check made later — the palette finding a tab that is open already —
    /// is taken by a document read before it only when it checked the very
    /// file the document holds, and never loosens a folder it is held to.
    @Test func aLaterCheckAttachesOnlyToTheFileItChecked() async throws {
        let path = project + "/sub/config"
        try write("inside\n", to: path)
        try write("outside\n", to: outside + "/sub/config")
        let document = FileDocument(path: path)
        await document.loadIfNeeded()?.value
        #expect(document.confinement == nil, "made here without one")

        let otherFile = try #require(FileConfinement.file(outside + "/sub/config", inside: outside))
        #expect(!document.confine(otherFile), "a check of another file says nothing about these bytes")
        let checked = try #require(FileConfinement.file(path, inside: project))
        #expect(document.confine(checked))
        #expect(document.confinement?.root == FileConfinement.resolved(project))
        let wider = try #require(FileConfinement.file(path, inside: project + "/.."))
        #expect(!document.confine(wider) && document.confinement?.root == FileConfinement.resolved(project))

        document.setText("mine\n")
        swapSubForALinkOut()
        #expect(!document.saveOverwritingChanges())
        #expect(document.saveError == FileConfinement.outsideMessage)
        #expect(contents(outside + "/sub/config") == "outside\n")

        // Replaced since the read — an agent's atomic save — and checked
        // then: not the file read, so not taken.
        let fresh = project + "/fresh.txt"
        try write("one\n", to: fresh)
        let reread = FileDocument(path: fresh)
        await reread.loadIfNeeded()?.value
        try write("two\n", to: fresh + ".new")
        #expect(rename(fresh + ".new", fresh) == 0)
        #expect(!reread.confine(try #require(FileConfinement.file(fresh, inside: project))))
    }

    /// A file with other hard links is written in place, so a save changes
    /// it under every name — one outside the project included, which no
    /// check of this path sees. The first save asks, naming how many; the
    /// bar's Overwrite answers, once, until the file has more names.
    @Test func aFileWithOtherHardLinksAsksBeforeItsFirstSave() async throws {
        let path = project + "/notes.txt", elsewhere = outside + "/notes.txt"
        try write("old\n", to: path)
        #expect(link(path, elsewhere) == 0)
        let document = FileDocument(path: path, confinement: try #require(FileConfinement.file(path, inside: project)))
        await document.loadIfNeeded()?.value
        document.setText("new\n")
        #expect(!document.save())
        #expect(document.saveConflict && document.saveError == FileDocument.hardLinksMessage(2))
        #expect(contents(elsewhere) == "old\n", "nothing written before the answer")
        #expect(document.saveOverwritingChanges(), "\(document.saveError ?? "")")
        #expect(contents(path) == "new\n" && contents(elsewhere) == "new\n")

        document.setText("newer\n")
        #expect(document.save(), "asked once")
        #expect(link(path, outside + "/third.txt") == 0)
        document.setText("newest\n")
        #expect(!document.save() && document.saveError == FileDocument.hardLinksMessage(3), "another name: asked again")
        document.discardChangesAndReload()
        #expect(!document.saveConflict)
    }
}
