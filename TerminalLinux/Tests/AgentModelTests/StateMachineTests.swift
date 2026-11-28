//
//  StateMachineTests.swift
//  TerminalLinux
//
//  Each transition of terminal/AgentAutomation.swift at c8401e4, as the
//  macOS state machine makes it.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AgentModel

@MainActor
struct ProcessRecognitionTests {
    @Test func aCLILaunchedByHandIsAnIdlePresenceThatLeavesWithIt() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        fixture.monitor.tick()
        #expect(fixture.status(session) == nil)

        let pid = fixture.launch(.claude, in: session)
        fixture.monitor.tick()
        let status = fixture.status(session)
        #expect(status?.phase == .idle)
        #expect(status?.authority == .process)
        #expect(status?.alias == "claude")
        #expect(status?.processID == pid)
        #expect(status?.reason == "Directly launched Claude Code detected")
        // Idle wants nothing of anyone: no chrome, no notification.
        #expect(fixture.monitor.rollup(forSession: session.id) == nil)
        #expect(fixture.notifications.isEmpty)

        fixture.exit(session)
        fixture.monitor.tick()
        #expect(fixture.status(session) == nil)
    }

    @Test func aProcessThatIsNoAgentIsNothing() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        fixture.surface(session).foregroundPID = 77_777 // `vim`, say
        fixture.monitor.tick()
        #expect(fixture.status(session) == nil)
        #expect(fixture.monitor.roster.isEmpty)
    }

    @Test func anotherAgentProcessBetweenTicksIsANewAgent() throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        _ = fixture.launch(.claude, in: session, pid: 501)
        fixture.monitor.tick()
        fixture.monitor.rename(sessionID: session.id, to: "reviewer")
        let state = try #require(fixture.monitor.state(for: session.id))
        state.sessionReference = KeroAgentSessionReference(
            kind: .claude, sessionID: "11111111-2222-3333-4444-555555555555"
        )
        #expect(state.displayName == "reviewer")

        // The first one quit and a second started before the next tick.
        _ = fixture.launch(.claude, in: session, pid: 502)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.processID == 502)
        #expect(state.customLabel == nil)
        #expect(state.sessionReference == nil)
        #expect(state.displayName == "claude")
    }
}

@MainActor
struct DeclarationTests {
    @Test func aDeclaredLaunchWorksThroughItsGraceThenLapsesWithoutAProcess() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        fixture.monitor.declare(session, alias: "builder", kind: .codex)
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.status(session)?.authority == .command)
        #expect(fixture.status(session)?.reason == "Terminal launched Codex")
        // The shell has not turned the command into the agent yet.
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .working)
        fixture.clock.advance(by: 4.9)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .working)
        fixture.clock.advance(by: 0.2)
        fixture.monitor.tick()
        #expect(fixture.status(session) == nil)
    }

    @Test func aRecognizedLaunchIsCreatedUntilItsFirstPrompt() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        fixture.monitor.declare(session, alias: "builder", kind: .codex)
        let pid = fixture.launch(.codex, in: session)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .created)
        #expect(fixture.status(session)?.authority == .process)
        #expect(fixture.status(session)?.alias == "builder")
        #expect(fixture.monitor.rollup(forSession: session.id) == AgentRollup(phase: .created, count: 1))

        // A fresh CLI's idle event is not a finished turn.
        let other = fixture.lookAway(from: session)
        #expect(fixture.monitor.report(session, phase: .idle, reason: "ready"))
        #expect(fixture.status(session)?.phase == .created)
        #expect(fixture.status(session)?.processID == pid)
        #expect(fixture.notifications.isEmpty)
        _ = other
    }

    @Test func aPromptMakesItWorkUntilItsTurnEnds() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        fixture.monitor.declare(session, alias: "builder", kind: .claude)
        _ = fixture.launch(.claude, in: session)
        fixture.monitor.tick()
        fixture.monitor.markPrompted(session)
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.status(session)?.reason == "Prompt submitted")
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.status(session)?.authority == .command)
    }

    @Test func aDeclarationDropsThePreviousAgentsLabelAndConversation() throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        _ = fixture.launch(.claude, in: session)
        fixture.monitor.tick()
        fixture.monitor.rename(sessionID: session.id, to: "old")
        fixture.monitor.declare(session, alias: "new", kind: .claude)
        let state = try #require(fixture.monitor.state(for: session.id))
        #expect(state.customLabel == nil)
        #expect(state.displayName == "new")
    }
}

