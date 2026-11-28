//
//  AlacrittySessionTests.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Foundation
import Synchronization
import TerminalCore
import TestScratch
import Testing

@testable import AlacrittyHost

/// A real bash on a real PTY through the bridge. Every wait ends on the
/// session's own events; the timeout only bounds a failure.
@Suite(.serialized)
struct AlacrittySessionTests {
    @Test func echoResizeAndExitRoundTrip() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        let pid = try #require(session.childPID)

        try await probe.expect("prompt") { session.visibleLines().contains("$") }

        // Assembled by printf, so it appears verbatim only as output, never in
        // the echoed command line.
        let id = UUID().uuidString.prefix(8)
        session.write("printf 'MARK-%s\\n' \(id)\n")
        try await probe.expect("marker") { session.visibleLines().contains("MARK-\(id)") }

        let target = AlacrittyGridSize(columns: 100, rows: 30)
        #expect(session.resize(to: target, cell: AlacrittyCellSize(width: 8, height: 16)))
        #expect(session.reportedGridSize == target)
        #expect(!session.resize(to: target, cell: AlacrittyCellSize(width: 8, height: 16)))
        session.write("printf 'SIZE-%s\\n' \"$(stty size)\"\n")
        try await probe.expect("stty size") { session.visibleLines().contains("SIZE-30 100") }

