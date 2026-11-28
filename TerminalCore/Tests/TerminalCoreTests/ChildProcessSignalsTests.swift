//
//  ChildProcessSignalsTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore

#if os(Linux)
import Glibc

/// Programs started from a task or a dispatch queue used to inherit that
/// thread's mask — nearly every signal blocked — and the app's ignored
/// SIGPIPE. Each test starts its program from a thread that does block
/// SIGTERM and checks so first, so it can only pass when the launch itself
/// clears the state.
struct ChildProcessSignalsTests {
    /// Prints the program's own `SigBlk` and `SigIgn` lines. `exec` because
    /// dash clears its mask when it forks a command, which would report a
    /// clean state no matter what the shell was started with.
    private nonisolated static let statusCommand = ["-c", "exec grep -E '^Sig(Blk|Ign)' /proc/self/status"]

    /// The signals a program relies on, as `/proc`'s masks number them.
    private nonisolated static let expectedSignals = [SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM, SIGCHLD]

    /// cursor-Q 4: `RemoteFileService` ended ssh with a rule of its own that
    /// lacked `GitCommand`'s guards — PID 1 and the app's own group were
    /// fair game, and `kill(-1, …)` signals every process this user may.
    /// Both now go through one rule.
    @Test func aGroupIsSignalledOnlyWhenTheChildLeadsOneOfItsOwn() {
        let target = ChildProcessSignals.signalTarget
        #expect(target(4242, 4242, 100) == -4242, "a group the child leads")
        #expect(target(4242, 100, 100) == 4242, "the child alone, in another's group")
        #expect(target(100, 100, 100) == 100, "never the app's own group")
        #expect(target(1, 1, 100) == nil, "never init, or every process")
        #expect(target(0, 0, 100) == nil && target(-7, -7, 100) == nil)
    }

    @Test func aProgramStartedFromADetachedTaskHasNothingBlockedOrIgnored() async throws {
        let (threadBlocksTerm, output) = try await Task.detached {
            // The app ignores SIGPIPE; stand in for it, and put the test
            // process back as it was.
            var saved = sigaction()
            sigaction(SIGPIPE, nil, &saved)
            signal(SIGPIPE, SIG_IGN)
            defer { sigaction(SIGPIPE, &saved, nil) }
            return (Self.threadBlocks(SIGTERM), try Self.output(of: Self.shell(Self.statusCommand)))
        }.value
        try #require(threadBlocksTerm, "the test must start the program from a thread that blocks signals")

        let status = try #require(Self.signalMasks(output), "no status in \(output)")
        #expect(status.blocked == 0, "the program started with signals blocked: \(output)")
        for signal in Self.expectedSignals {
            #expect(status.ignored & Self.bit(signal) == 0, "the program started ignoring signal \(signal)")
        }
    }

