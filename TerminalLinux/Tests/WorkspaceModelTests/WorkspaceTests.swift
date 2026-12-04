//
//  WorkspaceTests.swift
//  TerminalLinux
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// Projects, tabs and panes through the model's own API, with fake surfaces
/// standing in for terminals: what the sidebar, the tab strip and the split
/// layout will call.
struct WorkspaceTests {
    // MARK: - Projects

    @Test func newProjectsOpenAfterTheSelectionAndStartWithATerminal() {
        let (workspace, _) = makeWorkspace()
        let first = workspace.projects[0]
        let second = workspace.newProject()
        workspace.select(projectID: first.id)
        let third = workspace.newProject()

        #expect(workspace.projects.map(\.id) == [first.id, third.id, second.id])
        #expect(workspace.selectedProjectID == third.id)
        #expect(third.tabs.count == 1)
        #expect(third.sessions.count == 1)
        #expect(third.fallbackName == "Project 3")
    }

    @Test func aDirectoryNamesPinsAndStartsTheProject() {
        let workspace = Workspace()
        let project = workspace.newProject(directory: "/usr/share")
        #expect(project.name == "share")
        #expect(project.customDirectory == "/usr/share")
        #expect(project.sessions.first?.launch.workingDirectory == "/usr/share")
    }

    @Test func closingAProjectEndsItsTerminalsAndSelectsTheNeighbour() {
        let (workspace, factory) = makeWorkspace()
        let first = workspace.projects[0]
        let second = workspace.newProject()
        let third = workspace.newProject()
        workspace.select(projectID: second.id)
        let surface = factory.surface(for: second.sessions.first)

        workspace.close(second)
        #expect(workspace.projects.map(\.id) == [first.id, third.id])
        #expect(workspace.selectedProjectID == third.id)
        #expect(surface?.closeCount == 1)

        workspace.isRightPanelVisible = true
        workspace.close(first)
        workspace.close(third)
        #expect(workspace.selectedProjectID == nil)
        #expect(workspace.isRightPanelVisible == false)
    }

    /// A file, diff or comparison pane's surface is closed with its project
    /// — and at quit — exactly as closing its pane closes it.
    @Test func closingAProjectClosesEverySurfaceInIt() throws {
        final class Surface: PaneSurface {
            var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
            var hasFocus = false
            var closeCount = 0
            func focus() {}
            func close() { closeCount += 1 }
        }
        final class Factory: PaneSurfaceFactory {
            let terminals = FakeSurfaceFactory()
            var surfaces: [Surface] = []
            func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? {
                terminals.makeTerminalSurface(for: session)
            }
            func makeSurface(for content: PaneContent) -> (any PaneSurface)? {
                let surface = Surface()
                surfaces.append(surface)
                return surface
            }
        }
        func fill(_ project: Project) {
            let file = PaneContent.file(FileTab(path: "/tmp/notes.md"))
            let diff = PaneContent.diff(CompareTab(repositoryPath: "/r", path: "a", sides: .unstaged))
            let compare = PaneContent.compare(CompareTab(repositoryPath: "/r", path: "b", sides: .unstaged))
            for content in [file, diff, compare] {
                project.adopt(content)
                project.append(PaneTab(content: content))
            }
        }
        let factory = Factory()
        let workspace = Workspace()
        workspace.surfaceFactory = factory
        let closed = workspace.newProject()
        let kept = workspace.newProject()
        fill(closed)
        fill(kept)
        #expect(factory.surfaces.count == 6)

        workspace.close(closed)
        #expect(factory.surfaces.map(\.closeCount) == [1, 1, 1, 0, 0, 0])
        #expect(factory.terminals.surface(for: closed.sessions.first)?.closeCount == 1)
        workspace.terminateAll()
        #expect(factory.surfaces.allSatisfy { $0.closeCount == 1 })
    }

    @Test func projectsReorderAndCycle() {
        let workspace = Workspace()
        let a = workspace.newProject()
        let b = workspace.newProject()
        let c = workspace.newProject()
        workspace.moveProject(c.id, to: a.id)
        #expect(workspace.projects.map(\.id) == [c.id, a.id, b.id])
        workspace.moveProject(c.id, to: b.id)
        #expect(workspace.projects.map(\.id) == [a.id, b.id, c.id])

        workspace.selectProject(index: 2)
        workspace.selectNextProject()
        #expect(workspace.selectedProjectID == a.id)
        workspace.selectPreviousProject()
        #expect(workspace.selectedProjectID == c.id)
        workspace.selectProject(index: 9)
        #expect(workspace.selectedProjectID == c.id)
    }

