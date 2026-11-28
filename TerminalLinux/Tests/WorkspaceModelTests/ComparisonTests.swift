//
//  ComparisonTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// Comparisons as pane content — opened once per repository, path and
/// sides, dirty, found in, saved, and following renames — and the
/// automation API's split beside an exact pane.
struct ComparisonTests {
    private let repository = GitDirectory("/srv/app")

    // MARK: - Opening and reusing

    @Test func aComparisonOpensBesideTheSelectionAndIsReusedForTheSameSides() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let terminalTab = try #require(project.selectedTab)
        project.newSession()
        project.select(tabID: terminalTab.id)

        let diff = try #require(workspace.openDiff(repository: repository, path: "a.swift", staged: false, untracked: false))
        #expect(project.tabs.count == 3)
        #expect(project.tabs[1].id == project.selectedTabID, "after the selected tab, and selected")
        guard case .diff(let shown)? = project.focusedContent else {
            Issue.record("a Git panel diff is .diff content")
            return
        }
        #expect(shown === diff && diff.sides == .unstaged)
        #expect(project.selectedTab?.contextSession === terminalTab.sessions.first, "its panels follow the terminal")

        // The same diff again from another tab: the one tab, focused.
        project.select(tabID: terminalTab.id)
        let again = workspace.openComparison(repository: repository, path: "a.swift", sides: .unstaged)
        #expect(again === diff && project.tabs.count == 3)
        #expect(project.selectedTab?.focusedContent?.id == diff.id)

        // Another side of the same file, or the same path on another
        // machine, is another comparison.
        let staged = workspace.openDiff(repository: repository, path: "a.swift", staged: true, untracked: false)
        #expect(staged !== diff && project.tabs.count == 4)
        let remote = GitDirectory("/srv/app", on: try #require(parseSSHArguments(["ssh", "build"])))
        let elsewhere = workspace.openComparison(repository: remote, path: "a.swift", sides: .unstaged)
        #expect(elsewhere !== diff && project.tabs.count == 5)
    }

