//
//  GitCommandTimeoutTests.swift
//  TerminalCore
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing

@testable import TerminalCore

/// Every panel runs Git synchronously on a background task and waits for it.
/// A Git that never returns — a disconnected volume, a credential helper
/// waiting on a prompt, a repository whose lock is never released — used to
/// leave the panel spinning for the rest of the session. These pin the way out.
struct GitCommandTimeoutTests {
    /// A repository whose only unusual property is an alias that never
    /// returns. `exec` with redirections means the sleeping process does not
    /// inherit Git's pipes, so killing Git really does end the read.
    private nonisolated func hangingRepository() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("git-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q"]
        git.currentDirectoryURL = root
        git.standardOutput = FileHandle.nullDevice
        git.standardError = FileHandle.nullDevice
        try git.runWithDefaultSignals()
        git.waitUntilExit()
        return root
    }

    private let hangingAlias = "alias.hang=!exec sleep 45 </dev/null >/dev/null 2>&1"

    /// The point of the whole mechanism: come back, and say why.
    @Test func aGitThatNeverReturnsIsGivenUpOn() throws {
        let root = try hangingRepository()
        defer { ScratchCleanup.remove(root) }

        let started = Date()
        let result = GitCommand.run(
            ["-c", hangingAlias, "hang"],
            in: GitDirectory(root.path),
            timeout: 1
        )
        let elapsed = Date().timeIntervalSince(started)

        #expect(result.status == GitCommand.timedOutStatus)
        #expect(result.stderr.contains("did not respond"))
        // The command would have taken 45s. Anything near that means the wait
        // was never bounded, or the reader threads outlived the process.
        #expect(elapsed < 15)
    }

    /// The timeout must not become a ceiling on ordinary commands: a fast
    /// command reports its own status, not the giving-up one.
    @Test func aCommandThatAnswersIsUnaffected() throws {
        let root = try hangingRepository()
        defer { ScratchCleanup.remove(root) }

        let result = GitCommand.run(
            ["rev-parse", "--show-toplevel"], in: GitDirectory(root.path), timeout: 30
        )

        #expect(result.status == 0)
        #expect(!result.stdout.isEmpty)
        #expect(!result.stderr.contains("did not respond"))
    }

    /// A helper Git starts inherits Git's pipes and can outlive it — here
    /// the alias's own command, a `sleep` that goes on holding stdout and
    /// stderr after Git is killed. Waiting for the pipes' EOF after the kill
    /// ran the timeout out to the helper's own end, thirty seconds on.
    @Test nonisolated func aHelperHoldingThePipesDoesNotOutlastTheDeadline() async throws {
        let root = try hangingRepository()

        let (result, elapsed) = await Self.timed {
            GitCommand.run(["-c", "alias.hold=!/bin/sleep 30", "hold"], in: GitDirectory(root.path), timeout: 1)
        }

        #expect(result.status == GitCommand.timedOutStatus)
        #expect(result.stderr.contains("did not respond"))
        #expect(elapsed < 10, "the wait ran \(elapsed)s, past the deadline")
    }

    /// The same helper behind a Git that answered: Git's own status and
    /// output, as soon as Git is done, with or without a deadline.
    @Test nonisolated func aGitThatAnsweredIsNotHeldByAHelperItLeftBehind() async throws {
        let root = try hangingRepository()
        let alias = "alias.answer=!echo answered; /bin/sleep 30 &"

        for timeout in [20, nil] as [TimeInterval?] {
            let (result, elapsed) = await Self.timed {
                GitCommand.run(["-c", alias, "answer"], in: GitDirectory(root.path), timeout: timeout)
            }

            #expect(result.status == 0)
            #expect(result.stdout == "answered\n")
            #expect(elapsed < 10, "the wait ran \(elapsed)s after Git had answered")
        }
    }

    /// A destination whose connection never gets past its first byte: the
    /// `ProxyCommand` is a `sleep`, so nothing leaves this machine. ssh's
    /// own `ConnectTimeout` gives up on it after eight seconds; a caller's
    /// shorter deadline has to win. `-F /dev/null` and the rest keep ssh away
    /// from the user's own configuration, keys and known hosts.
    private nonisolated static let silentHost = RemoteShellDestination(
        destination: "git-timeout.invalid",
        reachOptions: [
            "-F", "/dev/null", "-o", "IdentityFile=none", "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none", "-o", "UserKnownHostsFile=/dev/null",
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "ProxyCommand=/bin/sleep 30",
        ]
    )

    /// The remote branch dropped the caller's timeout on its way to ssh, so
    /// the Git panel's thirty-second snapshot budget held only for a local
    /// repository; and the rebase/merge markers were asked with no deadline
    /// at all.
    @Test nonisolated func aRemoteGitIsHeldToItsCallersDeadline() async {
        let directory = GitDirectory("/srv/repository", on: Self.silentHost)

        let (result, elapsed) = await Self.timed {
            GitCommand.runData(["status"], in: directory, timeout: 1)
        }
        #expect(result.status == GitCommand.timedOutStatus)
        #expect(elapsed < 6, "the remote Git ran \(elapsed)s on a one-second deadline")

        let (names, markersElapsed) = await Self.timed {
            GitCommand.existingNames(["MERGE_HEAD"], in: directory, timeout: 1)
        }
        #expect(names.isEmpty)
        #expect(markersElapsed < 6, "the remote markers took \(markersElapsed)s on a one-second deadline")
    }

    /// `work`'s answer and how long it took, run on a thread of its own:
    /// these tests block for seconds on purpose, and doing that on a thread
    /// of the shared pool slowed every suite running beside them.
    private nonisolated static func timed<Value: Sendable>(
        _ work: @escaping @Sendable () -> Value
    ) async -> (Value, TimeInterval) {
        await withCheckedContinuation { continuation in
            Thread {
                let started = Date()
                let value = work()
                continuation.resume(returning: (value, Date().timeIntervalSince(started)))
            }.start()
        }
    }

    #if os(Linux)
    // Linux only: Foundation there starts Git as the leader of a process
    // group of its own, which is what lets a timeout end Git's helpers with
    // it. On Darwin Git shares the app's group and only Git is signalled
    // (see `GitCommand.signal`), and whether a helper is gone is read from
    // `/proc`.

    /// A timeout killed Git alone. Git takes its own children with it, but
    /// not theirs: a `sleep` the alias's shell started — holding both pipes
    /// — lived on for its whole thirty seconds. The timeout now ends Git's
    /// process group.
    @Test nonisolated func aTimeoutEndsTheHelperHoldingThePipes() async throws {
        let root = try hangingRepository()
        let pidFile = root.appendingPathComponent("helper.pid").path
        let alias = "alias.hold=!/bin/sleep 30 & echo $! > '\(pidFile)'; wait"

        let (result, elapsed) = await Self.timed {
            GitCommand.run(["-c", alias, "hold"], in: GitDirectory(root.path), timeout: 1)
        }
        #expect(result.status == GitCommand.timedOutStatus)
        #expect(elapsed < 10, "the wait ran \(elapsed)s, past the deadline")
        let helper = try #require(Self.pid(in: pidFile))
        #expect(await Self.ends(helper), "the helper outlived the timeout")
    }

    /// Helpers that keep writing — four `yes`, started by the alias's shell
    /// — kept the pipe readers' `poll` ready, so they never stopped and the
    /// call never returned. The timeout ends the helpers with Git, and
    /// readers that are told to stop do. `maxBytes` keeps what this holds
    /// to a page should the readers ever not stop again.
    @Test nonisolated func aTimeoutEndsHelpersThatKeepWriting() async throws {
        let root = try hangingRepository()
        let pidFile = root.appendingPathComponent("flood.pid").path
        let alias = "alias.flood=!for i in 1 2 3 4; do /usr/bin/yes & echo $! >> '\(pidFile)'; done; wait"

        let (result, elapsed) = await Self.timed(within: 15, overrun: { Self.stop(pidFile) }) {
            GitCommand.runData(["-c", alias, "flood"], in: GitDirectory(root.path), maxBytes: 4096, timeout: 1)
        }
        #expect(result.status == GitCommand.timedOutStatus)
        #expect(elapsed < 10, "the wait ran \(elapsed)s, past the deadline")
        let helpers = Self.pids(in: pidFile)
        #expect(helpers.count == 4)
        for helper in helpers {
            #expect(await Self.ends(helper), "a writing helper outlived the timeout")
        }
    }

    /// A flood from a helper Git left running when it answered, in a
    /// session of its own so no group signal reaches it: the readers take at
    /// most ``GitCommand/afterExitBudget`` more than Git wrote, return after
    /// the grace period, and close the pipe — which ends a helper still
    /// writing into it. Without a `maxBytes`, all a helper wrote in the grace
    /// period was kept. The writer here is a paced one, 64 KiB every two
    /// milliseconds, so a run of this against readers that keep everything
    /// piles up megabytes rather than gigabytes.
    @Test nonisolated func aHelperLeftWritingAfterGitAnsweredIsCutOff() async throws {
        let root = try hangingRepository()
        let pidFile = root.appendingPathComponent("flood.pid").path
        let alias = "alias.answer=!echo answered; /usr/bin/setsid /bin/sh -c 'echo $$ > \"\(pidFile)\"; \(Self.pacedWriter)' &"

        let (result, elapsed) = await Self.timed(within: 15, overrun: { Self.stop(pidFile) }) {
            GitCommand.runData(["-c", alias, "answer"], in: GitDirectory(root.path))
        }
        #expect(result.status == 0)
        #expect(result.stdout.starts(with: Data("answered\n".utf8)))
        #expect(result.stdout.count < 2 * GitCommand.afterExitBudget, "kept \(result.stdout.count) bytes of a helper's flood")
        #expect(elapsed < 10, "the wait ran \(elapsed)s after Git had answered")
        let helper = try #require(Self.pid(in: pidFile))
        #expect(await Self.ends(helper), "the helper went on writing into a pipe nobody reads")
    }

    /// Writes for as long as its stdout takes it, and stops at the first
    /// write that fails — a loop that outlived its pipe would otherwise go
    /// on starting `head` for good.
    private nonisolated static let pacedWriter = "while head -c 65536 /dev/zero; do sleep 0.002; done"

    private nonisolated static func pid(in file: String) -> pid_t? {
        pids(in: file).first
    }

    /// The PIDs an alias wrote, one a line.
    private nonisolated static func pids(in file: String) -> [pid_t] {
        ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 > 1 }
    }

    /// Whether `pid` is gone, or only a zombie waiting to be reaped, within
    /// a few seconds. A helper still there afterwards is one these tests
    /// started, so it is stopped by its PID rather than left running.
    private nonisolated static func ends(_ pid: pid_t) async -> Bool {
        for _ in 0..<50 {
            guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
                  let state = stat.split(separator: ")").last?.split(separator: " ").first,
                  state != "Z" else { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        kill(pid, SIGKILL)
        return false
    }

    /// Stops the helper whose PID the alias wrote, when a call overran: the
    /// pipes' EOF then lets a call that never stopped reading return, so
    /// the test fails rather than hangs.
    private nonisolated static func stop(_ pidFile: String) {
        for helper in pids(in: pidFile) { kill(helper, SIGKILL) }
    }

    /// ``timed(_:)`` with a deadline: past `seconds`, `overrun` runs.
    private nonisolated static func timed<Value: Sendable>(
        within seconds: TimeInterval, overrun: @escaping @Sendable () -> Void,
        _ work: @escaping @Sendable () -> Value
    ) async -> (Value, TimeInterval) {
        let finished = DispatchSemaphore(value: 0)
        Thread {
            if finished.wait(timeout: .now() + seconds) == .timedOut { overrun() }
        }.start()
        let result = await timed(work)
        finished.signal()
        return result
    }
    #endif

    /// Without a timeout the behaviour is what it always was — callers that
    /// have their own deadline, or run commands that cannot hang, opt out.
    @Test func omittingTheTimeoutStillWaits() throws {
        let root = try hangingRepository()
        defer { ScratchCleanup.remove(root) }

        let result = GitCommand.run(["rev-parse", "--is-inside-work-tree"], in: GitDirectory(root.path))

        #expect(result.status == 0)
        #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true")
    }
}