    @Test func emptyCustomNamesAreAutomatic() {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        project.rename(to: "  Review  ")
        #expect(project.name == "Review")
        project.rename(to: "   ")
        #expect(project.customName == nil)
        #expect(project.name == project.sessions[0].title)
    }

    // MARK: - Tabs

    @Test func newTabsOpenBesideTheSelectionAndCloseToTheNeighbour() {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let first = project.tabs[0]
        project.newSession()
        let last = project.tabs[1]
        project.select(tabID: first.id)
        project.newSession()
        let middle = project.selectedTab
        #expect(project.tabs.map(\.id) == [first.id, middle?.id, last.id])

        project.closeFocusedPane()
        #expect(project.tabs.map(\.id) == [first.id, last.id])
        #expect(project.selectedTabID == last.id)

        project.closeAll()
        #expect(project.tabs.isEmpty)
        #expect(project.selectedTabID == nil)
        // Emptying a project leaves it open; Close Pane then closes it.
        #expect(workspace.projects.count == 1)
        workspace.closeSelectedTab()
        #expect(workspace.projects.isEmpty)
    }

    @Test func tabsReorderAndCycleWithRecency() {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        project.newSession()
        project.newSession()
        let ids = project.tabs.map(\.id)

        project.moveTab(ids[0], to: ids[2])
        #expect(project.tabs.map(\.id) == [ids[1], ids[2], ids[0]])

        project.select(index: 0)
        project.select(index: 2)
        #expect(project.tabsByRecency.map(\.id) == [ids[0], ids[1], ids[2]])
        project.selectNext()
        #expect(project.selectedTabID == ids[1])
        project.selectPrevious()
        #expect(project.selectedTabID == ids[0])
    }

    @Test func closeOthersAndToTheRight() {
        let (workspace, factory) = makeWorkspace()
        let project = workspace.projects[0]
        project.newSession()
        project.newSession()
        project.newSession()
        let tabs = project.tabs
        let survivor = factory.surface(for: tabs[1].sessions.first)

        project.closeToRight(of: tabs[1])
        #expect(project.tabs.map(\.id) == [tabs[0].id, tabs[1].id])
        project.closeOthers(tabs[1])
        #expect(project.tabs.map(\.id) == [tabs[1].id])
        #expect(survivor?.closeCount == 0)
        #expect(factory.surfaces.values.filter { $0.closeCount == 1 }.count == 3)
    }

    @Test func aTabDroppedOntoAPaneJoinsItsSplit() throws {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let target = project.tabs[0]
        project.newSession()
        let dragged = try #require(project.selectedTab)
        let draggedPane = dragged.focusedPaneID

        #expect(project.moveTab(dragged.id, into: target.id, toward: .right, beside: target.focusedPaneID))
        #expect(project.tabs.map(\.id) == [target.id])
        #expect(target.allPanes.count == 2)
        #expect(target.focusedPaneID == draggedPane)
        #expect(project.selectedTabID == target.id)
    }

    // MARK: - Panes

    @Test func splitsSubdivideTheFocusedPaneAndFocusTheNewOne() throws {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let tab = try #require(project.selectedTab)
        let a = tab.focusedPaneID

        project.split(toward: .right)
        let b = tab.focusedPaneID
        project.split(toward: .bottom)
        let c = tab.focusedPaneID
        let names = [a: "a", b: "b", c: "c"]
        #expect(describe(tab.layout) { names[$0.id] ?? "?" }
            == "split(horizontal,0.5,a,split(vertical,0.5,b,c))")
        #expect(project.sessions.count == 3)

