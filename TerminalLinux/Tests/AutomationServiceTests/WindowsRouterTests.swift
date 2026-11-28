//
//  WindowsRouterTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AutomationService

/// The router with more than one window, as the app hands it every window's
/// workspace and the front one's: a pane's capability works in whichever
/// window the pane is, its scope stays its project, `is_focused` is asked of
/// the pane's own window, and what names no pane acts on the front window.
@MainActor
struct WindowsRouterTests {
    /// `fixture.workspace` as the first window and a second one on the same
    /// fake factory and service, with `front` deciding which is in front.
    private func twoWindows(_ fixture: ServiceFixture, front: @escaping @MainActor () -> Int) -> Workspace {
        let second = Workspace()
        second.surfaceFactory = fixture.factory
        let first = fixture.workspace
        fixture.service.router.workspaces = { [first, second] }
        fixture.service.router.currentWorkspace = { front() == 0 ? first : second }
        return second
    }

    @Test func aPaneInAnotherWindowIsReachedThroughItsOwnCapability() async throws {
        let fixture = try ServiceFixture(armed: true)
        defer { fixture.tearDown() }
        var front = 0
        let second = twoWindows(fixture) { front }
        let here = fixture.workspace.newProject().sessions[0]
        let there = second.newProject().sessions[0]
        second.newProject()

        let current = await fixture.service.router.route(fixture.request("pane.current", from: there))
        #expect(current.ok, "\(String(describing: current.error))")
        #expect(current.result?["terminal_id"]?.stringValue == there.id.uuidString)
        // Its own window's selection decides, not the front window's: the
        // second window has another project selected now.
        #expect(current.result?["is_focused"]?.boolValue == false)
        second.revealSession(id: there.id)
        let focused = await fixture.service.router.route(fixture.request("pane.current", from: there))
        #expect(focused.result?["is_focused"]?.boolValue == true, "focused in its own window, which is not in front")

        // Still project-scoped: a pane of the other window is not named.
        let list = await fixture.service.router.route(fixture.request("pane.list", from: there))
        #expect(list.result?.arrayValue?.compactMap { $0["terminal_id"]?.stringValue } == [there.id.uuidString])
        let foreign = await fixture.service.router.route(fixture.request(
            "pane.get", from: there, ["pane_id": .string(fixture.workspace.projects[0].tabs[0].focusedPaneID.uuidString)]
        ))
        #expect(!foreign.ok)
        _ = here

        // The driver sees every window, and its state is the front one's.
        let driver = try #require(fixture.service.capabilities.driverSecret)
        let state = { (id: String) in
            KeroAutomationRequest(version: 1, id: id, method: "debug.state", token: driver, terminalID: "", params: [:])
        }
        var answer = await fixture.service.router.route(state("a"))
        #expect(answer.result?["window_index"]?.intValue == 0 && answer.result?["window_count"]?.intValue == 2)
        #expect(answer.result?["projects"]?.arrayValue?.count == 1)
        front = 1
        answer = await fixture.service.router.route(state("b"))
        #expect(answer.result?["window_index"]?.intValue == 1)
        #expect(answer.result?["projects"]?.arrayValue?.count == 2)
        let panes = await fixture.service.router.route(KeroAutomationRequest(
            version: 1, id: "c", method: "pane.list", token: driver, terminalID: "", params: [:]
        ))
        #expect(panes.result?.arrayValue?.count == 3, "the driver's panes are every window's")
    }

    @Test func aProjectFromTheCommandLineOpensInTheFrontWindow() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        var front = 0
        let second = twoWindows(fixture) { front }
        front = 1
        let launch = KeroAutomationRequest(
            version: 1, id: "open", method: "app.openProject", token: fixture.service.capabilities.launchSecret,
            terminalID: "", params: ["directories": .array([.string("/tmp")])]
        )
        let response = await fixture.service.router.route(launch)
        #expect(response.ok, "\(String(describing: response.error))")
        #expect(second.projects.map(\.name) == ["tmp"])
        #expect(fixture.workspace.projects.isEmpty)
    }
}