@MainActor
struct IntegrationReportTests {
    /// An agent at work in a pane the user is not looking at.
    func workingAgent(_ fixture: AgentFixture) -> TerminalSession {
        let session = fixture.newTerminal()
        fixture.monitor.declare(session, alias: "builder", kind: .claude)
        _ = fixture.launch(.claude, in: session)
        fixture.monitor.tick()
        fixture.monitor.markPrompted(session)
        _ = fixture.lookAway(from: session)
        return session
    }

    @Test func aTurnThatEndsUnseenIsDoneAndNotifiesOnce() {
        let fixture = AgentFixture()
        let session = workingAgent(fixture)
        #expect(fixture.monitor.report(session, phase: .idle, reason: "Claude Code finished its turn"))
        let status = fixture.status(session)
        #expect(status?.phase == .done)
        #expect(status?.unseen == true)
        #expect(status?.authority == .integration)
        #expect(fixture.notifications.map(\.message) == ["builder finished"])
        #expect(fixture.notifications.first?.sessionID == session.id)

        // Claude Code's idle notice a minute later: still unseen, no repeat.
        #expect(fixture.monitor.report(session, phase: .idle, reason: "Claude Code is waiting for a prompt"))
        #expect(fixture.status(session)?.phase == .done)
        fixture.monitor.tick()
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .done)
        #expect(fixture.notifications.count == 1)
    }

    @Test func focusingThePaneAcknowledgesTheCompletion() {
        let fixture = AgentFixture()
        let session = workingAgent(fixture)
        _ = fixture.monitor.report(session, phase: .idle, reason: nil)
        #expect(fixture.monitor.hasAttention)
        fixture.workspace.revealSession(id: session.id)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .idle)
        #expect(fixture.status(session)?.unseen == false)
        #expect(fixture.status(session)?.reason == "Completion viewed")
        #expect(!fixture.monitor.hasAttention)
        // And it stays acknowledged.
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .idle)
    }

    @Test func aCompletionInTheFocusedPaneIsIdleAndQuiet() {
        let fixture = AgentFixture()
        let session = workingAgent(fixture)
        fixture.workspace.revealSession(id: session.id)
        _ = fixture.monitor.report(session, phase: .idle, reason: nil)
        #expect(fixture.status(session)?.phase == .idle)
        #expect(fixture.notifications.isEmpty)
    }

    @Test func theFocusedPaneOfAnInactiveWindowIsNotSeen() {
        let fixture = AgentFixture()
        let session = workingAgent(fixture)
        fixture.workspace.revealSession(id: session.id)
        fixture.windowActive = false
        _ = fixture.monitor.report(session, phase: .idle, reason: nil)
        #expect(fixture.status(session)?.phase == .done)
        #expect(fixture.notifications.count == 1)
    }

    @Test func blockedNotifiesOnEveryEntryAndWorkingDoesNot() {
        let fixture = AgentFixture()
        let session = workingAgent(fixture)
        _ = fixture.monitor.report(session, phase: .blocked, reason: "Claude Code is waiting for permission")
        #expect(fixture.status(session)?.phase == .blocked)
        #expect(fixture.monitor.rollup(forSession: session.id)?.phase == .blocked)
        _ = fixture.monitor.report(session, phase: .blocked, reason: "Claude Code is waiting for input")
        _ = fixture.monitor.report(session, phase: .working, reason: "Claude Code ran a tool")
        #expect(fixture.status(session)?.phase == .working)
        _ = fixture.monitor.report(session, phase: .blocked, reason: "Claude Code is waiting for permission")
        #expect(fixture.notifications.map(\.message) == ["builder needs attention", "builder needs attention"])
        // An integration's working survives ticks.
        _ = fixture.monitor.report(session, phase: .working, reason: "Claude Code ran a tool")
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.status(session)?.authority == .integration)
    }

    @Test func anIntegrationsIdleOutlivesTicks() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        _ = fixture.launch(.claude, in: session)
        fixture.monitor.tick()
        // Typed into the pane by hand, then finished, all seen.
        _ = fixture.monitor.report(session, phase: .working, reason: "Claude Code prompt submitted")
        _ = fixture.monitor.report(session, phase: .idle, reason: "Claude Code finished its turn")
        #expect(fixture.status(session)?.phase == .idle)
        _ = fixture.lookAway(from: session)
        fixture.monitor.tick()
        // Leaving an idle pane does not turn it back into done.
        #expect(fixture.status(session)?.phase == .idle)
        #expect(fixture.status(session)?.authority == .integration)
    }

    @Test func aReportNeedsARecognizedAgentInThePane() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        #expect(!fixture.monitor.report(session, phase: .blocked, reason: "spoofed"))
        #expect(fixture.status(session) == nil)
        fixture.monitor.tick()
        #expect(fixture.status(session) == nil)
        #expect(fixture.notifications.isEmpty)
    }

    @Test func aReportOfAnotherKindIsRefused() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        fixture.monitor.declare(session, alias: "builder", kind: .codex)
        _ = fixture.launch(.claude, in: session)
        #expect(!fixture.monitor.report(session, phase: .blocked, reason: nil))
        #expect(fixture.status(session)?.phase == .working)
    }

    @Test func anAgentStartedByThePanesAgentDoesNotSpeakForIt() {
        let fixture = AgentFixture()
        let session = workingAgent(fixture)
        let agent = fixture.surface(session).foregroundPID!
        // `claude -p` run from the agent's shell tool: its own Stop.
        #expect(!fixture.monitor.report(session, phase: .idle, reason: "inner", reporter: [agent + 50]))
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.monitor.report(session, phase: .idle, reason: "outer", reporter: [agent]))
        #expect(fixture.status(session)?.phase == .done)
    }

    @Test func aReportOnlyEverChangesItsOwnPane() {
        let fixture = AgentFixture()
        let first = workingAgent(fixture)
        let second = workingAgent(fixture)
        let before = fixture.status(first)
        #expect(fixture.monitor.report(second, phase: .blocked, reason: nil))
        #expect(fixture.status(first) == before)
        #expect(fixture.status(second)?.phase == .blocked)
    }
}

