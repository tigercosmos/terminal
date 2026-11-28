//
//  WindowsTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AgentModel

/// One monitor over several windows' workspaces, as the app keeps one for
/// all its windows: every window's agents are watched, attention runs across
/// them in window order, and the pane being looked at is the active
/// window's focused one.
@MainActor
struct WindowsTests {
    /// The fixture's workspace as the first window and `second` as another,
    /// with the second window the active one when `secondActive`.
    private func watchTwo(_ fixture: AgentFixture, _ second: Workspace, secondActive: @escaping @MainActor () -> Bool) {
        let first = fixture.workspace
        second.surfaceFactory = fixture.factory
        fixture.monitor.workspaces = { [first, second] }
        fixture.monitor.activeWorkspace = { secondActive() ? second : first }
    }

    @Test func agentsInAnotherWindowAreWatchedAndReachedByTheAttentionJump() {
        let fixture = AgentFixture()
        let second = Workspace()
        var secondActive = false
        watchTwo(fixture, second, secondActive: { secondActive })
        let here = fixture.newTerminal()
        let there = second.newProject().sessions[0]
        for session in [here, there] {
            fixture.monitor.declare(session, alias: "agent-\(session.id.uuidString.prefix(4))", kind: .claude)
            _ = fixture.launch(.claude, in: session)
        }
        fixture.monitor.tick()
        for session in [here, there] { fixture.monitor.markPrompted(session) }
        #expect(fixture.monitor.roster.map(\.id) == [here.id, there.id], "the roster spans the windows, in order")

        _ = fixture.monitor.report(there, phase: .blocked, reason: nil)
        #expect(fixture.monitor.hasAttention, "an agent blocked in the other window needs attention")
        #expect(fixture.monitor.nextAttention() === there)
        fixture.monitor.focusNextAttention()
        #expect(fixture.revealed == [there.id])

        // Seen only when its own window is the active one.
        _ = fixture.monitor.report(there, phase: .idle, reason: nil)
        #expect(fixture.status(there)?.phase == .done, "done in a window the user is not in stays unseen")
        secondActive = true
        #expect(fixture.monitor.isFocused(there.id))
        #expect(!fixture.monitor.isFocused(here.id))
    }

    @Test func aWindowLeftOutIsNoLongerWatched() {
        let fixture = AgentFixture()
        let second = Workspace()
        watchTwo(fixture, second, secondActive: { false })
        let there = second.newProject().sessions[0]
        fixture.monitor.declare(there, alias: "gone", kind: .claude)
        _ = fixture.launch(.claude, in: there)
        fixture.monitor.tick()
        #expect(fixture.monitor.state(for: there.id) != nil)

        // The window closed: the app stops listing it.
        let first = fixture.workspace
        fixture.monitor.workspaces = { [first] }
        fixture.monitor.tick()
        #expect(fixture.monitor.state(for: there.id) == nil, "its states are dropped at the next tick")
        #expect(fixture.monitor.roster.isEmpty)
    }
}
