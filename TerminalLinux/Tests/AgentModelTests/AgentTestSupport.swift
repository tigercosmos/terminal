//
//  AgentTestSupport.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import AgentModel

// The terminals with no terminal are the shared `FakeTerminalSurface`s
// (`Tests/WorkspaceFakes`): the shell and foreground PIDs a test sets — each
// new one's counting up from the fixture's first — and what was typed into
// it.

/// Work scheduled with `AgentEnvironment.after`, run when the test moves the
/// clock past it.
final class ManualClock {
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private var pending: [(due: Date, body: @MainActor () -> Void)] = []

    func schedule(_ delay: Duration, _ body: @escaping @MainActor () -> Void) {
        let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        pending.append((now.addingTimeInterval(seconds), body))
    }

    /// Moves the clock and runs everything due, in order, including work
    /// that work schedules.
    func advance(by seconds: TimeInterval) {
        let target = now.addingTimeInterval(seconds)
        while let index = pending.indices.filter({ pending[$0].due <= target })
            .min(by: { pending[$0].due < pending[$1].due }) {
            let item = pending.remove(at: index)
            now = max(now, item.due)
            item.body()
        }
        now = target
    }

    var pendingCount: Int { pending.count }
}

/// A fresh, empty directory for one test: `name` in a `ScratchDirectory`,
/// beside its marker, so what a test lists there is only its own. Never
/// deleted: a test never deletes a tree.
func temporaryDirectory(_ name: String = "agents") -> URL {
    let url = ScratchDirectory.make(prefix: "tam-\(name)").appendingPathComponent(name, isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

/// The repository's integration files and skill, which the app ships.
enum RepositoryResources {
    static let terminal = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("../../../terminal").standardizedFileURL
    static var integrations: URL { terminal.appendingPathComponent("AgentIntegrations", isDirectory: true) }
    static var skill: URL { terminal.appendingPathComponent("Skills/terminal-automation", isDirectory: true) }
}

/// A value the main actor sets and a reader off it reads: what a fixture
/// hands the environment's Sendable readers.
nonisolated final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// A workspace of fake terminals and a monitor whose every process read,
/// clock and notification is scripted.
@MainActor
final class AgentFixture {
    let workspace = Workspace()
    let factory = FakeSurfaceFactory(firstShellPID: 10_000)
    let clock = ManualClock()
    let home = temporaryDirectory("home")
    let monitor: AgentMonitor
    /// The agent CLI each PID is, as recognition would find it.
    var kinds: [Int32: KeroAgentKind] = [:]
    var notifications: [(sessionID: UUID, message: String)] = []
    var revealed: [UUID] = []
    var windowActive = true
    var resumes = true
    /// Read off the main actor, as `processOpenFilePaths` is.
    let openFilesByPID = Locked<[Int32: [String]]>([:])
    var openFiles: [Int32: [String]] {
        get { openFilesByPID.value }
        set { openFilesByPID.value = newValue }
    }
    /// Processes that have exited: recognized as nothing, with no start.
    var exited: Set<Int32> = []
    /// Each process's start, in clock ticks; a launch gives a new one, so a
    /// PID launched again is another process. Any other PID runs, started
    /// at tick 1.
    var starts: [Int32: UInt64] = [:]
    private var nextStart: UInt64 = 1_000

    init() {
        workspace.surfaceFactory = factory
        var environment = AgentEnvironment.live(homeURL: home, variables: [:])
        monitor = AgentMonitor(workspace: workspace, environment: environment)
        environment.recognize = { [unowned self] in self.exited.contains($0) ? nil : self.kinds[$0] }
        environment.childPIDs = { _ in [] }
        let openFiles = openFilesByPID
        environment.openFilePaths = { openFiles.value[$0] ?? [] }
        environment.workingDirectory = { _ in nil }
        environment.startDate = { _ in nil }
        environment.processStart = { [unowned self] in self.exited.contains($0) ? nil : (self.starts[$0] ?? 1) }
        environment.sshConnection = { _ in nil }
        environment.remoteDestination = { _ in nil }
        environment.now = { [unowned self] in self.clock.now }
        environment.after = { [unowned self] delay, body in self.clock.schedule(delay, body) }
        monitor.environment = environment
        monitor.isWindowActive = { [unowned self] in self.windowActive }
        monitor.resumesAgents = { [unowned self] in self.resumes }
        monitor.notify = { [unowned self] id, message in self.notifications.append((id, message)) }
        monitor.reveal = { [unowned self] id in
            self.revealed.append(id)
            self.workspace.revealSession(id: id)
        }
    }

    /// A new project with one terminal, selected.
    @discardableResult
    func newTerminal() -> TerminalSession {
        let project = workspace.newProject()
        return project.sessions[0]
    }

    func surface(_ session: TerminalSession) -> FakeTerminalSurface { factory.surfaces[session.id]! }

    /// Puts agent `kind` in the foreground of `session` as a new process
    /// `pid`.
    @discardableResult
    func launch(_ kind: KeroAgentKind, in session: TerminalSession, pid: Int32? = nil) -> Int32 {
        let surface = surface(session)
        let pid = pid ?? (surface.childPID! + 1)
        start(pid)
        kinds[pid] = kind
        surface.foregroundPID = pid
        return pid
    }

    /// Puts a new process `pid` that is no agent — `vim`, `less` — in the
    /// foreground of `session`, leaving whatever was there running.
    func run(_ pid: Int32, in session: TerminalSession) {
        start(pid)
        kinds[pid] = nil
        surface(session).foregroundPID = pid
    }

    private func start(_ pid: Int32) {
        exited.remove(pid)
        nextStart += 1
        starts[pid] = nextStart
    }

    /// The job in front exited: the shell is in front again.
    func exit(_ session: TerminalSession) {
        let surface = surface(session)
        if let front = surface.foregroundPID, front != surface.childPID { exited.insert(front) }
        surface.foregroundPID = surface.childPID
    }

    /// Lets every read the monitor sent off the main actor land.
    func settle() async throws {
        let deadline = Date().addingTimeInterval(5)
        while monitor.states.values.contains(where: { $0.observation.codexFilesRead != nil }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!monitor.states.values.contains { $0.observation.codexFilesRead != nil }, "a read never landed")
    }

    func status(_ session: TerminalSession) -> AgentStatus? { monitor.status(for: session.id) }

    /// Makes `session` the one the user is not looking at, by selecting
    /// another project.
    func lookAway(from session: TerminalSession) -> TerminalSession {
        let other = newTerminal()
        #expect(workspace.focusedSession === other)
        _ = session
        return other
    }
}
