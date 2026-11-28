//
//  SharedDocumentTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// One document per file across the workspace's views, the unsaved prompt
/// asked once per document, renames reaching a Git panel diff, and blame text
/// cut down before a view lays it out. Files live in a fresh scratch
/// repository per test, left behind for the system to clear.
@MainActor
struct SharedDocumentTests {
    @Test func anEditorTabAndADiffOfOneFileShareItsDocument() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\n")
        try repo.commit("Add a")
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let file = project.openFile(repo.file("a.txt"))
        let diff = project.openDiff(repository: repo.directory, path: "a.txt", staged: false, untracked: false)
        #expect(diff.document === file.document, "the diff's right column is the editor's document")
        let compare = project.openCompare(repository: repo.directory, path: "a.txt", targetOID: "HEAD", targetName: "main")
        #expect(compare.document === file.document)

        // The other way round: a diff first, then the file.
        try repo.write("b.txt", "two\n")
        let untracked = project.openDiff(repository: repo.directory, path: "b.txt", staged: false, untracked: true)
        let second = project.openFile(repo.file("b.txt"))
        #expect(second.document === untracked.document)

        // A staged diff shows the index, not the file: its own snapshot.
        let staged = project.openDiff(repository: repo.directory, path: "a.txt", staged: true, untracked: false)
        #expect(staged.document !== file.document)
    }

    @Test func closingOneOfTwoViewsAsksNothingAndKeepsTheEdits() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\n")
        try repo.commit("Add a")
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        var asked: [UUID] = []
        workspace.confirmUnsavedClose = { content in
            asked.append(content.id)
            return true
        }
        let file = project.openFile(repo.file("a.txt"))
        let diff = project.openDiff(repository: repo.directory, path: "a.txt", staged: false, untracked: false)
        await diff.reload()?.value
        file.document.setText("edited\n")
        #expect(file.isDirty && diff.isDirty)

        project.closeContent(.file(file))
        try await settle()
        #expect(asked.isEmpty, "the diff still shows the edits: nothing is lost")
        #expect(project.tabs.flatMap(\.allContents).contains { $0.id == file.id } == false)
        #expect(diff.document.text == "edited\n" && diff.isDirty)
    }

    @Test func quittingAsksOncePerDocument() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\n")
        try repo.commit("Add a")
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        var asked = 0
        workspace.confirmUnsavedClose = { _ in
            asked += 1
            return true
        }
        let file = project.openFile(repo.file("a.txt"))
        _ = project.openDiff(repository: repo.directory, path: "a.txt", staged: false, untracked: false)
        await file.document.loadIfNeeded()?.value
        file.document.setText("edited\n")
        #expect(await workspace.confirmClosingUnsaved())
        #expect(asked == 1, "two views, one document, one prompt")
    }

    @Test func closingAProjectSkipsADocumentAnotherProjectStillShows() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\n")
        try repo.commit("Add a")
        let (workspace, _) = makeWorkspace()
        let first = try #require(workspace.selectedProject)
        let file = first.openFile(repo.file("a.txt"))
        workspace.newProject()
        let second = try #require(workspace.selectedProject)
        #expect(second !== first)
        let other = second.openFile(repo.file("a.txt"))
        #expect(other.document === file.document, "shared across the workspace")
        await file.document.loadIfNeeded()?.value
        file.document.setText("edited\n")
        var asked = 0
        workspace.confirmUnsavedClose = { _ in
            asked += 1
            return true
        }
        #expect(await workspace.confirmClosingUnsaved(in: [first]))
        #expect(asked == 0)
        #expect(await workspace.confirmClosingUnsaved(in: [first, second]))
        #expect(asked == 1)
    }

    @Test func aRenameReachesAGitPanelDiff() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("old.txt", "one\n")
        try repo.commit("Add old")
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let diff = project.openDiff(repository: repo.directory, path: "old.txt", staged: false, untracked: false)
        let staged = project.openDiff(repository: repo.directory, path: "old.txt", staged: true, untracked: false)
        await diff.reload()?.value
        diff.document.setText("edited\n")
        #expect(rename(repo.file("old.txt"), repo.file("new.txt")) == 0)
        workspace.fileRenamed(from: repo.file("old.txt"), to: repo.file("new.txt"))
        #expect(diff.path == "new.txt")
        #expect(diff.document.path == repo.file("new.txt"))
        #expect(staged.path == "old.txt", "a staged diff reads the index, under the old name")
        #expect(diff.save())
        #expect(try repo.read("new.txt") == "edited\n")
        #expect(!FileManager.default.fileExists(atPath: repo.file("old.txt")), "the old name is not recreated")
    }

    @Test func blameTextIsBoundedBeforeAViewLaysItOut() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        let author = String(repeating: "A", count: 20_000)
        let subject = String(repeating: "S", count: 20_000)
        try repo.git("config", "user.name", author)
        try repo.write("a.txt", "one\n")
        try repo.commit(subject)
        let compare = CompareTab(
            repository: repo.directory, path: "a.txt",
            sides: .revision(oid: try repo.git("rev-parse", "HEAD"), name: "main")
        )
        await compare.reload()?.value
        let blame = try #require(await compare.blame(line: 0, in: .old, contents: nil))
        #expect(blame.annotation.count <= CompareTab.maxBlameAnnotation)
        #expect(blame.annotation.hasPrefix(String(repeating: "A", count: 10)))
        #expect(blame.tooltip.count < 1_000, "\(blame.tooltip.count) characters")
        #expect(blame.tooltip.hasPrefix("SSSS"))
    }

    @Test func aRestoredWorkspaceKeepsOneDocumentPerFile() async throws {
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.write("a.txt", "one\n")
        try repo.commit("Add a")
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        project.openFile(repo.file("a.txt"))
        project.openDiff(repository: repo.directory, path: "a.txt", staged: false, untracked: false)
        project.openCompare(repository: repo.directory, path: "a.txt", targetOID: "HEAD", targetName: "main")
        project.openDiff(repository: repo.directory, path: "a.txt", staged: true, untracked: false)
        workspace.newProject()
        try #require(workspace.selectedProject).openFile(repo.file("a.txt"))
        let saved = workspace.makeSnapshot()

        let restored = Workspace()
        restored.surfaceFactory = FakeSurfaceFactory()
        #expect(restored.restore(from: saved.snapshot, histories: saved.histories))
        let contents = restored.projects.flatMap { $0.tabs.flatMap(\.allContents) }
        let working = contents.filter {
            if case .diff(let compare) = $0, compare.sides.isStaged { return false }
            return $0.editedDocument != nil
        }
        #expect(working.count == 4, "two editor tabs, a diff and a comparison of a.txt")
        #expect(Set(working.compactMap(\.editedDocument).map(ObjectIdentifier.init)).count == 1, "one document")
        let staged = contents.compactMap { content -> CompareTab? in
            if case .diff(let compare) = content, compare.sides.isStaged { return compare }
            return nil
        }
        #expect(staged.count == 1 && staged[0].document !== working[0].editedDocument, "the index is its own")

        // Two panes of one file in one saved tab: one document too.
        func file(_ path: String) -> ProjectSnapshot.LayoutSnapshot {
            .pane(ProjectSnapshot.PaneSnapshot(content: .file(path: path, editorState: nil, remoteHost: nil), weight: 1))
        }
        let split = SessionSnapshot(projects: [ProjectSnapshot(tabs: [ProjectSnapshot.TabSnapshot(
            layout: .split(axis: .horizontal, fraction: 0.5, first: file(repo.file("a.txt")), second: file(repo.file("a.txt"))),
            focusedPaneIndex: 0
        )])])
        let again = Workspace()
        #expect(again.restore(from: split))
        let panes = again.projects.flatMap { $0.tabs.flatMap(\.allContents) }.compactMap(\.editedDocument)
        #expect(panes.count == 2 && panes[0] === panes[1])
    }

    @Test func aRemoteFileIsOneDocumentPerConnectionAcrossProjects() throws {
        // Never reached: nothing here reads a file, and the proxy is `false`.
        func destination(_ host: String) throws -> RemoteShellDestination {
            try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "-o", "ProxyCommand=/bin/false", host]))
        }
        let box = try destination("box")
        let otherWay = try destination("me@box")
        let (workspace, _) = makeWorkspace()
        let first = try #require(workspace.selectedProject)
        let config = first.openFile(.remote(path: "/srv/app/config", destination: box))
        workspace.newProject()
        let second = try #require(workspace.selectedProject)
        #expect(second.openFile(.remote(path: "/srv/app/config", destination: box)).document === config.document, "from another project")
        #expect(second.openFile(.remote(path: "/srv/app/config", destination: otherWay)).document !== config.document, "another connection")
        let local = second.openFile("/srv/app/config")
        #expect(local.document !== config.document && local.document.location == .local, "and this machine's file")
        let diff = second.openDiff(
            repository: GitDirectory("/srv/app", on: box), path: "config", staged: false, untracked: false
        )
        #expect(diff.document === config.document, "a comparison's working tree over the same connection")
        let documents = workspace.projects.flatMap { $0.tabs.flatMap(\.allContents) }.compactMap(\.editedDocument)
        #expect(Set(documents.map(ObjectIdentifier.init)).count == 3)
    }

    @Test func blameTextIsBoundedInScalarsNotCharacters() async throws {
        // One character each: a letter and forty thousand combining acute
        // accents, which a count of characters takes for one.
        let marks = String(repeating: "\u{301}", count: 40_000)
        let repo = try ScratchRepository.make(prefix: "compare-tab")
        try repo.git("config", "user.name", "A" + marks)
        try repo.write("a.txt", "one\n")
        try repo.commit("S" + marks)
        let compare = CompareTab(
            repository: repo.directory, path: "a.txt",
            sides: .revision(oid: try repo.git("rev-parse", "HEAD"), name: "main")
        )
        await compare.reload()?.value
        let blame = try #require(await compare.blame(line: 0, in: .old, contents: nil))
        #expect(blame.annotation.unicodeScalars.count <= CompareTab.maxBlameAnnotation)
        #expect(blame.annotation.unicodeScalars.first == "A")
        #expect(blame.tooltip.unicodeScalars.count < 1_000, "\(blame.tooltip.unicodeScalars.count) scalars")

        let cut = CompareTab.bounded("e" + marks, 60)
        #expect(cut.unicodeScalars.count == 60 && cut.hasSuffix("…"))
        #expect(CompareTab.bounded("short", 60) == "short")
        #expect(CompareTab.bounded(String(repeating: "x", count: 60), 60).count == 60, "exactly the limit stays whole")
    }

    /// Lets the close's prompt task run.
    private func settle() async throws {
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(5)) }
    }
}