/// Which agent process a pane's state is about, told apart by PID and start
/// time: new on Linux, where macOS compares PIDs alone and takes any job in
/// front of the shell for the agent.
@MainActor
struct AgentProcessTests {
    @Test func anAgentThatReusesItsPredecessorsPIDIsANewAgent() throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let pid = fixture.launch(.claude, in: session, pid: 501)
        fixture.monitor.tick()
        fixture.monitor.rename(sessionID: session.id, to: "reviewer")
        let state = try #require(fixture.monitor.state(for: session.id))
        state.sessionReference = KeroAgentSessionReference(
            kind: .claude, sessionID: "11111111-2222-3333-4444-555555555555"
        )
        // It quit, and the next one got the same PID before the next tick.
        fixture.exit(session)
        fixture.launch(.claude, in: session, pid: pid)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.processID == pid)
        #expect(state.customLabel == nil)
        #expect(state.sessionReference == nil)
        #expect(state.displayName == "claude")
    }

    /// Claude's `Stop`, delivered after Claude exited and another took its
    /// place, would mark the new one done and post a false notification.
    @Test func aLateReportFromAnAgentThatExitedDoesNotSpeakForItsSuccessor() {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        let first = fixture.surface(session).foregroundPID!
        fixture.exit(session)
        let second = fixture.launch(.claude, in: session, pid: first + 7)
        #expect(!fixture.monitor.report(session, phase: .idle, reason: "late", reporter: [first]))
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.notifications.isEmpty)
        // The new one speaks for itself, as a new agent.
        #expect(fixture.monitor.report(session, phase: .working, reason: "Claude Code ran a tool", reporter: [second]))
        #expect(fixture.status(session)?.processID == second)
        #expect(fixture.status(session)?.alias == "claude")
    }

    /// The same when the successor got the very PID of the agent that
    /// exited: the chain names both alike, and only the start, read as the
    /// report arrives, tells the late report's sender from the new agent.
    @Test func aLateReportUnderAReusedPIDDoesNotSpeakForTheSuccessor() throws {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        let pid = fixture.surface(session).foregroundPID!
        let state = try #require(fixture.monitor.state(for: session.id))
        fixture.exit(session)
        fixture.launch(.claude, in: session, pid: pid)
        #expect(!fixture.monitor.report(session, phase: .blocked, reason: "late", reporter: [pid]))
        #expect(!fixture.monitor.report(session, phase: .idle, reason: "late", reporter: [pid]))
        #expect(!fixture.monitor.reportSubagents(session, .subagentStarted(id: "a1", type: "Explore"), reporter: [pid]))
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.status(session)?.reason != "late")
        #expect(state.subagents.isEmpty)
        #expect(fixture.notifications.isEmpty)

        // Once a tick has recorded the new agent, its own reports count.
        fixture.monitor.tick()
        #expect(fixture.monitor.report(session, phase: .working, reason: "Claude Code ran a tool", reporter: [pid]))
        #expect(fixture.status(session)?.processID == pid)
        #expect(fixture.status(session)?.reason == "Claude Code ran a tool")
    }

    /// A blocked Claude exits and a Codex starts before the next tick:
    /// nothing of Claude's lifecycle is the Codex's.
    @Test func anAgentThatReplacesABlockedOneInheritsNothing() throws {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        _ = fixture.monitor.report(session, phase: .blocked, reason: "Claude Code is waiting for permission")
        _ = fixture.monitor.reportSubagents(session, .subagentStarted(id: "a1", type: "Explore"))
        #expect(fixture.notifications.count == 1)
        fixture.exit(session)
        let codex = fixture.launch(.codex, in: session, pid: 9_001)
        fixture.monitor.tick()
        let status = try #require(fixture.status(session))
        #expect(status.kind == .codex)
        #expect(status.processID == codex)
        #expect(status.phase == .idle)
        #expect(status.authority == .process)
        #expect(status.alias == "codex")
        #expect(try #require(fixture.monitor.state(for: session.id)).subagents.isEmpty)
        #expect(!fixture.monitor.hasAttention)
        #expect(fixture.notifications.count == 1)
    }

    /// Claude exits and the user starts `vim` before the next tick: the old
    /// badge must not last as long as `vim` does.
    @Test func aJobStartedAfterTheAgentExitedClearsIt() {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        _ = fixture.monitor.report(session, phase: .blocked, reason: "Claude Code is waiting for permission")
        #expect(fixture.monitor.hasAttention)
        fixture.exit(session)
        fixture.run(77_777, in: session)
        fixture.monitor.tick()
        #expect(fixture.status(session) == nil)
        #expect(fixture.monitor.roster.isEmpty)
        #expect(!fixture.monitor.hasAttention)
    }

    /// `git log | less` started by the agent: the agent still runs behind
    /// it, and keeps its state, its name and its conversation — through a
    /// focus that acknowledges a completion, too.
    @Test func theAgentsOwnPagerInFrontKeepsIt() throws {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        let agent = fixture.surface(session).foregroundPID!
        fixture.monitor.rename(sessionID: session.id, to: "reviewer")
        let state = try #require(fixture.monitor.state(for: session.id))
        let reference = KeroAgentSessionReference(kind: .claude, sessionID: "11111111-2222-3333-4444-555555555555")
        state.sessionReference = reference

        fixture.run(agent + 3, in: session)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .working)
        #expect(state.customLabel == "reviewer")
        #expect(state.sessionReference == reference)

        #expect(fixture.monitor.report(session, phase: .idle, reason: "Claude Code finished its turn", reporter: [agent]))
        #expect(fixture.status(session)?.phase == .done)
        fixture.workspace.revealSession(id: session.id)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .idle)
        #expect(fixture.status(session)?.reason == "Completion viewed")

        // The pager closes; the agent is in front again.
        fixture.surface(session).foregroundPID = agent
        fixture.monitor.tick()
        #expect(fixture.status(session)?.processID == agent)
        #expect(state.customLabel == "reviewer")
        #expect(state.sessionReference == reference)
    }
}