        session.write("exit\n")
        try await probe.expect("exit") { session.hasExited }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(probe.events.filter { $0 == .exit }.count == 1)
    }

    /// The bridge's `free` does not join its PTY thread, so callbacks can land
    /// after it. They must resolve to nothing, and the shell must still die.
    @Test func closingWhileOutputStreamsIsSafe() async throws {
        let session = try makeShell(arguments: ["-c", "while :; do echo flood; done"])
        let probe = Probe(session: session)
        let pid = try #require(session.childPID)
        try await probe.expect("output") { session.visibleLines().contains("flood") }
        // A child inherits the spawning thread's signal mask. Swift's main
        // actor here runs on a libdispatch thread that blocks nearly every
        // signal, and a shell that inherits that ignores the SIGHUP below.
        #expect(blockedSignals(of: pid) == 0)

        session.close()
        session.close()
        #expect(session.isClosed)
        #expect(session.visibleLines().isEmpty)
        session.write("ignored\n")

        // Polled: once closed, the session has no events left to wait on.
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "the PTY thread should SIGHUP and reap")
    }

    /// A session's `deinit` is nonisolated: when the last reference goes on
    /// another thread, it unregisters and frees the handle there while the
    /// main actor goes on registering sessions, and while events it can no
    /// longer receive are still queued for it. Run with `--sanitize=thread`
    /// to see the race on the directory this guards against.
    @Test func releasingASessionOffTheMainActorIsSafe() async throws {
        let other = try makeShell()
        defer { other.close() }
        for _ in 0..<5 {
            // OSC 7 is not coalesced, so every report queues its own hop.
            let handoff = SessionHandoff(
                try makeShell(arguments: ["-c", "while :; do printf '\\033]7;file:///tmp\\007'; done"])
            )
            let probe = Probe(session: try #require(handoff.session))
            let pid = try #require(handoff.session?.childPID)
            try await probe.expect("reports") { probe.events.count > 10 }

            DispatchQueue.global().async {
                handoff.session = nil
                handoff.released.store(true, ordering: .releasing)
            }
            while !handoff.released.load(ordering: .acquiring) {
                let token = AlacrittySessionDirectory.nextToken()
                AlacrittySessionDirectory.register(other, for: token)
                AlacrittySessionDirectory.unregister(token)
            }

            // Sleeping lets the queued reports run, against no session.
            let deadline = ContinuousClock.now + .seconds(10)
            while kill(pid, 0) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(kill(pid, 0) == -1 && errno == ESRCH, "freeing the handle should end the shell")
        }
    }

    /// Only kinds where a newer event repeats or replaces an older one are
    /// coalesced; a flood of them must still end on the newest title, and
    /// every clipboard request must arrive.
    @Test func floodsCoalesceTitlesAndBellsButNotClipboardRequests() async throws {
        let script = """
            i=0; while [ $i -lt 300 ]; do printf '\\033]0;title-%s\\007\\a' $i; i=$((i+1)); done
            printf '\\033]52;c;?\\007\\033]52;c;?\\007\\033]52;c;?\\007'
            printf '\\033]0;last\\007'; sleep 600
            """
        let session = try makeShell(arguments: ["-c", script])
        defer { session.close() }
        let probe = Probe(session: session)
        // Holding the main actor keeps every event the flood raises waiting
        // for the hop, as a main loop that falls behind would.
        usleep(500_000)
        let loads = { probe.events.filter { if case .clipboardLoad = $0 { true } else { false } } }
        try await probe.expect("the last title and every request") {
            probe.events.contains(.title("last")) && loads().count == 3
        }

        let titles = probe.events.filter { if case .title = $0 { true } else { false } }
        let bells = probe.events.filter { $0 == .bell }
        #expect(titles.count < 10, "\(titles.count) titles")
        #expect(!bells.isEmpty && bells.count < 10, "\(bells.count) bells")
        #expect(loads().count == 3)
    }

    @Test func concurrentSessionsKeepTheirOwnEvents() async throws {
        let sessions = try (0..<4).map { _ in try makeShell() }
        defer { sessions.forEach { $0.close() } }
        let probes = sessions.map(Probe.init(session:))
        for (index, session) in sessions.enumerated() {
            session.write("printf 'PANE-%s\\n' \(index)\n")
        }
        for (index, session) in sessions.enumerated() {
            try await probes[index].expect("pane \(index)") {
                session.visibleLines().contains("PANE-\(index)")
            }
            let others = (0..<4).filter { $0 != index }
            #expect(others.allSatisfy { !session.visibleLines().contains("PANE-\($0)") })
        }
    }

    /// Exit detection rides on a process-wide SIGCHLD handler the bridge's
    /// PTY layer installs. Foundation's `Process` — which the app uses to run
    /// git all day — must not take that over or reap the shell first.
    @Test func exitIsObservedAfterFoundationProcessRuns() async throws {
        let session = try makeShell()
        defer { session.close() }
        let probe = Probe(session: session)
        try await probe.expect("prompt") { session.visibleLines().contains("$") }

        for _ in 0..<3 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "exit 3"]
            try process.runWithDefaultSignals()
            process.waitUntilExit()
            #expect(process.terminationStatus == 3)
        }

        session.write("exit\n")
        try await probe.expect("exit") { session.hasExited }
        #expect(session.foregroundPID == nil)
    }

    @Test func missingWorkingDirectoryThrowsBeforeSpawning() {
        #expect(throws: AlacrittySessionError.invalidWorkingDirectory("/nonexistent/directory")) {
            try AlacrittySession(
                launch: AlacrittyLaunch(program: "/bin/sh", workingDirectory: "/nonexistent/directory"),
                grid: AlacrittyGridSize(columns: 80, rows: 24),
                cell: AlacrittyCellSize(width: 8, height: 16)
            )
        }
    }

    @Test func spawnFailureThrows() {
        // Alacritty's tty layer spawns with posix_spawn-style semantics, so a
        // missing program fails in `terminal_alacritty_new`, not later.
        #expect(throws: AlacrittySessionError.self) {
            try makeShell(program: "/nonexistent/shell")
        }
    }

    @Test func decodesPayloadsDefensively() {
        typealias Session = AlacrittySession
        #expect(Session.decode(kind: UInt32(TERMINAL_EVENT_CLIPBOARD_LOAD), payload: [1, 0, 0, 0, 0, 0, 0, 0])
            == .clipboardLoad(requestID: 1))
        #expect(Session.decode(kind: UInt32(TERMINAL_EVENT_CLIPBOARD_LOAD), payload: [1]) == nil)
        #expect(Session.decode(kind: UInt32(TERMINAL_EVENT_SHELL_COMMAND_FINISHED), payload: [2, 0, 0, 0])
            == .shellCommandFinished(exitCode: 2))
        #expect(Session.decode(kind: UInt32(TERMINAL_EVENT_SHELL_COMMAND_FINISHED), payload: [255, 255, 255, 255])
            == .shellCommandFinished(exitCode: nil))
        #expect(Session.decode(kind: UInt32(TERMINAL_EVENT_PROGRESS), payload: [1, 40, 1])
            == .progress(state: 1, percent: 40))
        #expect(Session.decode(kind: UInt32(TERMINAL_EVENT_PROGRESS), payload: [9, 40, 1]) == nil)
        #expect(Session.decode(kind: 999, payload: []) == nil)
    }
}

