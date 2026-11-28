//
//  SnapshotTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// Save and restore: a Linux snapshot round-trips, and a snapshot as the
/// macOS app writes it restores here.
struct SnapshotTests {
    @Test func aWorkspaceRoundTripsThroughItsSnapshot() throws {
        let (workspace, factory) = makeWorkspace()
        let first = workspace.projects[0]
        first.rename(to: "API")
        first.setCustomDirectory("/srv/api")
        factory.surface(for: first.sessions[0])?.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv/api")))
        first.split(toward: .right)
        first.split(toward: .bottom)
        let tab = try #require(first.selectedTab)
        tab.rename(to: "build")
        tab.focusPrevious()
        first.newSession(directory: "/tmp")
        first.select(index: 0)
        let second = workspace.newProject()
        second.closeAll()
        let third = workspace.newProject(directory: "/usr")
        workspace.select(projectID: third.id)
        workspace.isLeftSidebarVisible = false
        workspace.togglePanel(.git)

        let saved = workspace.makeSnapshot()
        let data = try SessionSnapshotFile.encode([saved.snapshot])
        let decoded = try #require(SessionSnapshotFile.decode(data).first)

        let restoredFactory = FakeSurfaceFactory()
        let restored = Workspace()
        restored.surfaceFactory = restoredFactory
        #expect(restored.restore(from: decoded, histories: saved.histories))

        // The empty project is not saved; the selection follows the third.
        #expect(restored.projects.map(\.name) == ["API", "usr"])
        #expect(restored.selectedProject?.name == "usr")
        #expect(restored.isLeftSidebarVisible == false)
        #expect(restored.isRightPanelVisible)
        #expect(restored.rightPanel == .git)

        let api = restored.projects[0]
        #expect(api.customDirectory == "/srv/api")
        #expect(api.tabs.count == 2)
        #expect(api.selectedTabID == api.tabs[0].id)
        let restoredTab = api.tabs[0]
        #expect(restoredTab.customName == "build")
        #expect(describe(restoredTab.layout) { _ in "p" } == describe(tab.layout) { _ in "p" })
        #expect(restoredTab.allPanes.firstIndex { $0.id == restoredTab.focusedPaneID }
            == tab.allPanes.firstIndex { $0.id == tab.focusedPaneID })
        #expect(restoredTab.sessions.first?.launch.workingDirectory == "/srv/api")
        #expect(api.tabs[1].sessions.first?.launch.workingDirectory == "/tmp")
        // Every restored terminal got a surface.
        #expect(restoredFactory.surfaces.count == api.sessions.count + restored.projects[1].sessions.count)
    }

    @Test func historyIsKeyedOnBothSides() throws {
        let workspace = Workspace()
        workspace.newProject()
        let session = try #require(workspace.selectedSession)
        let saved = workspace.makeSnapshot { $0.id == session.id ? "$ ls\r\n" : nil }
        #expect(saved.histories.count == 1)

        let restored = Workspace()
        restored.restore(from: saved.snapshot, histories: saved.histories)
        #expect(restored.selectedSession?.launch.restoredHistory == "$ ls\r\n")
        // Saved again without a capture, the restored scrollback is kept.
        #expect(restored.makeSnapshot().histories.values.first == "$ ls\r\n")
    }

    @Test func nothingRestorableLeavesTheWorkspaceEmpty() {
        let workspace = Workspace()
        let snapshot = SessionSnapshot(projects: [ProjectSnapshot(tabs: [])], isLeftSidebarVisible: false)
        #expect(!workspace.restore(from: snapshot))
        #expect(workspace.projects.isEmpty)
        #expect(!workspace.isLeftSidebarVisible, "sidebar state applies even then")
    }

    @Test func historyKeysAreFoundAndMappedThroughEveryLayout() {
        let workspace = Workspace()
        let project = workspace.newProject()
        project.split(toward: .right)
        project.newSession()
        var count = 0
        let saved = workspace.makeSnapshot { _ in
            count += 1
            return "output \(count)"
        }
        #expect(saved.snapshot.historyKeys == Set(saved.histories.keys))
        #expect(saved.snapshot.historyKeys.count == 3)
        let first = saved.snapshot.historyKeys.sorted()[0]
        let mapped = saved.snapshot.mappingHistoryKeys { $0 == first ? "kept" : nil }
        #expect(mapped.historyKeys == ["kept"])
    }

    /// A browser pane saved as a tab, a pane or a whole project of its own,
    /// before the item that was selected: every one comes back, and the
    /// selections stay where they were. (Mapping a selection past a pane
    /// that cannot be restored is TerminalCore's `restoredSelection`; the
    /// fixtures in SessionRestoreFixtureTests.)
    @Test func savedSelectionsSurviveBrowserContent() throws {
        func pane(_ content: ProjectSnapshot.PaneContentSnapshot) -> ProjectSnapshot.LayoutSnapshot {
            .pane(ProjectSnapshot.PaneSnapshot(content: content, weight: 1))
        }
        let browser = pane(.browser(url: "https://example.com"))
        func shell(_ path: String) -> ProjectSnapshot.LayoutSnapshot { pane(.session(workingDirectory: path)) }
        let browserProject = ProjectSnapshot(tabs: [ProjectSnapshot.TabSnapshot(layout: browser, focusedPaneIndex: 0)])
        let snapshot = SessionSnapshot(
            projects: [
                browserProject,
                // Tabs [browser, A, B] with A selected; then a tab whose
                // panes are [browser, C, D] with C focused.
                ProjectSnapshot(
                    customName: "selected",
                    tabs: [
                        ProjectSnapshot.TabSnapshot(layout: browser, focusedPaneIndex: 0),
                        ProjectSnapshot.TabSnapshot(layout: shell("/a"), focusedPaneIndex: 0),
                        ProjectSnapshot.TabSnapshot(layout: shell("/b"), focusedPaneIndex: 0),
                        ProjectSnapshot.TabSnapshot(
                            layout: .split(
                                axis: .horizontal, fraction: 0.5, first: browser,
                                second: .split(axis: .vertical, fraction: 0.5, first: shell("/c"), second: shell("/d"))
                            ),
                            focusedPaneIndex: 1
                        ),
                    ],
                    selectedTabIndex: 1
                ),
                // A browser tab selected.
                ProjectSnapshot(
                    customName: "next",
                    tabs: [
                        ProjectSnapshot.TabSnapshot(layout: shell("/e"), focusedPaneIndex: 0),
                        ProjectSnapshot.TabSnapshot(layout: browser, focusedPaneIndex: 0),
                        ProjectSnapshot.TabSnapshot(layout: shell("/f"), focusedPaneIndex: 0),
                    ],
                    selectedTabIndex: 1
                ),
            ],
            selectedProjectIndex: 1
        )
        let workspace = Workspace()
        #expect(workspace.restore(from: snapshot))
        #expect(workspace.projects.map(\.customName) == [nil, "selected", "next"])
        #expect(workspace.selectedProject?.name == "selected")

        let selected = workspace.projects[1]
        #expect(selected.tabs.count == 4)
        #expect(selected.selectedTab?.sessions.first?.launch.workingDirectory == "/a")
        let split = selected.tabs[3]
        #expect(split.sessions.map(\.launch.workingDirectory) == ["/c", "/d"])
        guard case .session(let focused)? = split.focusedContent else {
            Issue.record("expected a terminal focused")
            return
        }
        #expect(focused.launch.workingDirectory == "/c")
        guard case .browser(let browser)? = workspace.projects[2].selectedTab?.focusedContent else {
            Issue.record("expected the browser tab selected")
            return
        }
        #expect(browser.snapshotURL == "https://example.com")
    }

    /// A fraction no drag or key can make — from a damaged or foreign file —
    /// is an even split, not a pane too small to see.
    @Test func unusableFractionsRestoreAsEvenSplits() throws {
        func tab(_ fraction: Double) -> ProjectSnapshot.TabSnapshot {
            let shell = ProjectSnapshot.LayoutSnapshot.pane(
                ProjectSnapshot.PaneSnapshot(content: .session(workingDirectory: "/"), weight: 1)
            )
            return ProjectSnapshot.TabSnapshot(
                layout: .split(axis: .horizontal, fraction: fraction, first: shell, second: shell), focusedPaneIndex: 0
            )
        }
        let fractions: [Double] = [-1, 0, 0.05, 0.95, 1, 7, .nan, .infinity, 0.1, 0.9, 0.3, 0.1 - 1e-12]
        let workspace = Workspace()
        #expect(workspace.restore(from: SessionSnapshot(projects: [ProjectSnapshot(tabs: fractions.map(tab))])))
        let restored = workspace.projects[0].tabs.map { tab -> Double in
            guard case .split(let split) = tab.layout else { return -1 }
            return Double(split.fraction)
        }
        #expect(restored == [0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.1, 0.9, 0.3, 0.1].map { Double(CGFloat($0)) })
    }

    // MARK: - macOS format

    /// A window as the macOS app writes it under `sessionSnapshot`, in
    /// `JSONEncoder`'s shape for TerminalCore's types: a split tab holding a
    /// terminal running Claude Code, a browser and a file; a tab still in
    /// the old column format; a tab still in the original single-content
    /// format; a commit diff; and a comparison.
    static let macOSSnapshot = #"""
        {"windows":[{
          "projects":[
            {"customName":"Terminal","customDirectory":"/Users/me/terminal","selectedTabIndex":1,
             "tabs":[
               {"layout":{"split":{"axis":"horizontal","fraction":0.3,
                  "first":{"pane":{"_0":{"content":{"session":{"workingDirectory":"/Users/me/terminal",
                      "agent":{"reference":{"kind":"claude","sessionID":"0f8fad5b-d9cb-469f-a165-70867728950e"},
                               "alias":"claude-1","customLabel":"reviewer"}}},
                    "weight":1,"historyKey":"H1"}}},
                  "second":{"split":{"axis":"vertical","fraction":0.6,
                    "first":{"pane":{"_0":{"content":{"browser":{"url":"https://example.com"}},"weight":1}}},
                    "second":{"pane":{"_0":{"content":{"file":{"path":"/Users/me/terminal/README.md",
                      "editorState":{"selectionLocation":42,"selectionLength":0,"scrollY":120.5}}},"weight":1}}}}}}},
                "focusedPaneIndex":2,"customName":"Review"},
               {"columns":[{"panes":[{"content":{"session":{"workingDirectory":"/a"}},"weight":1},
                                     {"content":{"session":{"workingDirectory":"/b"}},"weight":1}],"weight":1},
                           {"panes":[{"content":{"session":{"workingDirectory":"/c"}},"weight":1}],"weight":3}],
                "focusedColumn":1,"focusedRow":0},
               {"session":{"workingDirectory":"/legacy"}}
             ]},
            {"tabs":[
               {"layout":{"pane":{"_0":{"content":{"commitDiff":{"repoRoot":"/r","path":"x.swift","origPath":null,
                  "commitHash":"abc123","parentHash":"def456","shortHash":"abc1","remoteHost":"build"}},"weight":1}}},
                "focusedPaneIndex":0},
               {"layout":{"pane":{"_0":{"content":{"compare":{"repoRoot":"/r","path":"y.swift","origPath":"old.swift",
                  "targetOID":"0123abcd","targetName":"main"}},"weight":1}}},"focusedPaneIndex":0}
             ],"selectedTabIndex":0},
            {"tabs":[]}
          ],
          "selectedProjectIndex":1,"isLeftSidebarVisible":true,"isRightPanelVisible":true,"rightPanelTab":"compare"
        }]}
        """#

    @Test func aMacOSSnapshotRestores() throws {
        let windows = try SessionSnapshotFile.decode(Data(Self.macOSSnapshot.utf8))
        let window = try #require(windows.first)
        let factory = FakeSurfaceFactory()
        let workspace = Workspace()
        workspace.surfaceFactory = factory
        #expect(workspace.restore(from: window, histories: ["H1": "history"]))

        // The project with no tabs is dropped, as macOS drops it.
        #expect(workspace.projects.count == 2)
        #expect(workspace.selectedProjectID == workspace.projects[1].id)
        #expect(workspace.rightPanel == .compare)

        let terminal = workspace.projects[0]
        #expect(terminal.name == "Terminal")
        #expect(terminal.customDirectory == "/Users/me/terminal")
        #expect(terminal.tabs.count == 3)
        #expect(terminal.selectedTabID == terminal.tabs[1].id)

        // The browser pane comes back beside the file, at its address.
        let review = terminal.tabs[0]
        #expect(review.customName == "Review")
        #expect(describe(review.layout) { pane in
            switch pane.content {
            case .file: "file"
            case .browser(let browser): "browser(\(browser.snapshotURL ?? ""))"
            default: "term"
            }
        } == "split(horizontal,0.3,term,split(vertical,0.6,browser(https://example.com),file))")
        // Saved focus was pane 2 of three, the file.
        #expect(review.focusedContent?.isFile == true)
        let session = try #require(review.sessions.first)
        #expect(session.launch.workingDirectory == "/Users/me/terminal")
        #expect(session.launch.restoredHistory == "history")
        #expect(session.restoredAgent?.alias == "claude-1")
        #expect(session.restoredAgent?.reference.kind == .claude)
        guard case .file(let file)? = review.focusedContent else { return }
        #expect(file.editorState?.selectionLocation == 42)

        // The column tab is a tree now: the first column's weight of 1
        // against 3 is a quarter.
        let columns = terminal.tabs[1]
        #expect(describe(columns.layout) { _ in "p" } == "split(horizontal,0.25,split(vertical,0.5,p,p),p)")
        #expect(columns.focusedContent?.id == columns.sessions.last?.id)
        #expect(terminal.tabs[2].sessions.first?.launch.workingDirectory == "/legacy")

        let review2 = workspace.projects[1]
        guard case .diff(let diff)? = review2.tabs[0].focusedContent,
              case .compare(let compare)? = review2.tabs[1].focusedContent else {
            Issue.record("expected a commit diff and a comparison")
            return
        }
        #expect(diff.sides == .commit(oid: "abc123", parent: "def456", shortHash: "abc1"))
        #expect(diff.remoteHost == "build")
        #expect(compare.sides == .revision(oid: "0123abcd", name: "main"))
        #expect(compare.origPath == "old.swift")

        // Saved again, everything survives, the agent and the browser's
        // address included.
        let resaved = workspace.makeSnapshot().snapshot
        #expect(resaved.projects.count == 2)
        guard case .split(_, _, let first, let second) = resaved.projects[0].tabs[0].layout,
              case .pane(let pane) = first,
              case .session(_, let agent) = pane.content,
              case .split(_, _, let browserLayout, _) = second,
              case .pane(let browserPane) = browserLayout,
              case .browser(let url) = browserPane.content else {
            Issue.record("expected the agent's terminal first, then the browser")
            return
        }
        #expect(agent?.customLabel == "reviewer")
        #expect(url == "https://example.com")
    }

    @Test func theSingleWindowFormatStillDecodes() throws {
        let single = #"{"projects":[{"tabs":[{"session":{"workingDirectory":"/x"}}]}]}"#
        let windows = try SessionSnapshotFile.decode(Data(single.utf8))
        #expect(windows.count == 1)
        #expect(windows[0].projects.count == 1)
        #expect(throws: (any Error).self) { try SessionSnapshotFile.decode(Data("[]".utf8)) }
    }

    @Test func theFileIsPrivateAndAMissingOneIsEmpty() throws {
        let directory = ScratchDirectory.make(prefix: "workspace-model")
        defer { ScratchDirectory.remove(directory) }
        let url = directory.appendingPathComponent("state/session-snapshot.json")
        #expect(SessionSnapshotFile.load(from: url).isEmpty)

        let workspace = Workspace()
        workspace.newProject()
        try SessionSnapshotFile.save([workspace.makeSnapshot().snapshot], to: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let parent = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        #expect((parent[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(SessionSnapshotFile.load(from: url).count == 1)

        try Data("not json".utf8).write(to: url)
        #expect(SessionSnapshotFile.load(from: url).isEmpty)
    }
}