@MainActor
struct SubagentTests {
    @Test func anIdleWhileSubagentsRunIsHeldUntilTheLastStops() throws {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        #expect(fixture.monitor.reportSubagents(session, .subagentStarted(id: "a1", type: "Explore")))
        #expect(fixture.monitor.reportSubagents(session, .subagentStarted(id: "a2", type: "Explore")))
        #expect(fixture.monitor.reportSubagents(session, .subagentStarted(id: "a3", type: "Plan")))
        let state = try #require(fixture.monitor.state(for: session.id))
        #expect(state.subagentGroups.map(\.type) == ["Explore", "Plan"])
        #expect(state.subagentGroups.map(\.count) == [2, 1])

        _ = fixture.monitor.report(session, phase: .idle, reason: "Claude Code finished its turn")
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.status(session)?.reason == "Waiting for subagents (3)")
        #expect(fixture.notifications.isEmpty)

        for id in ["a1", "a2", "a3"] { _ = fixture.monitor.reportSubagents(session, .subagentStopped(id: id)) }
        // Held a moment, in case the agent wakes for the results at once.
        #expect(fixture.status(session)?.phase == .working)
        fixture.clock.advance(by: 1.6)
        #expect(fixture.status(session)?.phase == .done)
        #expect(fixture.notifications.map(\.message) == ["builder finished"])
    }

    @Test func aNewTurnBeforeTheReplayCancelsIt() {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        _ = fixture.monitor.reportSubagents(session, .subagentStarted(id: "a1", type: "Explore"))
        _ = fixture.monitor.report(session, phase: .idle, reason: "turn ended")
        _ = fixture.monitor.reportSubagents(session, .subagentStopped(id: "a1"))
        _ = fixture.monitor.report(session, phase: .working, reason: "woke up")
        fixture.clock.advance(by: 2)
        #expect(fixture.status(session)?.phase == .working)
        #expect(fixture.notifications.isEmpty)
    }

    @Test func aPlainShellGetsNoSubagents() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        #expect(!fixture.monitor.reportSubagents(session, .subagentStarted(id: "x", type: "Explore")))
        #expect(fixture.monitor.state(for: session.id)?.subagents.isEmpty ?? true)
    }

    @Test func aRunawayHookCannotGrowTheListWithoutBound() throws {
        let fixture = AgentFixture()
        let session = IntegrationReportTests().workingAgent(fixture)
        for index in 0..<500 {
            _ = fixture.monitor.reportSubagents(session, .subagentStarted(id: "s\(index)", type: "t\(index)"))
        }
        #expect(try #require(fixture.monitor.state(for: session.id)).subagents.count == 32)
    }
}