        // Geometric focus: left of c is a; up from c is b.
        tab.focus(.left)
        #expect(tab.focusedPaneID == a)
        tab.focus(.right)
        #expect(tab.focusedPaneID != a)
        tab.focus(paneID: c)
        tab.focus(.up)
        #expect(tab.focusedPaneID == b)
        tab.focusNext()
        #expect(tab.focusedPaneID == c)
        tab.focusNext()
        #expect(tab.focusedPaneID == a)
        tab.focusPrevious()
        #expect(tab.focusedPaneID == c)
    }

    @Test func closingAPaneCollapsesItsSplitAndMovesFocus() throws {
        let (workspace, factory) = makeWorkspace()
        let project = workspace.projects[0]
        let tab = try #require(project.selectedTab)
        let first = project.sessions[0]
        project.split(toward: .right)
        let second = try #require(project.selectedSession)

        project.closeFocusedPane()
        #expect(tab.allPanes.count == 1)
        #expect(project.selectedSession?.id == first.id)
        #expect(factory.surface(for: second)?.closeCount == 1)
        #expect(second.hasExited)
    }

    /// The app hears of each close in the same turn, with what is focused
    /// once it has gone — the split's sibling, the tab selected next, the
    /// next project's pane, nothing in an emptied project — and the closed
    /// surface already closed: the app moves the keyboard there before the
    /// keys queued behind the close are delivered.
    @Test func eachCloseTellsTheAppWhatIsFocusedNext() throws {
        let (workspace, factory) = makeWorkspace()
        var heard: [(closed: UUID, focused: UUID?, closedSurfaceClosed: Bool)] = []
        workspace.contentClosed = { closed, focused in
            let surfaceClosed = factory.surfaces[closed.id].map { $0.closeCount == 1 } ?? false
            heard.append((closed.id, focused?.id, surfaceClosed))
        }
        let project = workspace.projects[0]
        let first = project.sessions[0]

        project.split(toward: .right)
        let sibling = try #require(project.selectedSession)
        project.closeFocusedPane()
        #expect(heard.map(\.closed) == [sibling.id] && heard.map(\.focused) == [first.id])
        #expect(heard.allSatisfy { $0.closedSurfaceClosed })

        project.newSession()
        let newTab = try #require(project.selectedSession)
        project.closeFocusedPane()
        #expect(heard.last?.closed == newTab.id && heard.last?.focused == first.id)

        // The workspace's focus, not the closing project's: a close in a
        // project not shown leaves the shown one's pane focused.
        let other = workspace.newProject()
        let otherSession = try #require(other.selectedSession)
        project.closeAll()
        #expect(heard.last?.closed == first.id && heard.last?.focused == otherSession.id)

        project.newSession()
        workspace.select(projectID: project.id)
        let emptied = try #require(project.selectedSession)
        project.closeAll()
        #expect(heard.last?.closed == emptied.id && heard.last?.focused == nil, "an emptied project focuses nothing")

        // A project closing: each of its contents, with the neighbour's pane.
        workspace.select(projectID: other.id)
        other.newSession()
        let last = try #require(other.selectedSession)
        workspace.close(other)
        #expect(workspace.selectedProjectID == project.id)
        #expect(Set(heard.suffix(2).map(\.closed)) == [otherSession.id, last.id])
        #expect(heard.suffix(2).allSatisfy { $0.focused == nil && $0.closedSurfaceClosed })
    }

    @Test func diffsCannotBeSplit() {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let diff = CompareTab(repositoryPath: "/r", path: "a", sides: .unstaged)
        let tab = PaneTab(content: .diff(diff))
        project.adopt(.diff(diff))
        project.append(tab)
        #expect(!project.canSplit)
        project.split(toward: .right)
        #expect(tab.allPanes.count == 1)
    }

    @Test func zoomIsPresentationAndClearsOnNavigation() throws {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let tab = try #require(project.selectedTab)
        tab.toggleZoom()
        #expect(!tab.isZoomed, "a single pane has nothing to zoom out of")

        project.split(toward: .right)
        let layout = describe(tab.layout) { _ in "p" }
        tab.toggleZoom()
        #expect(tab.isZoomed)
        #expect(describe(tab.layout) { _ in "p" } == layout)
        tab.focusNext()
        #expect(!tab.isZoomed)

        tab.toggleZoom()
        project.closeFocusedPane()
        #expect(!tab.isZoomed)
    }

    @Test func keyboardResizeStepsAndStopsAtTheMinimumShare() throws {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let tab = try #require(project.selectedTab)
        project.split(toward: .right)
        guard case .split(let split) = tab.layout else {
            Issue.record("expected a split")
            return
        }

        // The focused pane is the right one: Left grows it by moving the
        // divider left.
        tab.resize(.left)
        #expect(abs((tab.layout.fraction(of: split.id) ?? 0) - 0.45) < 0.0001)
        for _ in 0..<20 { tab.resize(.left) }
        #expect(abs((tab.layout.fraction(of: split.id) ?? 0) - PaneTab.minimumShare) < 0.0001)
        // No vertical divider: Up does nothing.
        tab.resize(.up)
        #expect(abs((tab.layout.fraction(of: split.id) ?? 0) - PaneTab.minimumShare) < 0.0001)

        #expect(tab.canEqualize)
        tab.equalize()
        #expect(tab.layout.fraction(of: split.id) == 0.5)
        // Even already, so Equalize Panes has nothing to do and is off.
        #expect(!tab.canEqualize)
        tab.setFraction(of: split.id, to: 0.99)
        #expect(abs((tab.layout.fraction(of: split.id) ?? 0) - 0.9) < 0.0001)
    }

    /// Find Next (Alt+G) is on in a terminal once it has a search, and the
    /// workspace says so when the query starts or empties — the window
    /// refreshes its commands on that — but not on every keystroke.
    @Test func findNextFollowsTheTerminalsSearch() throws {
        let (workspace, _) = makeWorkspace()
        let find = try #require(workspace.focusedSession?.find)
        let findNext = try #require(Command.named(.findNext))
        #expect(!findNext.isEnabled(in: workspace))
        var changes = 0
        let watch = workspace.objectWillChange.sink { _ in changes += 1 }
        defer { watch.cancel() }
        find.query = "needle"
        #expect(changes == 1)
        #expect(findNext.isEnabled(in: workspace))
        find.query = "needles"
        #expect(changes == 1)
        find.query = ""
        #expect(changes == 2)
        #expect(!findNext.isEnabled(in: workspace))
    }

    @Test func dragToSplitMovesAPaneWithinItsTab() throws {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let tab = try #require(project.selectedTab)
        let a = tab.focusedPaneID
        project.split(toward: .right)
        let b = tab.focusedPaneID
        project.split(toward: .right)
        let c = tab.focusedPaneID
        let names = [a: "a", b: "b", c: "c"]

        tab.movePane(c, .top, of: a)
        #expect(describe(tab.layout) { names[$0.id] ?? "?" } == "split(horizontal,0.5,split(vertical,0.5,c,a),b)")
        #expect(tab.focusedPaneID == c)
    }

    // MARK: - Surface events

    @Test func surfaceEventsUpdateTheSession() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))

        surface.report(.titleChanged("vim"))
        surface.report(.titleChanged(""))
        #expect(session.title == "vim")
        #expect(workspace.projects[0].name == "vim")

        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv")))
        #expect(session.currentDirectoryPath == "/srv")
        // A foreign host counts only inside ssh; `SessionLaunchTests` covers
        // the rule itself.
        surface.childPID = 100
        surface.foregroundPID = 200
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "far"]) }
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/home/x", host: "far", isLocal: false)))
        #expect(session.currentDirectoryPath == "/srv")
        #expect(session.remoteHost == "far")

        surface.report(.shellIntegration(.commandExecuting))
        #expect(session.commandLifecycle.phase == .executing)
        surface.report(.shellIntegration(.commandFinished(exitCode: 2)))
        #expect(session.commandLifecycle.phase == .idle)
        #expect(session.commandLifecycle.lastExitCode == 2)
        #expect(session.commandLifecycle.completionSequence == 1)
    }

    @Test func bellsAndNotificationsBecomeAlerts() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        var alerts: [SessionAlert] = []
        let subscription = workspace.alerts.sink { alerts.append($0) }
        defer { subscription.cancel() }

        surface.hasFocus = true
        surface.report(.bell)
        surface.report(.desktopNotification(title: "t", body: "  "))
        surface.report(.desktopNotification(title: "", body: "done"))
        #expect(alerts == [
            .bell(sessionID: session.id, paneHasFocus: true),
            .notification(sessionID: session.id, title: "", body: "done"),
        ])
    }

    @Test func anExitedShellClosesItsPaneButATerminatedOneReportsNothing() throws {
        let (workspace, factory) = makeWorkspace()
        let project = workspace.projects[0]
        project.split(toward: .right)
        let exiting = try #require(project.selectedSession)
        factory.surface(for: exiting)?.report(.exited(processAlive: false))
        #expect(project.sessions.count == 1)
        #expect(factory.surface(for: exiting)?.closeCount == 0, "no second terminate")

        let remaining = project.sessions[0]
        remaining.terminate()
        factory.surface(for: remaining)?.report(.exited(processAlive: false))
        #expect(project.tabs.count == 1, "the model closes a pane it terminated itself")
    }

    @Test func focusEnteringAPaneSelectsItsProjectTabAndPane() throws {
        let (workspace, factory) = makeWorkspace()
        let first = workspace.projects[0]
        first.split(toward: .right)
        let tab = try #require(first.selectedTab)
        let left = first.sessions[0]
        workspace.newProject()

        factory.surface(for: left)?.report(.focusChanged(true))
        #expect(workspace.selectedProjectID == first.id)
        #expect(tab.focusedContent?.id == left.id)
    }

    @Test func aContextMenuSplitLandsBesideItsPane() throws {
        let (workspace, factory) = makeWorkspace()
        let project = workspace.projects[0]
        let tab = try #require(project.selectedTab)
        let a = project.sessions[0]
        project.split(toward: .right)
        factory.surface(for: a)?.report(.requestedSplit(.bottom))
        #expect(describe(tab.layout) { $0.content.id == a.id ? "a" : "x" }
            == "split(horizontal,0.5,split(vertical,0.5,a,x),x)")
    }

    @Test func findEventsReachTheFindBarState() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        let find = try #require(session.find)
        surface.report(.findStarted(needle: "error"))
        surface.report(.findTotal(3))
        #expect(find.isPresented)
        #expect(find.query == "error")
        #expect(find.total == 3)
    }

    @Test func changesBelowAProjectReachTheWorkspace() throws {
        let (workspace, factory) = makeWorkspace()
        var changes = 0
        let subscription = workspace.objectWillChange.sink { _ in changes += 1 }
        defer { subscription.cancel() }

        factory.surface(for: workspace.selectedSession)?.report(.titleChanged("htop"))
        #expect(changes > 0, "a session's title")
        changes = 0
        workspace.tab?.rename(to: "logs")
        #expect(changes > 0, "a tab's name")
    }

    // MARK: - Unsaved content

    /// A project holding a terminal and two files with unsaved edits.
    private func makeProjectWithUnsavedFiles() -> (Workspace, Project, [FileTab]) {
        let (workspace, _) = makeWorkspace()
        let project = workspace.projects[0]
        let files = ["/tmp/notes.md", "/tmp/todo.md"].map { path in
            let file = FileTab(path: path)
            file.isDirty = true
            project.adopt(.file(file))
            project.append(PaneTab(content: .file(file)))
            return file
        }
        return (workspace, project, files)
    }

    @Test func unsavedContentClosesOnlyWhenConfirmed() async throws {
        let (workspace, project, files) = makeProjectWithUnsavedFiles()
        workspace.confirmUnsavedClose = { _ in true }
        project.closeAll()
        #expect(await poll(timeout: 1, every: .milliseconds(5)) { project.tabs.isEmpty })
        #expect(files.allSatisfy { $0.isDirty }, "the prompt decides; the close only drops the panes")
    }

    /// All or none: cancelling the second prompt keeps the first file —
    /// answered Don't Save — open with its edits, and the terminal too.
    @Test func cancellingAnyPromptKeepsTheWholeBatch() async throws {
        let (workspace, project, files) = makeProjectWithUnsavedFiles()
        var asked: [UUID] = []
        workspace.confirmUnsavedClose = { content in
            asked.append(content.id)
            return asked.count == 1
        }
        project.closeAll()
        #expect(await poll(timeout: 1, every: .milliseconds(5)) { asked.count == 2 })
        try await Task.sleep(for: .milliseconds(20))
        #expect(asked == files.map(\.id))
        #expect(project.tabs.count == 3, "nothing closed")
        #expect(project.sessions.count == 1)
        #expect(project.tabs.flatMap(\.allContents).filter(\.isFile).count == 2)
    }

    /// With nothing to ask, the clean content of a batch closes and the
    /// unsaved stays.
    @Test func withoutAPromptOnlyCleanContentCloses() throws {
        let (_, project, files) = makeProjectWithUnsavedFiles()
        project.closeAll()
        #expect(project.sessions.isEmpty, "the terminal closed")
        #expect(project.tabs.flatMap(\.allContents).map(\.id) == files.map(\.id))
    }
}
