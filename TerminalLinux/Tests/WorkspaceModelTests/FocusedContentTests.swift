//
//  FocusedContentTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// Find and Save reaching the focused pane, renames reaching open files, and
/// where the panels root themselves.
struct FocusedContentTests {
    /// A workspace whose selected tab holds one file pane.
    private func workspaceWithFile(_ path: String) throws -> (Workspace, FileTab) {
        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let file = FileTab(path: path)
        project.adopt(.file(file))
        project.append(PaneTab(content: .file(file)))
        return (workspace, file)
    }

    @Test func findGoesToTheFocusedTerminal() throws {
        let (workspace, _) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        #expect(workspace.canFind)
        #expect(!workspace.canReplace, "terminal output is read-only")
        #expect(workspace.performFindAction(.show))
        #expect(session.find?.isPresented == true)
    }

    @Test func findAndSaveInAFileWaitForTheEditor() throws {
        let (workspace, _) = try workspaceWithFile("/srv/a.swift")
        #expect(!workspace.canFind)
        #expect(!workspace.performFindAction(.show))
        #expect(!workspace.saveSelectedFile())

        var found: [FindAction] = []
        var saved = 0
        workspace.performEditorFind = { _, action in found.append(action) }
        workspace.saveEditorContent = { content in if content.isFile { saved += 1 } }
        #expect(workspace.canFind)
        #expect(workspace.canReplace)
        #expect(workspace.performFindAction(.replace))
        #expect(workspace.saveSelectedFile())
        #expect(found == [.replace])
        #expect(saved == 1)
    }

    @Test func aRenameFollowsOpenFilesAndFilesBeneathIt() throws {
        let (workspace, file) = try workspaceWithFile("/srv/app/src/a.swift")
        let project = try #require(workspace.selectedProject)
        let other = FileTab(path: "/srv/app/srcs/b.swift")
        project.adopt(.file(other))
        project.append(PaneTab(content: .file(other)))

        workspace.fileRenamed(from: "/srv/app/src", to: "/srv/app/lib")
        #expect(file.path == "/srv/app/lib/a.swift")
        #expect(other.path == "/srv/app/srcs/b.swift", "a sibling sharing the prefix is not inside it")
        workspace.fileRenamed(from: "/srv/app/lib/a.swift", to: "/srv/app/lib/b.swift")
        #expect(file.path == "/srv/app/lib/b.swift")
    }

    @Test func panelsRootAtThePinThenTheAgentsCheckoutThenTheShellsRepository() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let manager = FileManager.default
        let main = temporary.root.appendingPathComponent("main")
        let worktree = temporary.root.appendingPathComponent("worktree")
        try manager.createDirectory(at: main.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try manager.createDirectory(at: main.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        try manager.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "gitdir: \(main.path)/.git/worktrees/feature\n"
            .write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let plain = temporary.root.appendingPathComponent("plain")
        try manager.createDirectory(at: plain, withIntermediateDirectories: true)

        let project = Project(fallbackName: "P")
        let deep = main.appendingPathComponent("src/deep").path
        #expect(project.panelRoot(followingSessionAt: deep) == (main.path, .shell))
        #expect(project.panelRoot(followingSessionAt: plain.path) == (plain.path, .shell))
        // A job elsewhere in the same checkout changes nothing.
        #expect(project.panelRoot(followingSessionAt: deep, foregroundAt: main.path) == (main.path, .shell))
        #expect(project.panelRoot(followingSessionAt: deep, foregroundAt: worktree.path)
            == (worktree.path, .foreground(isWorktree: true)))

        project.setCustomDirectory(plain.path)
        #expect(project.panelRoot(followingSessionAt: deep, foregroundAt: worktree.path) == (plain.path, .pinned))
        project.setCustomDirectory(temporary.root.appendingPathComponent("gone").path)
        #expect(project.panelRoot(followingSessionAt: deep) == (main.path, .shell))
    }
}