    /// What ended the program, not how soon: a SIGTERM that did not reach
    /// it leaves the SIGKILL below to, and a loaded machine can take any
    /// short time to deliver either.
    @Test func terminateEndsAProgramStartedFromADetachedTask() async throws {
        let (threadBlocksTerm, reason, status) = try await Task.detached {
            let process = Self.shell(["-c", "exec sleep 30"])
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            try process.runWithDefaultSignals()
            process.terminate()
            if exited.wait(timeout: .now() + 10) == .timedOut {
                // Our own child, which SIGTERM did not reach.
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
            return (Self.threadBlocks(SIGTERM), process.terminationReason, process.terminationStatus)
        }.value
        try #require(threadBlocksTerm, "the test must start the program from a thread that blocks signals")

        #expect(reason == .uncaughtSignal)
        #expect(status == SIGTERM, "the program ended by signal \(status), not by terminate()'s SIGTERM")
    }

    /// The one place every ssh command starts, the remote file service's
    /// and the remote Git's alike.
    @Test func anSSHCommandStartsWithNothingBlocked() async throws {
        let (threadBlocksTerm, result) = await Task.detached {
            (Self.threadBlocks(SIGTERM), RemoteFileService.capture(Self.shell(Self.statusCommand), timeout: 10))
        }.value
        try #require(threadBlocksTerm, "the test must start the program from a thread that blocks signals")

        let output = String(decoding: result.stdout, as: UTF8.self)
        let status = try #require(Self.signalMasks(output), "no status in \(output) (\(result.stderr))")
        #expect(status.blocked == 0, "ssh would have started with signals blocked: \(output)")
    }

    /// `posix_spawn` through the helper: its attributes clear what the
    /// spawning thread blocks and put the signals programs rely on back at
    /// their default action, and keep the flags the caller set — here a
    /// session of its own. The dispositions are read back from the
    /// attributes rather than by making this process ignore SIGPIPE, which
    /// the tests beside this one, running at the same time, would see.
    @Test func aPosixSpawnStartsWithNothingBlocked() async throws {
        let (threadBlocksTerm, output, ownSession, flags, defaulted) = try await Task.detached {
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { throw CocoaError(.fileWriteUnknown) }
            var actions = posix_spawn_file_actions_t()
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
            var attributes = posix_spawnattr_t()
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            // POSIX_SPAWN_SETSID, a GNU flag Swift's Glibc does not show.
            posix_spawnattr_setflags(&attributes, Int16(0x80))
            let words = ["/bin/sh"] + Self.statusCommand + ["sh"]
            let command = words.map { strdup($0) } + [nil]
            defer { command.forEach { free($0) } }
            var pid: pid_t = 0
            let spawned = ChildProcessSignals.posixSpawn(
                &pid, "/bin/sh", fileActions: &actions, attributes: &attributes, arguments: command, environment: environ
            )
            close(fds[1])
            guard spawned == 0 else {
                close(fds[0])
                throw POSIXError(.ECHILD)
            }
            let output = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile()
            let session = getsid(pid)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            var flags: Int16 = 0
            posix_spawnattr_getflags(&attributes, &flags)
            var defaults = sigset_t()
            posix_spawnattr_getsigdefault(&attributes, &defaults)
            let defaulted = Self.expectedSignals.filter { sigismember(&defaults, $0) == 1 }
            return (Self.threadBlocks(SIGTERM), String(decoding: output, as: UTF8.self), session == pid, flags, defaulted)
        }.value
        try #require(threadBlocksTerm, "the test must spawn from a thread that blocks signals")

        let status = try #require(Self.signalMasks(output), "no status in \(output)")
        #expect(status.blocked == 0, "the program started with signals blocked: \(output)")
        #expect(flags & Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF) == Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        #expect(defaulted == Self.expectedSignals, "set back to their defaults: \(defaulted)")
        #expect(ownSession, "the caller's POSIX_SPAWN_SETSID was kept")
    }

    /// A shell alias that waits for a job of its own: Git gives up on it
    /// after a second and sends it SIGTERM, which Git passes to the shell it
    /// ran. With signals blocked neither one died, and the shell — its
    /// SIGCHLD blocked too — went on waiting for a job that had long ended,
    /// forever. Now Git and the shell end at the deadline and the job when
    /// it is done. The alias is the shell Git starts itself, not an
    /// `sh -c '…'` inside it: dash clears the mask of a command it forks, so
    /// a shell one level down would start clean whatever Git handed on.
    @Test nonisolated func aShellAliasLeavesNothingBehindWhenGitIsGivenUpOn() async throws {
        let root = try Self.repository()
        let record = root.appendingPathComponent("pids").path
        let alias = "alias.hold=!sleep 3 & echo $PPID $$ $! > \(record); wait"

        let (threadBlocksTerm, result, elapsed) = await Self.onThreadOfItsOwn {
            let started = Date()
            let result = GitCommand.run(["-c", alias, "hold"], in: GitDirectory(root.path), timeout: 1)
            return (Self.threadBlocks(SIGTERM), result, Date().timeIntervalSince(started))
        }
        try #require(threadBlocksTerm, "the test must start Git from a thread that blocks signals")
        #expect(result.status == GitCommand.timedOutStatus)
        #expect(elapsed < 5, "Git was given up on after \(elapsed)s on a one-second deadline")

        let recorded = try String(contentsOfFile: record, encoding: .utf8)
            .split(separator: " ").compactMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        try #require(recorded.count == 3, "the alias recorded \(recorded)")
        let left = await Self.stillRunning(recorded, after: 8)
        #expect(left.isEmpty, "processes the alias started outlived it: \(left)")
        // Only what this test started: Git and the shell name its record, and
        // the job ends by itself.
        for pid in left where Self.commandLine(pid).contains(record) { kill(pid, SIGKILL) }
    }

    // MARK: - Support

    private nonisolated static func shell(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        return process
    }

    private nonisolated static func output(of process: Process) throws -> String {
        let output = Pipe()
        process.standardOutput = output
        try process.runWithDefaultSignals()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static func threadBlocks(_ signal: Int32) -> Bool {
        var mask = sigset_t()
        pthread_sigmask(SIG_SETMASK, nil, &mask)
        return sigismember(&mask, signal) == 1
    }

    /// `/proc/<pid>/status` numbers signal N as bit N - 1.
    private nonisolated static func bit(_ signal: Int32) -> UInt64 { 1 << UInt64(signal - 1) }

    private nonisolated static func signalMasks(_ status: String) -> (blocked: UInt64, ignored: UInt64)? {
        func mask(_ name: String) -> UInt64? {
            status.split(separator: "\n").first { $0.hasPrefix(name + ":") }
                .flatMap { UInt64($0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces), radix: 16) }
        }
        guard let blocked = mask("SigBlk"), let ignored = mask("SigIgn") else { return nil }
        return (blocked, ignored)
    }

    /// A fresh repository, left behind in the temporary directory.
    private nonisolated static func repository() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("child-signals-\(UUID().uuidString)", isDirectory: true)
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

    /// Runs `work` on a thread started from this task's, so it blocks what
    /// the pool's threads block, without holding a pool thread for seconds.
    private nonisolated static func onThreadOfItsOwn<Value: Sendable>(
        _ work: @escaping @Sendable () -> Value
    ) async -> Value {
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: work()) }.start()
        }
    }

    /// Which of `pids` are still running — not gone and not a zombie —
    /// after waiting up to `seconds` for them to end.
    private nonisolated static func stillRunning(_ pids: [pid_t], after seconds: Double) async -> [pid_t] {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let running = pids.filter(isRunning)
            if running.isEmpty || Date() > deadline { return running }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private nonisolated static func isRunning(_ pid: pid_t) -> Bool {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return false }
        let state = stat[stat.index(after: close)...].trimmingCharacters(in: .whitespaces).first
        return state != "Z" && state != "X"
    }

    private nonisolated static func commandLine(_ pid: pid_t) -> String {
        let data = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline") ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
#endif

/// Finds the launches in TerminalCore's and the Linux app's sources, and in
/// their tests, that do not go through the helper. Deliberately simple: in a
/// file that makes a Foundation `Process`, any `.run()` or `.launch()` is
/// one; anywhere, a raw spawn that is not inside
/// `ChildProcessSignals.spawning` on its own line is one —
/// `ChildProcessSignals.posixSpawn` is the helper's own `posix_spawn`.
///
/// The tests count: a test started from a task or a queue hands its child
/// the same blocked mask, and a `sh -c '… & wait'` fixture or a git hook
/// then hangs or ignores `terminate()`.
nonisolated enum SourceLaunchScan {
    /// Files allowed to launch without the helper, and why: only the helper
    /// and this scan. Upstream's tests go through the helper too — on macOS
    /// it is the plain `run()` they were written with, and on Linux a Git or
    /// Python child started from a test's thread would otherwise keep its
    /// SIGTERM blocked and hang the suite that tried to end it.
    static let allowed: [String: String] = [
        "TerminalCore/Sources/TerminalCore/ChildProcessSignals.swift":
            "the helper itself: its `posix_spawn` sets the mask and dispositions in the spawn's attributes",
        "TerminalCore/Tests/TerminalCoreTests/ChildProcessSignalsTests.swift":
            "the scan's own examples of a plain launch, which it must find",
    ]

    /// Every tree scanned, from the repository's root.
    static let trees = ["TerminalCore/Sources", "TerminalLinux/Sources", "TerminalCore/Tests", "TerminalLinux/Tests"]

    private static let processLaunches = [".run()", ".launch()", "Process.run(", "Process.launchedProcess("]
    private static let rawSpawns = [
        "posix_spawn(", "posix_spawnp(", "g_spawn_", "fork()", "vfork()", "execv(", "execvp(", "popen(",
    ]

    static func violations() throws -> [String] {
        // …/TerminalCore/Tests/TerminalCoreTests/this file.
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        for tree in trees {
            let root = repository.appendingPathComponent(tree)
            guard let files = FileManager.default.enumerator(atPath: root.path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
            }
            for case let file as String in files where file.hasSuffix(".swift") {
                let relative = "\(tree)/\(file)"
                guard allowed[relative] == nil,
                      let text = try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
                else { continue }
                found += violations(in: text).map { "\(relative):\($0)" }
            }
        }
        return found
    }

    /// The 1-based numbers of the lines in `text` that launch without the
    /// helper.
    static func violations(in text: String) -> [Int] {
        // `Process()` itself, not a call such as `replaceProcess()`.
        let makesProcess = text.range(of: #"(?<![\w.])Process\(\)"#, options: .regularExpression) != nil
        var lines: [Int] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("//") || code.hasPrefix("*") { continue }
            let launches = makesProcess && processLaunches.contains { code.contains($0) }
            let spawns = rawSpawns.contains { code.contains($0) } && !code.contains("ChildProcessSignals.spawning")
            if launches || spawns { lines.append(index + 1) }
        }
        return lines
    }
}

struct SourceLaunchScanTests {
    /// A new launch has to go through ``Process/runWithDefaultSignals()``,
    /// or ``ChildProcessSignals/spawning(_:)`` for one that is not a
    /// `Process`, or `ChildProcessSignals.posixSpawn` for a `posix_spawn`.
    /// Read from the source — the app's and the tests' — since the tests
    /// cannot reach every launch the Linux app makes, and the one forgotten
    /// is the one that regresses.
    @Test func everyLaunchInTheSourcesAndTestsGoesThroughTheHelper() throws {
        let violations = try SourceLaunchScan.violations()
        #expect(violations.isEmpty, "launches that skip the signal reset:\n\(violations.joined(separator: "\n"))")
    }

    /// The scan has to see a plain launch, or the test above proves nothing.
    @Test func aPlainLaunchIsFoundAndARoutedOneIsNot() {
        let plain = """
            let process = Process()
            try process.run()
            """
        let routed = """
            let process = Process()
            try process.runWithDefaultSignals()
            // try process.run() in a comment
            ChildProcessSignals.spawning { g_spawn_async(nil, argv, nil, flags, nil, nil, nil, &error) }
            """
        #expect(SourceLaunchScan.violations(in: plain) == [2])
        #expect(SourceLaunchScan.violations(in: "replaceProcess()\nstatus = app.run()").isEmpty)
        #expect(SourceLaunchScan.violations(in: routed).isEmpty)
        #expect(SourceLaunchScan.violations(in: "g_spawn_async(nil, argv, nil, flags, nil, nil, nil, &error)") == [1])
        #expect(SourceLaunchScan.violations(in: "let stream = popen(command, \"r\")") == [1])
        #expect(SourceLaunchScan.violations(in: "posix_spawn(&pid, \"/bin/sh\", &actions, &attributes, argv, envp)") == [1])
        #expect(SourceLaunchScan.violations(in: "ChildProcessSignals.posixSpawn(&pid, \"/bin/sh\", arguments: argv, environment: envp)").isEmpty)
    }

    /// The tests are in the scan, and the scan reaches all four trees.
    @Test func theScanCoversTheTestsToo() {
        for tree in ["TerminalCore/Sources", "TerminalLinux/Sources", "TerminalCore/Tests", "TerminalLinux/Tests"] {
            #expect(SourceLaunchScan.trees.contains(tree))
        }
    }

    /// Nothing is let off but the helper and this scan's examples; a test
    /// that launches is routed, upstream's included, not allow-listed.
    @Test func onlyTheHelperAndTheScanAreAllowed() {
        #expect(Set(SourceLaunchScan.allowed.keys) == [
            "TerminalCore/Sources/TerminalCore/ChildProcessSignals.swift",
            "TerminalCore/Tests/TerminalCoreTests/ChildProcessSignalsTests.swift",
        ])
    }
}