@MainActor
struct RollupAndAttentionTests {
    @Test func theMostPressingStateWinsAndIdleIsHidden() {
        func status(_ phase: KeroAgentPhase) -> AgentStatus {
            AgentStatus(alias: "a", kind: .claude, phase: phase, authority: .integration, reason: "",
                        updatedAt: Date(), processID: 1, unseen: phase == .done)
        }
        #expect(AgentRollup.of([status(.idle), status(.unknown)]) == nil)
        #expect(AgentRollup.of([status(.created), status(.working)]) == AgentRollup(phase: .working, count: 1))
        #expect(AgentRollup.of([status(.working), status(.done), status(.working)]) == AgentRollup(phase: .done, count: 1))
        #expect(AgentRollup.of([status(.done), status(.blocked), status(.blocked)]) == AgentRollup(phase: .blocked, count: 2))
        #expect(AgentRollup.of([status(.created), status(.created)]) == AgentRollup(phase: .created, count: 2))
    }

    /// Three projects: the first two with agents, the third focused.
    func threeProjects(_ fixture: AgentFixture) -> (TerminalSession, TerminalSession, TerminalSession, TerminalSession) {
        let a = fixture.newTerminal()
        let project = fixture.workspace.selectedProject!
        project.newSession()
        let b = project.sessions[1]
        let c = fixture.newTerminal()
        let focused = fixture.newTerminal()
        for session in [a, b, c] {
            fixture.monitor.declare(session, alias: "agent-\(session.id.uuidString.prefix(4))", kind: .claude)
            _ = fixture.launch(.claude, in: session)
        }
        fixture.monitor.tick()
        for session in [a, b, c] { fixture.monitor.markPrompted(session) }
        return (a, b, c, focused)
    }

