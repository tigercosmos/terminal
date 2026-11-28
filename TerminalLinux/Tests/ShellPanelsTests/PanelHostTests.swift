//
//  PanelHostTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import TerminalCore
import WorkspaceFakes
import WorkspaceModel

@testable import ShellPanels

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct PanelHostTests {
    /// A host over `workspace` in an unshown window, with fake panels for
    /// `kinds` registered, rendered and laid out. The window owns the host
    /// through its widget. The confirmation is replaced: no dialog may show.
    private func makeHost(
        _ workspace: Workspace, registering kinds: [RightPanel] = [.files, .git]
    ) -> (PanelHost, [RightPanel: FakePanel], UnsafeMutablePointer<GtkWidget>) {
        let host = PanelHost(workspace: workspace)
        host.services.confirmHandler = { _ in
            Issue.record("no dialog may be shown")
            return false
        }
        var panels: [RightPanel: FakePanel] = [:]
        for kind in kinds {
            let panel = FakePanel(kind)
            panels[kind] = panel
            host.register(panel)
        }
        let window = unshownWindow(host.widget, width: 300, height: 600)
        drainMainLoop()
        return (host, panels, window)
    }

    private func isOn(_ button: UnsafeMutablePointer<GtkWidget>?) -> Bool {
        guard let button else { return false }
        return gtk_toggle_button_get_active(terminal_gtk_toggle_button(button)) != 0
    }

    private func visiblePage(_ host: PanelHost) -> String? {
        gtk_stack_get_visible_child_name(terminal_gtk_stack(host.stack)).map { String(cString: $0) }
    }

    private func enabled(_ id: CommandID, _ workspace: Workspace) -> Bool {
        Command.named(id)?.isEnabled(in: workspace) == true
    }

    // MARK: - Registration and the commands

    @Test func registeringListsThePanelAndEnablesOnlyItsToggle() {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace()
        #expect(!enabled(.toggleRightSidebar, workspace))
        #expect(!enabled(.toggleFilesPanel, workspace))

        let (host, _, window) = makeHost(workspace, registering: [.files])
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(workspace.availablePanels == [.files])
        #expect(enabled(.toggleRightSidebar, workspace))
        #expect(enabled(.toggleFilesPanel, workspace))
        #expect(!enabled(.toggleGitPanel, workspace))
        #expect(!enabled(.toggleComparePanel, workspace))
        #expect(!enabled(.toggleInfoPanel, workspace))

        host.register(FakePanel(.compare))
        #expect(workspace.availablePanels == [.files, .compare])
        #expect(enabled(.toggleComparePanel, workspace))
        // The switcher shows registered panels only, in macOS's order.
        #expect(Set(host.buttons.keys) == [.files, .compare])
        let order = Container.children(of: host.switcher).compactMap { child in
            host.buttons.first { $0.value == child }?.key
        }
        #expect(order == [.files, .compare])

        // With no project there is nothing to follow, so nothing toggles.
        let empty = Workspace()
        empty.availablePanels = [.files]
        #expect(!enabled(.toggleFilesPanel, empty))
        #expect(!enabled(.toggleRightSidebar, empty))
    }

    @Test func toggleCommandsShowSwitchAndHide() {
        let (workspace, _) = makeWorkspace()
        let (host, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(gtk_widget_get_visible(host.widget) == 0)

        Command.named(.toggleGitPanel)?.run(in: workspace)
        drainMainLoop()
        #expect(workspace.isRightPanelVisible && workspace.rightPanel == .git)
        #expect(gtk_widget_get_visible(host.widget) != 0)
        #expect(host.activeKind == .git)
        #expect(panels[.git]?.calls.last == .active(true))

        Command.named(.toggleFilesPanel)?.run(in: workspace)
        drainMainLoop()
        #expect(host.activeKind == .files)
        #expect(panels[.git]?.calls.last == .active(false))

        // The same panel's key again hides the sidebar.
        Command.named(.toggleFilesPanel)?.run(in: workspace)
        drainMainLoop()
        #expect(!workspace.isRightPanelVisible)
        #expect(gtk_widget_get_visible(host.widget) == 0)
        #expect(host.activeKind == nil)
        #expect(panels[.files]?.calls.last == .active(false))

        // Unregistered: the command does nothing.
        Command.named(.toggleComparePanel)?.run(in: workspace)
        #expect(!workspace.isRightPanelVisible)
    }

    // MARK: - Selection, both ways

    @Test func switcherFollowsTheModelAndDrivesIt() {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace()
        let (host, _, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        workspace.isRightPanelVisible = true
        workspace.rightPanel = .git
        drainMainLoop()
        #expect(isOn(host.buttons[.git]) && !isOn(host.buttons[.files]))
        #expect(visiblePage(host) == RightPanel.git.rawValue)

        // A click on Files selects it in the model.
        gtk_toggle_button_set_active(terminal_gtk_toggle_button(host.buttons[.files]!), 1)
        #expect(workspace.rightPanel == .files)
        drainMainLoop()
        #expect(isOn(host.buttons[.files]) && !isOn(host.buttons[.git]))
        #expect(visiblePage(host) == RightPanel.files.rawValue)
        #expect(host.activeKind == .files)

        // Clicking the selected button keeps it selected.
        gtk_toggle_button_set_active(terminal_gtk_toggle_button(host.buttons[.files]!), 0)
        #expect(isOn(host.buttons[.files]))
        #expect(workspace.rightPanel == .files)
    }

    @Test func unregisteredPanelShowsTheEmptyState() {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace()
        let (host, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        // A restored session can name a panel this build has not got.
        workspace.rightPanel = .info
        workspace.isRightPanelVisible = true
        drainMainLoop()
        #expect(visiblePage(host) == PanelHost.emptyPageName)
        #expect(host.activeKind == nil)
        #expect(host.buttons.values.allSatisfy { !isOn($0) })
        let title = adw_status_page_get_title(terminal_gtk_adw_status_page(host.emptyPage)).map { String(cString: $0) }
        #expect(title == PanelKind.title(of: .info))
        #expect(panels.values.allSatisfy { $0.calls.isEmpty })

        // Registering it later replaces the empty state.
        let info = FakePanel(.info)
        host.register(info)
        drainMainLoop()
        #expect(visiblePage(host) == RightPanel.info.rawValue)
        #expect(info.calls.last == .active(true))
    }

    @Test func toggleButtonFollowsAndDrivesVisibility() {
        let (workspace, _) = makeWorkspace()
        let (host, _, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let button = g_object_ref_sink(host.makeToggleButton())!.assumingMemoryBound(to: GtkWidget.self)
        defer { g_object_unref(button) }
        drainMainLoop()
        #expect(!isOn(button))
        #expect(gtk_widget_get_sensitive(button) != 0)

        gtk_toggle_button_set_active(terminal_gtk_toggle_button(button), 1)
        #expect(workspace.isRightPanelVisible)
        workspace.isRightPanelVisible = false
        drainMainLoop()
        #expect(!isOn(button))

        // No panel to show: insensitive, and a toggle is undone.
        let bare = makeWorkspace().0
        let bareHost = PanelHost(workspace: bare)
        let bareWidget = g_object_ref_sink(bareHost.widget)
        defer { g_object_unref(bareWidget) }
        let bareButton = g_object_ref_sink(bareHost.makeToggleButton())!.assumingMemoryBound(to: GtkWidget.self)
        defer { g_object_unref(bareButton) }
        #expect(gtk_widget_get_sensitive(bareButton) == 0)
        gtk_toggle_button_set_active(terminal_gtk_toggle_button(bareButton), 1)
        #expect(!bare.isRightPanelVisible)
        #expect(!isOn(bareButton))
    }

    // MARK: - Visibility calls

    @Test func panelsAreToldWhereToLookBeforeTheyComeOnScreen() throws {
        let dirs = try Directories()
        let (workspace, factory) = makeWorkspace()
        let (host, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        factory.cd(workspace.selectedSession, to: dirs.repoSub)
        drainMainLoop()
        // Hidden: nobody follows and nothing was read.
        #expect(panels.values.allSatisfy { $0.calls.isEmpty })

        workspace.togglePanel(.files)
        drainMainLoop()
        let files = try #require(panels[.files])
        let calls = files.take()
        #expect(calls.count == 2)
        guard case .follow(let location?)? = calls.first else {
            Issue.record("expected a location first, got \(calls)")
            return
        }
        #expect(location.root == .local(dirs.repo))
        #expect(location.source == .shell)
        #expect(location.shellDirectory == dirs.repoSub)
        #expect(location.sessionID == workspace.selectedSession?.id)
        #expect(calls.last == .active(true))
        #expect(host.location == location)
        #expect(panels[.git]?.calls.isEmpty == true)

        // Switching to Git: Files goes off screen, Git is told the location
        // it never had, then comes on.
        workspace.rightPanel = .git
        drainMainLoop()
        #expect(files.take() == [.active(false)])
        #expect(panels[.git]?.take() == [.follow(location), .active(true)])

        // Back to Files, nothing moved meanwhile: no repeated location.
        workspace.rightPanel = .files
        drainMainLoop()
        #expect(files.take() == [.active(true)])
    }

    @Test func aPanelThatFollowsWhileHiddenKeepsUp() throws {
        let dirs = try Directories()
        let (workspace, factory) = makeWorkspace()
        let git = FakePanel(.git)
        git.followsWhileHidden = true
        let host = PanelHost(workspace: workspace)
        host.register(git)
        let window = unshownWindow(host.widget, width: 300, height: 600)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        drainMainLoop()
        #expect(git.lastLocation != nil)
        #expect(!git.calls.contains(.active(true)))
        _ = git.take()

        factory.cd(workspace.selectedSession, to: dirs.other)
        drainMainLoop()
        #expect(git.followed().map { $0?.root } == [.local(dirs.other)])

        factory.finishCommand(in: workspace.selectedSession)
        drainMainLoop()
        #expect(git.take() == [.refresh(.commandFinished)])
    }

    /// "Nowhere" is delivered once, like any other location: `delivered`
    /// stores it as a present key holding nil (`.some(nil)`), so a tick with
    /// still nothing to follow does not send it again.
    @Test func nowhereIsDeliveredOnce() throws {
        let (workspace, _) = makeWorkspace(projects: 0)
        let git = FakePanel(.git)
        git.followsWhileHidden = true
        let host = PanelHost(workspace: workspace)
        host.register(git)
        let window = unshownWindow(host.widget, width: 300, height: 600)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        drainMainLoop()
        host.tick()
        host.tick()
        drainMainLoop()
        // Followed, and followed to nowhere.
        #expect(git.lastLocation.map { $0 == nil } == true)
        #expect(git.followed().count == 1)
    }

    // MARK: - Following the terminal

    @Test func followsCwdFocusTabsProjectsAndThePin() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let dirs = try Directories()
        let (workspace, factory) = makeWorkspace(projects: 2)
        let (host, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let files = try #require(panels[.files])
        let second = try #require(workspace.selectedProject)
        factory.cd(second.selectedSession, to: dirs.repo)
        workspace.togglePanel(.files)
        drainMainLoop()
        #expect(files.followed().map { $0?.root } == [.local(dirs.repo)])

        // A cd inside the repository keeps the root but is a new location.
        factory.cd(workspace.selectedSession, to: dirs.repoSub)
        drainMainLoop()
        let inSub = files.followed()
        #expect(inSub.map { $0?.root } == [.local(dirs.repo)])
        #expect(inSub.first??.shellDirectory == dirs.repoSub)

        // Out of the repository: the directory itself.
        factory.cd(workspace.selectedSession, to: dirs.plain)
        drainMainLoop()
        #expect(files.followed().map { $0?.root } == [.local(dirs.plain)])

        // A model change that moves nothing tells nobody.
        workspace.selectedSession.map { factory.surface(for: $0)?.report(.titleChanged("vim")) }
        drainMainLoop()
        #expect(files.take().isEmpty)

        // Focus: a split's new terminal starts where the shell was; cd it,
        // then move focus back and forth.
        second.split(toward: .right)
        let tab = try #require(second.selectedTab)
        let (left, right) = (tab.allPanes[0], tab.allPanes[1])
        guard case .session(let rightSession) = right.content else { throw Unexpected() }
        factory.cd(rightSession, to: dirs.other)
        drainMainLoop()
        #expect(files.followed().last??.root == .local(dirs.other))
        tab.focus(paneID: left.id)
        drainMainLoop()
        #expect(files.followed().map { $0?.root } == [.local(dirs.plain)])

        // A new tab, then back to the first.
        let newTab = second.newSession(directory: dirs.repo)
        drainMainLoop()
        let afterNewTab = files.followed()
        #expect(afterNewTab.last??.sessionID == newTab.id)
        second.select(tabID: tab.id)
        drainMainLoop()
        #expect(files.followed().map { $0?.root } == [.local(dirs.plain)])

        // Another project: its own terminal, wherever it is.
        let first = workspace.projects[0]
        factory.cd(first.selectedSession, to: dirs.other)
        workspace.select(projectID: first.id)
        drainMainLoop()
        let switched = files.followed()
        #expect(switched.last??.root == .local(dirs.other))
        #expect(switched.last??.projectID == first.id)

        // Pinned: the pin wins wherever the terminal goes.
        first.setCustomDirectory(dirs.repoSub)
        drainMainLoop()
        let pinned = files.followed().last ?? nil
        #expect(pinned?.root == .local(dirs.repoSub))
        #expect(pinned?.source == .pinned)
        factory.cd(first.selectedSession, to: dirs.plain)
        drainMainLoop()
        #expect(files.followed().allSatisfy { $0?.root == .local(dirs.repoSub) })
        first.setCustomDirectory(nil)
        drainMainLoop()
        #expect(files.followed().last??.root == .local(dirs.plain))

        // Closing every project leaves nothing to follow.
        workspace.close(first)
        workspace.close(second)
        drainMainLoop()
        #expect(!workspace.isRightPanelVisible)
        #expect(host.activeKind == nil)
    }

    @Test func aFinishedCommandRefreshesButSwitchingProjectsDoesNot() throws {
        let (workspace, factory) = makeWorkspace(projects: 2)
        let (_, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let files = try #require(panels[.files])
        workspace.togglePanel(.files)
        drainMainLoop()
        _ = files.take()

        factory.finishCommand(in: workspace.selectedSession)
        drainMainLoop()
        #expect(files.take() == [.refresh(.commandFinished)])

        // In another pane of the same project: still the project's.
        let project = try #require(workspace.selectedProject)
        project.split(toward: .bottom)
        drainMainLoop()
        _ = files.take()
        let unfocused = project.sessions.first { $0.id != workspace.selectedSession?.id }
        factory.finishCommand(in: unfocused)
        drainMainLoop()
        #expect(files.take().contains(.refresh(.commandFinished)))

        workspace.select(projectID: workspace.projects[0].id)
        drainMainLoop()
        #expect(!files.take().contains(.refresh(.commandFinished)))

        // A command in a project not shown refreshes nothing.
        factory.finishCommand(in: workspace.projects[1].selectedSession)
        drainMainLoop()
        #expect(files.take().isEmpty)
    }

    @Test func timerRunsOnlyWhileShownAndFocusedAndRefreshesThoseThatPoll() throws {
        let (workspace, _) = makeWorkspace()
        let (host, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let files = try #require(panels[.files])
        let git = try #require(panels[.git])
        files.wantsPeriodicRefresh = true
        #expect(!host.isPolling)

        workspace.togglePanel(.files)
        drainMainLoop()
        // The unshown window is not active.
        #expect(!host.isPolling)
        host.windowActivityChanged(true)
        #expect(host.isPolling)
        #expect(files.take().last == .refresh(.windowActivated))

        host.tick()
        #expect(files.take() == [.refresh(.periodic)])
        workspace.rightPanel = .git
        drainMainLoop()
        _ = git.take()
        host.tick()
        #expect(git.take().isEmpty)

        host.windowActivityChanged(false)
        #expect(!host.isPolling)
        host.windowActivityChanged(true)
        workspace.isRightPanelVisible = false
        drainMainLoop()
        #expect(!host.isPolling)
    }

    /// With the sidebar closed, a panel following while hidden — the Git
    /// panel, for the repository toolbar — is still re-resolved and, when
    /// it polls, refreshed on the timer; once nothing follows the timer
    /// stops.
    @Test func timerKeepsAHiddenFollowerCurrent() throws {
        let (workspace, _) = makeWorkspace()
        let (host, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let files = try #require(panels[.files])
        let git = try #require(panels[.git])
        git.wantsPeriodicRefresh = true
        files.wantsPeriodicRefresh = true
        host.windowActivityChanged(true)
        #expect(!workspace.isRightPanelVisible)
        #expect(!host.isPolling, "nothing on screen, nothing following")

        git.followsWhileHidden = true
        host.refresh()
        #expect(host.isPolling)
        _ = git.take()
        _ = files.take()
        host.tick()
        #expect(git.take() == [.refresh(.periodic)])
        #expect(files.take().isEmpty, "a hidden panel that does not follow is not refreshed")

        git.followsWhileHidden = false
        host.tick()
        #expect(git.take().isEmpty)
        #expect(!host.isPolling)
    }

    @Test func closeDeactivatesAndReleasesEveryPanelOnce() throws {
        let (workspace, _) = makeWorkspace()
        let (host, panels, window) = makeHost(workspace)
        workspace.togglePanel(.git)
        drainMainLoop()
        panels.values.forEach { _ = $0.take() }

        host.close()
        #expect(panels[.git]?.take() == [.active(false), .close])
        #expect(panels[.files]?.take() == [.close])
        // Nothing after: not the window going, not the model changing.
        workspace.togglePanel(.files)
        drainMainLoop()
        gtk_window_destroy(terminal_gtk_window(window))
        #expect(panels.values.allSatisfy { $0.calls.isEmpty })
    }

    @Test func replacingAPanelReleasesTheOldOne() throws {
        let (workspace, _) = makeWorkspace()
        let (host, panels, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        workspace.togglePanel(.files)
        drainMainLoop()
        let old = try #require(panels[.files])
        _ = old.take()
        let replacement = FakePanel(.files)
        host.register(replacement)
        drainMainLoop()
        #expect(old.take() == [.active(false), .close])
        #expect(replacement.calls.first.map { if case .follow = $0 { true } else { false } } == true)
        #expect(replacement.calls.last == .active(true))
        #expect(host.panel(for: .files) === replacement)
    }

    // MARK: - Width

    @Test func widthIsClampedAndHoldsTheSidebarExactly() {
        let (workspace, _) = makeWorkspace()
        let (host, _, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        workspace.togglePanel(.files)
        drainMainLoop()
        #expect(host.width == PanelHost.defaultWidth)
        host.width = 50
        #expect(host.width == 180)
        host.width = 9999
        #expect(host.width == 500)
        host.width = 321
        #expect(host.width == 321)
        // The strip plus exactly the width, however wide a panel would like.
        let handleWidth = measuredWidth(host.handle).natural
        #expect(measuredWidth(host.widget).natural == 321 + handleWidth)
        #expect(measuredWidth(host.widget).minimum == 321 + handleWidth)
    }

    // MARK: - Services

    @Test func servicesTypeIntoTheFollowedTerminalSafely() throws {
        let dirs = try Directories()
        let (workspace, factory) = makeWorkspace()
        let (host, _, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let services = host.services
        // Nothing followed yet: nothing typed.
        #expect(!services.changeDirectory(to: dirs.repo))

        workspace.togglePanel(.files)
        drainMainLoop()
        let surface = try #require(factory.surface(for: workspace.selectedSession))
        #expect(services.followedSession === workspace.selectedSession)
        #expect(services.changeDirectory(to: dirs.base + "/it's here"))
        #expect(surface.sentText == ["cd '\(dirs.base)/it'\\''s here'\n"])
        #expect(services.insertInTerminal("'/a b' "))
        // Control characters would act on the line editor: refused.
        #expect(!services.changeDirectory(to: "/tmp/a\u{15}rm -rf ~\n"))
        #expect(!services.insertInTerminal("x\u{1b}[200~"))
        #expect(!services.insertInTerminal("x\u{9b}"))
        #expect(surface.sentText.count == 2)

        // The app's closures, and their absence.
        #expect(!services.openFile(.local(LocalFile(path: "/x"))))
        #expect(!services.canOpenComparisons)
        var opened: [(String, PanelFilePlacement)] = []
        services.openFileHandler = { file, placement in opened.append((file.path, placement)) }
        #expect(services.openFile(.local(LocalFile(path: "/x")), placement: .side))
        #expect(opened.map(\.0) == ["/x"] && opened.map(\.1) == [.side])
        let comparison = PanelComparison(
            repository: GitDirectory(dirs.repo), path: "a", sides: .revision(oid: "abc", name: "main")
        )
        #expect(comparison.isRevisionCompare)
        #expect(!PanelComparison(repository: GitDirectory(dirs.repo), path: "a", sides: .staged).isRevisionCompare)
    }

    @Test func remoteRootIsUsedOnlyWhenResolvedAndNotPinned() throws {
        let dirs = try Directories()
        let (workspace, factory) = makeWorkspace()
        let (host, _, window) = makeHost(workspace)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        factory.cd(workspace.selectedSession, to: dirs.repo)
        workspace.togglePanel(.files)
        drainMainLoop()
        // No ssh in front of these fake terminals, so even with a resolver
        // the location stays local.
        var asked = 0
        host.resolveRemoteRoot = { _, _ in
            asked += 1
            return .loginDirectory
        }
        #expect(host.location?.root == .local(dirs.repo))
        #expect(host.location?.localPath == dirs.repo)
        #expect(host.location?.gitDirectory == GitDirectory(dirs.repo))
        #expect(asked == 0)
    }
}

private struct Unexpected: Error {}
