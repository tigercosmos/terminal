//
//  CodexReferenceTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AgentModel

/// How a Codex pane finds the conversation it is in: the files its process
/// holds, read off the main actor, else the live thread matched by its
/// directory and start.
@MainActor
struct CodexReferenceTests {
    static let firstThread = "aaaaaaaa-1111-4000-8000-000000000001"
    static let secondThread = "aaaaaaaa-2222-4000-8000-000000000002"

    /// A live thread as Codex leaves it: its writer's lock and its rollout,
    /// whose first line names its directory and creation.
    func writeThread(_ fixture: AgentFixture, id: String, cwd: String, createdAt: Date) throws {
        let codex = fixture.home.appendingPathComponent(".codex", isDirectory: true)
        let locks = codex.appendingPathComponent("thread-writer-locks", isDirectory: true)
        let day = codex.appendingPathComponent("sessions/2026/11/26", isDirectory: true)
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try Data().write(to: locks.appendingPathComponent("\(id).lock"))
        let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(createdAt)
        let header = #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(cwd)","timestamp":"\#(timestamp)","originator":"codex-tui"}}"#
        try Data((header + "\n").utf8).write(to: day.appendingPathComponent("rollout-2026-11-26T10-00-00-\(id).jsonl"))
    }

    func state(_ fixture: AgentFixture, _ session: TerminalSession) throws -> AgentSessionState {
        try #require(fixture.monitor.state(for: session.id))
    }

    @Test func aCodexAloneInItsDirectoryIsMatchedToItsThread() async throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let work = fixture.home.path
        let now = Date()
        let pid = fixture.launch(.codex, in: session)
        fixture.monitor.environment.workingDirectory = { _ in work }
        fixture.monitor.environment.startDate = { $0 == pid ? now.addingTimeInterval(-10) : nil }
        try writeThread(fixture, id: Self.firstThread, cwd: work, createdAt: now.addingTimeInterval(-9))
        fixture.monitor.tick()
        try await fixture.settle()
        #expect(try state(fixture, session).sessionReference?.sessionID == Self.firstThread)
    }

    /// The second pane's Codex started first and was prompted at once; the
    /// first pane's started a moment later, before the same tick. Matching
    /// the first pane before the second was recognized handed it the
    /// second's thread. Neither can be told from the other, so both wait.
    @Test func twoCodexAgentsSeenInOneTickNeverTakeEachOthersThread() async throws {
        let fixture = AgentFixture()
        let first = fixture.newTerminal()
        let second = fixture.newTerminal()
        let work = fixture.home.path
        let now = Date()
        let secondPID = fixture.launch(.codex, in: second)
        let firstPID = fixture.launch(.codex, in: first)
        let started = [secondPID: now.addingTimeInterval(-10), firstPID: now.addingTimeInterval(-9.5)]
        fixture.monitor.environment.workingDirectory = { _ in work }
        fixture.monitor.environment.startDate = { started[$0] }
        try writeThread(fixture, id: Self.secondThread, cwd: work, createdAt: now.addingTimeInterval(-9.8))
        #expect(fixture.workspace.projects.flatMap(\.sessions).map(\.id) == [first.id, second.id])

        fixture.monitor.tick()
        try await fixture.settle()
        #expect(try state(fixture, first).sessionReference == nil)
        #expect(try state(fixture, second).sessionReference == nil)
    }

    /// A Codex in front of another pane's shell counts before any tick has
    /// given it a status.
    @Test func aCodexNotYetRecognizedStillCountsAsUnmatched() {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let other = fixture.newTerminal()
        fixture.monitor.environment.workingDirectory = { _ in "/work" }
        #expect(!fixture.monitor.hasOtherUnreferencedCodexAgent(cwd: "/work", excluding: session.id))
        fixture.launch(.codex, in: other)
        #expect(fixture.monitor.status(for: other.id) == nil)
        #expect(fixture.monitor.hasOtherUnreferencedCodexAgent(cwd: "/work", excluding: session.id))
        #expect(!fixture.monitor.hasOtherUnreferencedCodexAgent(cwd: "/elsewhere", excluding: session.id))
    }

    /// Every descriptor is a `stat` and a `readlink`: never on the main
    /// actor, and only the agent and its first few children.
    @Test func theDescriptorsAreReadOffTheMainActorAndBounded() async throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let pid = fixture.launch(.codex, in: session)
        let reads = Locked<[(pid: Int32, onMain: Bool)]>([])
        let children = (1...20).map { pid + Int32($0) }
        fixture.monitor.environment.childPIDs = { $0 == pid ? children : [] }
        fixture.monitor.environment.openFilePaths = { read in
            reads.value.append((read, Thread.isMainThread))
            return []
        }
        fixture.monitor.tick()
        try await fixture.settle()
        #expect(reads.value.map(\.pid) == [pid] + children.prefix(AgentMonitor.codexChildrenRead))
        #expect(!reads.value.contains { $0.onMain })
    }

    /// The process whose files name the thread is read once, not again to
    /// take the answer.
    @Test func theProcessThatAnswersIsReadOnce() async throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let pid = fixture.launch(.codex, in: session)
        let reads = Locked<[Int32]>([])
        let files = ["/home/x/.codex/thread-writer-locks/\(Self.firstThread).lock"]
        fixture.monitor.environment.childPIDs = { $0 == pid ? [pid + 1, pid + 2] : [] }
        fixture.monitor.environment.openFilePaths = { read in
            reads.value.append(read)
            return read == pid + 1 ? files : []
        }
        fixture.monitor.tick()
        try await fixture.settle()
        #expect(reads.value == [pid, pid + 1])
        #expect(try state(fixture, session).sessionReference?.sessionID == Self.firstThread)
    }

    /// The agent was replaced under the same PID while its files were read:
    /// what they named was the old process's conversation.
    @Test func anAnswerAboutAProcessThatHasGoneIsDropped() async throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let pid = fixture.launch(.codex, in: session, pid: 900)
        let release = DispatchSemaphore(value: 0)
        let files = [
            "/home/x/.codex/thread-writer-locks/\(Self.firstThread).lock",
            "/home/x/.codex/sessions/2026/11/26/rollout-2026-11-26T10-00-00-\(Self.firstThread).jsonl",
        ]
        fixture.monitor.environment.openFilePaths = { _ in
            // Bounded, so a read made on the main actor fails the test
            // instead of hanging it.
            _ = release.wait(timeout: .now() + 2)
            return files
        }
        fixture.monitor.tick()
        fixture.exit(session)
        _ = fixture.launch(.codex, in: session, pid: pid)
        release.signal()
        try await fixture.settle()
        #expect(try state(fixture, session).sessionReference == nil)

        // The next tick reads for the process there now, and that lands.
        release.signal()
        fixture.monitor.tick()
        try await fixture.settle()
        #expect(try state(fixture, session).sessionReference?.sessionID == Self.firstThread)
    }
}