    @Test func blockedComeFirstThenUnseenCompletionsInWorkspaceOrder() {
        let fixture = AgentFixture()
        let (a, b, c, _) = threeProjects(fixture)
        _ = fixture.monitor.report(a, phase: .idle, reason: nil)     // done
        _ = fixture.monitor.report(b, phase: .blocked, reason: nil)
        _ = fixture.monitor.report(c, phase: .blocked, reason: nil)
        #expect(fixture.monitor.nextAttention() === b)

        let project = fixture.workspace.projects[0]
        #expect(fixture.monitor.rollup(for: project) == AgentRollup(phase: .blocked, count: 1))

        fixture.monitor.focusNextAttention()
        #expect(fixture.revealed == [b.id])
        #expect(fixture.workspace.focusedSession === b)
        // From the focused one, onward, wrapping.
        #expect(fixture.monitor.nextAttention() === c)
        fixture.monitor.focusNextAttention()
        #expect(fixture.monitor.nextAttention() === a)
        fixture.monitor.focusNextAttention()
        // Focusing the finished one acknowledged it.
        #expect(fixture.status(a)?.phase == .idle)
        #expect(fixture.monitor.nextAttention() === b)
    }

    @Test func nothingNeedsAttentionWithoutBlockedOrDone() {
        let fixture = AgentFixture()
        _ = threeProjects(fixture)
        #expect(fixture.monitor.nextAttention() == nil)
        #expect(!fixture.monitor.hasAttention)
        fixture.monitor.focusNextAttention()
        #expect(fixture.revealed.isEmpty)
    }

    @Test func theRosterIsInWorkspaceOrderAndRenamesAreTheUsers() throws {
        let fixture = AgentFixture()
        let (a, b, c, _) = threeProjects(fixture)
        #expect(fixture.monitor.roster.map(\.id) == [a.id, b.id, c.id])
        _ = fixture.monitor.report(c, phase: .blocked, reason: nil)
        // Not re-sorted by state: rows never jump under the pointer.
        #expect(fixture.monitor.roster.map(\.id) == [a.id, b.id, c.id])

        fixture.monitor.rename(sessionID: a.id, to: "  <b>Reviewer</b>  ")
        let state = try #require(fixture.monitor.state(for: a.id))
        // Only whitespace is touched; the views show it as plain text.
        #expect(state.displayName == "<b>Reviewer</b>")
        fixture.monitor.rename(sessionID: a.id, to: "   ")
        #expect(state.customLabel == nil)
        #expect(state.displayName.hasPrefix("agent-"))
        #expect(state.rosterLabel == "working")
    }
}

@MainActor
struct PublishingTests {
    @Test func everyStateChangeIsAnnouncedOnce() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        var announced = 0
        let subscription = fixture.monitor.objectWillChange.sink { _ in announced += 1 }
        defer { subscription.cancel() }
        _ = fixture.launch(.claude, in: session)
        fixture.monitor.tick()
        #expect(announced > 0)
        let after = announced
        // Unchanged polling announces nothing.
        fixture.monitor.tick()
        fixture.monitor.tick()
        #expect(announced == after)
    }
}
