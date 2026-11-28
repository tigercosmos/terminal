//
//  TerminalJobTeardownTests.swift
//  TerminalLinux
//

import AlacrittyHost
import Foundation
import SurfaceKeys
import TerminalCore
import TestScratch
import Testing

@testable import TerminalPane

/// Reading `/proc` for the processes a closing pane's kill must reach, and
/// which key releases the input method sees.
struct TerminalJobTeardownTests {
    // MARK: - /proc/<pid>/stat

    @Test func statGivesTheGroupAndSession() {
        #expect(ProcessStat.parse("4242 (sleep) S 4200 4210 4100 34816 4210 4194304 95 0")
            == ProcessStat(group: 4210, session: 4100))
    }

    /// `comm` is whatever the process called itself, so the fields after it
    /// are found from its last parenthesis, not its first space.
    @Test func aNameWithSpacesAndParenthesesDoesNotShiftTheFields() {
        #expect(ProcessStat.parse("77 (a b) (c) d)) S 1 9 8 0 -1 0")
            == ProcessStat(group: 9, session: 8))
        #expect(ProcessStat.parse("77 () ) R 1 12 13 0") == ProcessStat(group: 12, session: 13))
    }

    @Test func aTruncatedOrGarbledLineIsNothing() {
        #expect(ProcessStat.parse("") == nil)
        #expect(ProcessStat.parse("77 (sleep S 1 9 8") == nil)
        #expect(ProcessStat.parse("77 (sleep) S 1 9") == nil)
        #expect(ProcessStat.parse("77 (sleep) S 1 x 8") == nil)
    }

    /// A pretend `/proc`: the members are the processes in one of the groups
    /// and in the pane's session, whatever else shares a number with them.
    @Test func membersAreTheGroupsWithinTheSession() throws {
        // Left behind, never removed as a tree: a dozen small files, in
        // `proc` beside a scratch directory's marker.
        let proc = ScratchDirectory.make(prefix: "proc").path + "/proc"
        let stats = [
            // The shell, leading its session and its group.
            "100": "100 (bash) S 99 100 100 34816 300 0",
            // The foreground job's leader is gone; what is left of its group.
            "301": "301 (sh -c (trap)) S 100 300 100 34816 300 0",
            "302": "302 (sleep) S 301 300 100 34816 300 0",
            // A background job: its own group, same session.
            "400": "400 (nohup sleep) S 100 400 100 34816 300 0",
            // Group 300 in another session: a reused id somewhere else.
            "500": "500 (other) S 1 300 450 0 -1 0",
            // Unreadable, and not a process at all.
            "600": "garbage",
            "self": "100 (bash) S 99 100 100 34816 300 0",
        ]
        for (entry, line) in stats {
            try FileManager.default.createDirectory(atPath: "\(proc)/\(entry)", withIntermediateDirectories: true)
            try line.write(toFile: "\(proc)/\(entry)/stat", atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(atPath: "\(proc)/700", withIntermediateDirectories: true)

        let members = ProcessStat.members(ofGroups: [100, 300], inSessions: [100], proc: proc)
        #expect(members.keys.sorted() == [100, 301, 302])
        #expect(members[301] == ProcessStat(group: 300, session: 100))
        #expect(ProcessStat.read(pid: 302, proc: proc) == ProcessStat(group: 300, session: 100))
        #expect(ProcessStat.members(ofGroups: [300], inSessions: [], proc: proc).isEmpty)
    }

    @Test func thisProcessReadsItsOwnStat() {
        #expect(ProcessStat.read(pid: getpid()) == ProcessStat(group: getpgrp(), session: getsid(0)))
    }

    // MARK: - Hanging up

    /// The pids a closing pane hangs up are read from its PTY, and one read
    /// as its shell exits can name another pane's job: the bridge had closed
    /// the PTY and the other pane's had taken its descriptor's number. Neither
    /// the SIGHUP nor the late SIGKILL may reach a job in another session.
    @Test func aJobInAnotherSessionIsLeftAlone() async throws {
        let job = try Self.startJobThatIgnoresHangUpInItsOwnSession()
        defer { _ = kill(job, SIGKILL) }

        TerminalJobTeardown.hangUp([job], inSession: getsid(0))
        try await Task.sleep(for: .milliseconds(500))
        #expect(Self.isRunning(job))
    }

    /// The same job, in the session the teardown is for, is killed once the
    /// grace period is over, as it ignores the SIGHUP.
    @Test func aJobInThePanesSessionIsKilled() async throws {
        let job = try Self.startJobThatIgnoresHangUpInItsOwnSession()
        defer { _ = kill(job, SIGKILL) }

        TerminalJobTeardown.hangUp([job], inSession: job)
        #expect(await poll(timeout: 3) { !Self.isRunning(job) })
    }

    /// The group ids signalled by number, as `(group, signal)`, each still
    /// sent: the job tests' processes are real and must end.
    private final class GroupSignals: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [(group: Int32, signal: Int32)] = []
        /// Run after the signal to a group, in its place in the teardown.
        private var after: [Int32: @Sendable () -> Void] = [:]
        func record(_ group: Int32, _ signal: Int32) {
            let after = lock.withLock {
                sent.append((group, signal))
                return self.after[group]
            }
            _ = kill(-group, signal)
            after?()
        }
        func whenSignalled(_ group: Int32, _ body: @escaping @Sendable () -> Void) {
            lock.withLock { after[group] = body }
        }
        func signals(to group: Int32) -> [Int32] { lock.withLock { sent.filter { $0.group == group }.map(\.signal) } }
    }
    private static let groupSignals: GroupSignals = {
        let log = GroupSignals()
        TerminalJobTeardown.signalGroup = { log.record($0, $1) }
        return log
    }()

    /// A job's group, its leader still there: hung up and killed by the
    /// group's id, which the leader's presence keeps its own.
    @Test func aGroupIsSignalledByItsIdWhileItsLeaderIsThere() async throws {
        let log = Self.groupSignals
        let job = try Self.startJobThatIgnoresHangUpInItsOwnSession()
        defer { _ = kill(job, SIGKILL) }

        TerminalJobTeardown.hangUp([job], inSession: job)
        #expect(await poll(timeout: 3) { !Self.isRunning(job) })
        #expect(log.signals(to: job) == [SIGHUP, SIGKILL])
    }

    /// What `/proc` shows of a process at one moment, from the signal's place
    /// in the teardown.
    private nonisolated final class Observed: @unchecked Sendable {
        var state: Substring?
    }

    /// A pane's shell, the bridge's child, hung up by its group's id. It
    /// dies of the SIGHUP at once, and the bridge reaps a shell the moment
    /// it hears of its exit — but not while the teardown's check and signal
    /// are under way: half a second after the signal it is still a zombie,
    /// its pid and so its group's id still its own. Reaped once that is
    /// over. Without the reaps held it was gone by then, and the id the
    /// signal named was free for the kernel to hand out again.
    @Test func thePanesShellIsNotReapedBetweenTheCheckAndTheGroupSignal() async throws {
        let log = Self.groupSignals
        let session = try AlacrittySession(
            launch: AlacrittyLaunch(program: "/bin/sh", arguments: ["-c", "exec sleep 600"], workingDirectory: "/tmp"),
            grid: AlacrittyGridSize(columns: 80, rows: 24),
            cell: AlacrittyCellSize(width: 8, height: 16)
        )
        // Closing hangs the shell up should the test stop short; never a kill
        // by its number, which is free once the shell is reaped.
        defer { session.close() }
        let shell = try #require(session.childPID)
        #expect(await poll(timeout: 3) {
            (try? String(contentsOfFile: "/proc/\(shell)/comm", encoding: .utf8)) == "sleep\n"
                && ProcessStat.read(pid: shell) == ProcessStat(group: shell, session: shell)
        })
        let observed = Observed()
        log.whenSignalled(shell) {
            Thread.sleep(forTimeInterval: 0.5)
            observed.state = Self.state(of: shell)
        }

        TerminalJobTeardown.hangUp([shell], inSession: shell)
        #expect(log.signals(to: shell).first == SIGHUP)
        #expect(observed.state == "Z", "the shell, half a second after its group's signal: \(observed.state ?? "reaped")")
        #expect(await poll(timeout: 3) { Self.state(of: shell) == nil }, "reaped once the signal had gone")
    }

    /// The state letter `/proc/<pid>/stat` gives; nil once reaped.
    private nonisolated static func state(of pid: Int32) -> Substring? {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")")
        else { return nil }
        return stat[stat.index(after: close)...].split(separator: " ").first
    }

    /// A group whose leader is gone keeps its id only while something is in
    /// it, and the id is a number the kernel may hand out again: nothing is
    /// sent to it by number. Its members, held since the close, are hung up
    /// and killed one by one through their pidfds.
    @Test func aGroupWhoseLeaderIsGoneIsNeverSignalledByNumber() async throws {
        let log = Self.groupSignals
        let (leader, member) = try Self.startGroupWhoseLeaderHasExited()
        defer { _ = kill(member, SIGKILL) }

        TerminalJobTeardown.hangUp([leader], inSession: leader)
        #expect(await poll(timeout: 3) { !Self.isRunning(member) }, "the member held since the close was killed")
        #expect(log.signals(to: leader).isEmpty, "group \(leader) was signalled by its id: \(log.signals(to: leader))")
    }

    /// A `sleep 600` that ignores SIGHUP, in the session and group of a
    /// shell that started it and exited: the group's leader gone and
    /// reaped, its id the member's group. The shell's and the sleep's pids.
    private static func startGroupWhoseLeaderHasExited() throws -> (leader: Int32, member: Int32) {
        let command = "setsid sh -c 'trap \"\" HUP; sleep 600 </dev/null >/dev/null 2>&1 & echo $$ $!' </dev/null"
        let stream = try #require(ChildProcessSignals.spawning { popen(command, "r") })
        var line = [CChar](repeating: 0, count: 64)
        let read = fgets(&line, Int32(line.count), stream) != nil
        pclose(stream)
        let printed = read ? String(decoding: line.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) : ""
        let pids = printed.split(separator: " ").compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        try #require(pids.count == 2, "printed \(printed)")
        let (leader, member) = (pids[0], pids[1])
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let name = try? String(contentsOfFile: "/proc/\(member)/comm", encoding: .utf8)
            let gone = !FileManager.default.fileExists(atPath: "/proc/\(leader)")
            if gone, name == "sleep\n", ProcessStat.read(pid: member) == ProcessStat(group: leader, session: leader) {
                return (leader, member)
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        _ = kill(member, SIGKILL)
        throw CocoaError(.executableLoad)
    }

    /// The pid of `sleep 600` started by `setsid` with SIGHUP ignored, which
    /// leads a session and a group of its own, once it is running.
    private static func startJobThatIgnoresHangUpInItsOwnSession() throws -> Int32 {
        // `popen` rather than `Process`, whose `waitUntilExit` never saw the
        // shell exit from inside an async test. A background job of a shell
        // without job control leads no group, so `setsid` needs no fork and
        // the pid `$!` gives stays the job's.
        let command = "setsid sh -c 'trap \"\" HUP; exec sleep 600' </dev/null >/dev/null 2>&1 & echo $!"
        let stream = try #require(ChildProcessSignals.spawning { popen(command, "r") })
        var line = [CChar](repeating: 0, count: 64)
        let read = fgets(&line, Int32(line.count), stream) != nil
        pclose(stream)
        let printed = read ? String(decoding: line.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) : ""
        let job = try #require(Int32(printed.trimmingCharacters(in: .whitespacesAndNewlines)))
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let name = try? String(contentsOfFile: "/proc/\(job)/comm", encoding: .utf8)
            if name == "sleep\n", ProcessStat.read(pid: job) == ProcessStat(group: job, session: job) {
                return job
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        _ = kill(job, SIGKILL)
        throw CocoaError(.executableLoad)
    }

    /// There and not a zombie: an orphan's reaper may take its time.
    private static func isRunning(_ pid: Int32) -> Bool {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")")
        else { return false }
        let state = stat[stat.index(after: close)...].split(separator: " ").first
        return state != "Z" && state != "X"
    }

    // MARK: - Key releases

    /// A Super or Hyper combination's release stays away from the input
    /// method as its press does, except while a composition is open.
    @Test func desktopCombinationsAreTheDesktopsPressAndRelease() {
        let superA = GDKKeyTranslation.modifiers(state: GDKKeyTranslation.ModifierBit.superKey)
        let hyper = GDKKeyTranslation.modifiers(state: GDKKeyTranslation.ModifierBit.hyper)
        let shift = GDKKeyTranslation.modifiers(state: GDKKeyTranslation.ModifierBit.shift)
        #expect(TerminalPane.belongsToDesktop(superA, isComposing: false))
        #expect(TerminalPane.belongsToDesktop(hyper, isComposing: false))
        #expect(!TerminalPane.belongsToDesktop(superA, isComposing: true))
        #expect(!TerminalPane.belongsToDesktop(shift, isComposing: false))
    }
}