    @Test func aRevisionIsMatchedByItsCommitNotTheNameItWasPickedUnder() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let compare = try #require(workspace.openCompare(
            repository: repository, path: "a.swift", targetOID: "abc123", targetName: "main"
        ))
        guard case .compare? = project.focusedContent else {
            Issue.record("a revision comparison is .compare content")
            return
        }
        let tabs = project.tabs.count
        let sameCommit = workspace.openCompare(repository: repository, path: "a.swift", targetOID: "abc123", targetName: "v1.0")
        #expect(sameCommit === compare && project.tabs.count == tabs)
        let moved = workspace.openCompare(repository: repository, path: "a.swift", targetOID: "def456", targetName: "main")
        #expect(moved !== compare && project.tabs.count == tabs + 1, "a branch that moved is a new comparison")

        let commit = workspace.openCommitDiff(
            repository: repository, path: "a.swift", commitHash: "abc123", parentHash: nil, shortHash: "abc123"
        )
        #expect(commit !== compare, "a commit's own diff is not a comparison against it")
        #expect(project.focusedContent?.isDiff == true)
    }

    @Test func nothingOpensWithNoProject() {
        let workspace = Workspace()
        #expect(workspace.openComparison(repository: repository, path: "a", sides: .unstaged) == nil)
    }

    // MARK: - Edits in a diff

    @Test func anEditedDiffIsDirtyAsAComparisonIs() {
        let diff = CompareTab(repository: repository, path: "a.swift", sides: .unstaged)
        let compare = CompareTab(repository: repository, path: "a.swift", sides: .revision(oid: "abc", name: "main"))
        #expect(!PaneContent.diff(diff).isDirty && !PaneContent.compare(compare).isDirty)
        diff.isDirty = true
        compare.isDirty = true
        #expect(PaneContent.diff(diff).isDirty, "a Git panel diff with edits must ask before it closes")
        #expect(PaneContent.compare(compare).isDirty)
    }

    /// A file and a Git panel diff are drawn with their file's icon; a
    /// comparison spans a tree and a terminal is no file, as on macOS.
    @Test func whichContentShowsAFileIcon() {
        let file = FileTab(document: FileDocument(path: "/srv/app/Package.swift"))
        let diff = CompareTab(repository: repository, path: "Sources/a.swift", sides: .unstaged)
        let compare = CompareTab(repository: repository, path: "a.swift", sides: .revision(oid: "abc", name: "main"))
        #expect(PaneContent.file(file).fileIconPath == "/srv/app/Package.swift")
        #expect(PaneContent.diff(diff).fileIconPath == diff.path)
        #expect(PaneContent.compare(compare).fileIconPath == nil)
        #expect(PaneContent.session(TerminalSession()).fileIconPath == nil)
    }

    @Test func anUnsavedDiffIsAskedAboutBeforeItCloses() async throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let diff = try #require(workspace.openDiff(repository: repository, path: "a.swift", staged: false, untracked: false))
        diff.isDirty = true
        var asked: [UUID] = []
        workspace.confirmUnsavedClose = { content in
            asked.append(content.id)
            return false
        }
        let tabs = project.tabs.count
        project.closeFocusedPane()
        for _ in 0..<5 { await Task.yield() }
        #expect(asked == [diff.id])
        #expect(project.tabs.count == tabs, "Cancel keeps it open")
    }

    @Test func findAndSaveReachADiffsEditableColumn() throws {
        let (workspace, _) = makeWorkspace()
        let diff = try #require(workspace.openDiff(repository: repository, path: "a.swift", staged: false, untracked: false))
        #expect(!workspace.canFind && !workspace.saveSelectedFile(), "nothing to do it with before the editor")

        var found: [(UUID, FindAction)] = []
        var saved: [UUID] = []
        workspace.performEditorFind = { content, action in found.append((content.id, action)) }
        workspace.saveEditorContent = { content in saved.append(content.id) }
        #expect(workspace.canFind && workspace.canReplace)
        #expect(workspace.performFindAction(.next))
        #expect(workspace.saveSelectedFile())
        #expect(found.map(\.0) == [diff.id] && found.map(\.1) == [.next])
        #expect(saved == [diff.id])
    }

    @Test func aRenameReachesAComparisonAsAnAbsolutePath() throws {
        let (workspace, _) = makeWorkspace()
        let compare = try #require(workspace.openCompare(
            repository: repository, path: "src/a.swift", targetOID: "abc", targetName: "main"
        ))
        workspace.fileRenamed(from: "/srv/app/src", to: "/srv/app/lib")
        #expect(compare.path == "lib/a.swift")
        #expect(compare.absolutePath == "/srv/app/lib/a.swift")
        workspace.fileRenamed(from: "/srv/app/lib/a.swift", to: "/srv/app/lib/b.swift")
        #expect(compare.path == "lib/b.swift")
        workspace.fileRenamed(from: "/srv/other/lib", to: "/srv/other/x")
        #expect(compare.path == "lib/b.swift", "a rename elsewhere leaves it alone")
    }

    @Test func changeNavigationIsForComparisonsOnly() throws {
        let (workspace, _) = makeWorkspace()
        for id in [CommandID.nextChange, .previousChange] { workspace.setHook({ _ in }, for: id) }
        func enabled() -> Bool {
            [CommandID.nextChange, .previousChange].allSatisfy { Command.named($0)?.isEnabled(in: workspace) == true }
        }
        #expect(!enabled(), "a terminal has no changes to step through")
        workspace.openFile("/srv/app/notes.md")
        #expect(!enabled(), "nor a file")
        workspace.openDiff(repository: repository, path: "a.swift", staged: false, untracked: false)
        #expect(enabled())
        #expect(Command.named(.nextChange)?.accelerators == ["F7"])
        #expect(Command.named(.previousChange)?.scope == .editor)
    }

    // MARK: - Closing a project, quitting

    @Test func closingAProjectAsksAboutEachUnsavedDocumentAllOrNothing() async throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let file = try #require(workspace.openFile("/srv/app/notes.md"))
        let diff = try #require(workspace.openDiff(repository: repository, path: "a.swift", staged: false, untracked: false))
        file.isDirty = true
        diff.isDirty = true
        var answers = [true, false]
        var asked: [UUID] = []
        workspace.confirmUnsavedClose = { content in
            asked.append(content.id)
            return answers.removeFirst()
        }
        workspace.close(project)
        for _ in 0..<10 { await Task.yield() }
        #expect(asked == [file.id, diff.id], "one prompt per unsaved document, in order")
        #expect(workspace.projects.contains { $0 === project }, "a Cancel keeps the project open")

        answers = [true, true]
        asked = []
        workspace.close(project)
        for _ in 0..<10 { await Task.yield() }
        #expect(asked.count == 2 && !workspace.projects.contains { $0 === project })
    }

    @Test func aProjectWithNothingUnsavedClosesAtOnce() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        workspace.openFile("/srv/app/notes.md")
        workspace.close(project)
        #expect(workspace.projects.isEmpty)
    }

    @Test func quittingAsksAboutEveryProjectsUnsavedDocuments() async throws {
        let (workspace, _) = makeWorkspace()
        #expect(await workspace.confirmClosingUnsaved(), "nothing unsaved")
        let first = try #require(workspace.openFile("/srv/app/a.md"))
        workspace.newProject()
        let second = try #require(workspace.openFile("/srv/app/b.md"))
        first.isDirty = true
        second.isDirty = true
        #expect(await workspace.confirmClosingUnsaved() == false, "nothing to ask with: nothing lost")
        var asked: [UUID] = []
        workspace.confirmUnsavedClose = { content in
            asked.append(content.id)
            return true
        }
        #expect(await workspace.confirmClosingUnsaved())
        #expect(asked == [first.id, second.id])
        #expect(workspace.selectedProject?.focusedContent?.id == second.id, "each shown before its prompt")
    }

    // MARK: - The automation API's split

    @Test func anAutomationSplitLeavesFocusWhereItWasUnlessAsked() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let first = try #require(project.selectedTab)
        let target = first.focusedPaneID
        project.newSession()
        let other = try #require(project.selectedTabID)

        let quiet = try #require(project.automationSplitTerminal(
            beside: target, toward: .right, directory: "/tmp", focus: false
        ))
        #expect(quiet.tab === first && first.allPanes.count == 2)
        #expect(first.focusedPaneID == target && project.selectedTabID == other, "no focus moved")
        #expect(quiet.session.launch.workingDirectory == "/tmp")
        #expect(first.allPanes.contains { $0.id == quiet.pane.id })

        let loud = try #require(project.automationSplitTerminal(
            beside: target, toward: .bottom, directory: nil, focus: true
        ))
        #expect(first.focusedPaneID == loud.pane.id && project.selectedTabID == first.id)
        let targetSession = try #require(first.sessions.first)
        #expect(
            loud.session.launch.workingDirectory == targetSession.currentDirectoryPath,
            "with no directory, the target terminal's"
        )
    }

    @Test func anAutomationSplitRefusesWhatCannotBeSplit() throws {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        workspace.openDiff(repository: repository, path: "a.swift", staged: false, untracked: false)
        let diffPane = try #require(project.selectedTab?.focusedPaneID)
        #expect(project.automationSplitTerminal(beside: diffPane, toward: .right, directory: nil, focus: false) == nil)
        #expect(project.automationSplitTerminal(beside: UUID(), toward: .right, directory: nil, focus: false) == nil)
    }
}