func makeShell(
    program: String = "/bin/bash",
    arguments: [String] = ["--noprofile", "--norc"]
) throws -> AlacrittySession {
    try AlacrittySession(
        launch: AlacrittyLaunch(
            program: program,
            arguments: arguments,
            workingDirectory: NSTemporaryDirectory(),
            // An interactive bash saves history on exit; keep it out of the
            // user's own file. And a home of the tests' own: bash reads
            // `~/.inputrc`, and the programs it runs `~/.terminfo`.
            environment: [
                "TERM": "xterm-256color", "COLORTERM": "truecolor", "PS1": "$ ", "HISTFILE": "/dev/null",
                "HOME": shellHome,
            ]
        ),
        grid: AlacrittyGridSize(columns: 80, rows: 24),
        cell: AlacrittyCellSize(width: 8, height: 16)
    )
}

/// An empty directory under `/tmp` — `home` beside a `ScratchDirectory`'s
/// marker — made once for these tests' shells as their home and left behind.
nonisolated let shellHome: String = {
    let home = ScratchDirectory.make(prefix: "alacritty-host-home").path + "/home"
    return mkdir(home, 0o700) == 0 ? home : "/nonexistent"
}()

/// `SigBlk` from procfs: the mask of signals `pid` has blocked.
func blockedSignals(of pid: Int32) -> UInt64? {
    guard let status = try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8)
    else { return nil }
    let line = status.split(separator: "\n").first { $0.hasPrefix("SigBlk:") }
    return line.flatMap { UInt64($0.dropFirst("SigBlk:".count).trimmingCharacters(in: .whitespaces), radix: 16) }
}

/// Resumes a waiter on the first event after which its condition holds.
final class Probe {
    private(set) var events: [AlacrittySession.Event] = []
    private var waiter: (generation: Int, condition: () -> Bool, continuation: CheckedContinuation<Bool, Never>)?
    private var generation = 0

    init(session: AlacrittySession) {
        session.onEvent = { [weak self] event in self?.record(event) }
    }

    private func record(_ event: AlacrittySession.Event) {
        if event != .wakeup { events.append(event) }
        guard let waiter, waiter.condition() else { return }
        self.waiter = nil
        waiter.continuation.resume(returning: true)
    }

    func expect(
        _ what: String, timeout: Duration = .seconds(10), until condition: @escaping () -> Bool
    ) async throws {
        if condition() { return }
        generation += 1
        let generation = generation
        let met = await withCheckedContinuation { continuation in
            waiter = (generation, condition, continuation)
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.expire(generation)
            }
        }
        try #require(met, "timed out waiting for \(what)")
    }

    private func expire(_ generation: Int) {
        guard let waiter, waiter.generation == generation else { return }
        self.waiter = nil
        waiter.continuation.resume(returning: false)
    }
}

/// Holds a session until another thread takes the last reference away.
nonisolated final class SessionHandoff: @unchecked Sendable {
    var session: AlacrittySession?
    let released = Atomic<Bool>(false)

    init(_ session: AlacrittySession) {
        self.session = session
    }
}
