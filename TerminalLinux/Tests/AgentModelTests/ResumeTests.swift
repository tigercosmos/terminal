//
//  ResumeTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AgentModel

@MainActor
struct ResumeTests {
    static let conversation = "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6"

    /// A Claude Code transcript for `id` under the fixture's home, as Claude
    /// Code files it.
    func writeTranscript(_ fixture: AgentFixture, id: String = conversation) throws {
        let folder = fixture.home.appendingPathComponent(".claude/projects/-tmp-work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: folder.appendingPathComponent("\(id).jsonl"))
    }

    func snapshot(_ id: String = conversation, alias: String = "reviewer", label: String? = "Review") throws
        -> SessionSnapshot.ProjectSnapshot.AgentSnapshot {
        SessionSnapshot.ProjectSnapshot.AgentSnapshot(
            reference: try #require(KeroAgentSessionReference(kind: .claude, sessionID: id)),
            alias: alias, customLabel: label
        )
    }

    /// A terminal as a restore makes it: with the agent its snapshot named.
    func restored(_ fixture: AgentFixture, _ agent: SessionSnapshot.ProjectSnapshot.AgentSnapshot) -> TerminalSession {
        let session = fixture.newTerminal()
        session.restoredAgent = agent
        return session
    }

    @Test func aRestoredConversationIsResumedOnceInItsShell() throws {
        let fixture = AgentFixture()
        try writeTranscript(fixture)
        let agent = try snapshot()
        let session = restored(fixture, agent)
        fixture.monitor.tick()
        #expect(fixture.monitor.resumeDecisions[session.id] == .scheduled)
        // Saved unchanged while the resume waits.
        #expect(session.restoredAgent == agent)
        #expect(fixture.surface(session).sentText.isEmpty)

        fixture.clock.advance(by: 0)
        let line = "'claude' '--resume' '\(Self.conversation)'"
        #expect(fixture.surface(session).sentText == [line + "\r"])
        #expect(fixture.monitor.resumeDecisions[session.id] == .resumed(commandLine: line))
        let state = try #require(fixture.monitor.state(for: session.id))
        #expect(fixture.status(session)?.alias == "reviewer")
        #expect(fixture.status(session)?.phase == .working)
        #expect(state.displayName == "Review")
        #expect(state.sessionReference == agent.reference)
        #expect(session.restoredAgent == agent)

        // The agent comes up; ticks, focus and time never type it again.
        _ = fixture.launch(.claude, in: session)
        for _ in 0..<5 {
            fixture.monitor.tick()
            fixture.clock.advance(by: 1)
        }
        #expect(fixture.surface(session).sentText.count == 1)
        #expect(fixture.status(session)?.phase == .created)
        // The grace for a restore is long: the shells all start at once.
        #expect(session.restoredAgent == agent)
    }

    @Test func theSettingOffLeavesAPlainShellAndForgetsTheConversation() throws {
        let fixture = AgentFixture()
        fixture.resumes = false
        try writeTranscript(fixture)
        let session = restored(fixture, try snapshot())
        fixture.monitor.tick()
        fixture.clock.advance(by: 5)
        #expect(fixture.monitor.resumeDecisions[session.id] == .settingOff)
        #expect(fixture.surface(session).sentText.isEmpty)
        #expect(session.restoredAgent == nil)
    }

    @Test func aConversationWithNoTranscriptIsNotResumed() throws {
        let fixture = AgentFixture()
        let session = restored(fixture, try snapshot())
        fixture.monitor.tick()
        fixture.clock.advance(by: 5)
        #expect(fixture.monitor.resumeDecisions[session.id] == .transcriptMissing)
        #expect(fixture.surface(session).sentText.isEmpty)

        // Codex: only a rollout path that exists counts.
        let missing = try #require(KeroAgentSessionReference(
            kind: .codex, sessionID: Self.conversation, transcriptPath: "/nonexistent/rollout.jsonl"
        ))
        #expect(!fixture.monitor.transcriptExists(missing))
        let rollout = fixture.home.appendingPathComponent("rollout-\(Self.conversation).jsonl")
        try Data("{}\n".utf8).write(to: rollout)
        let present = try #require(KeroAgentSessionReference(
            kind: .codex, sessionID: Self.conversation, transcriptPath: rollout.path
        ))
        #expect(fixture.monitor.transcriptExists(present))
    }

    @Test func twoPanesWithOneConversationResumeItInTheFirstOnly() throws {
        let fixture = AgentFixture()
        try writeTranscript(fixture)
        let first = restored(fixture, try snapshot())
        let second = restored(fixture, try snapshot())
        fixture.monitor.tick()
        fixture.clock.advance(by: 1)
        #expect(fixture.monitor.resumeDecisions[first.id] == .resumed(
            commandLine: "'claude' '--resume' '\(Self.conversation)'"
        ))
        #expect(fixture.monitor.resumeDecisions[second.id] == .alreadyResumed)
        #expect(fixture.surface(second).sentText.isEmpty)
        #expect(second.restoredAgent == nil)
    }

    @Test func resumesAreStaggered() throws {
        let fixture = AgentFixture()
        let ids = ["aaaaaaaa-0000-4000-8000-000000000001", "aaaaaaaa-0000-4000-8000-000000000002",
                   "aaaaaaaa-0000-4000-8000-000000000003"]
        for id in ids { try writeTranscript(fixture, id: id) }
        let sessions = try ids.map { restored(fixture, try snapshot($0)) }
        fixture.monitor.tick()
        fixture.clock.advance(by: 0)
        #expect(sessions.map { fixture.surface($0).sentText.count } == [1, 0, 0])
        fixture.clock.advance(by: 0.15)
        #expect(sessions.map { fixture.surface($0).sentText.count } == [1, 1, 0])
        fixture.clock.advance(by: 0.15)
        #expect(sessions.map { fixture.surface($0).sentText.count } == [1, 1, 1])
    }

    @Test func aBusyShellIsNotTypedInto() throws {
        let fixture = AgentFixture()
        try writeTranscript(fixture)
        let session = restored(fixture, try snapshot())
        fixture.surface(session).foregroundPID = 4_242 // a job, not the shell
        fixture.monitor.tick()
        fixture.clock.advance(by: 4)
        #expect(fixture.monitor.resumeDecisions[session.id] == .shellUnavailable)
        #expect(fixture.surface(session).sentText.isEmpty)
        #expect(session.restoredAgent == nil)
    }

    @Test func aShellThatIsSlowToStartIsWaitedForWithinABound() throws {
        let fixture = AgentFixture()
        try writeTranscript(fixture)
        let session = restored(fixture, try snapshot())
        let surface = fixture.surface(session)
        let shell = surface.childPID
        surface.foregroundPID = nil
        fixture.monitor.tick()
        fixture.clock.advance(by: 1)
        #expect(surface.sentText.isEmpty)
        surface.foregroundPID = shell
        fixture.clock.advance(by: 0.1)
        #expect(surface.sentText.count == 1)
    }

    @Test func aDamagedAliasBecomesTheKindsName() throws {
        let fixture = AgentFixture()
        try writeTranscript(fixture)
        let session = restored(fixture, try snapshot(alias: "<i>evil</i>\nname"))
        fixture.monitor.tick()
        fixture.clock.advance(by: 0)
        #expect(fixture.status(session)?.alias == "claude")
    }

    @Test func aRunningAgentsConversationIsWhatThePaneSaves() throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let pid = fixture.launch(.claude, in: session)
        // Claude Code's registry for its PID.
        let sessions = fixture.home.appendingPathComponent(".claude/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data(#"{"pid":\#(pid),"sessionId":"\#(Self.conversation)"}"#.utf8)
            .write(to: sessions.appendingPathComponent("\(pid).json"))
        fixture.monitor.tick()
        let saved = try #require(session.restoredAgent)
        #expect(saved.reference.sessionID == Self.conversation)
        #expect(saved.alias == "claude")
        fixture.monitor.rename(sessionID: session.id, to: "Mine")
        #expect(session.restoredAgent?.customLabel == "Mine")
        // Once the agent has gone, the pane saves nothing for it.
        fixture.exit(session)
        fixture.monitor.tick()
        #expect(session.restoredAgent == nil)
    }

    @Test func aFIFOWhereTheRegistryShouldBeIsNeverOpenedForBlockingReads() throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let pid = fixture.launch(.claude, in: session)
        let sessions = fixture.home.appendingPathComponent(".claude/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        #expect(mkfifo(sessions.appendingPathComponent("\(pid).json").path, 0o600) == 0)
        fixture.monitor.tick()
        #expect(fixture.status(session)?.phase == .idle)
        #expect(session.restoredAgent == nil)
    }

    @Test func aCodexAgentsOpenRolloutNamesItsConversation() async throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let pid = fixture.launch(.codex, in: session)
        let rollout = "/home/x/.codex/sessions/2026/11/26/rollout-2026-11-26T10-00-00-\(Self.conversation).jsonl"
        fixture.openFiles[pid] = ["/home/x/.codex/thread-writer-locks/\(Self.conversation).lock", rollout]
        fixture.monitor.tick()
        try await fixture.settle()
        let saved = try #require(session.restoredAgent)
        #expect(saved.reference.kind == .codex)
        #expect(saved.reference.sessionID == Self.conversation)
    }
}
