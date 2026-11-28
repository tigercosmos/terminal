//
//  TerminalJobTeardown.swift
//  TerminalLinux
//

import CGtk
import CTerminalAlacritty
import Foundation
import Glibc
import Synchronization

/// Ends a closing pane's job the way the macOS `TerminalSession` teardown
/// does: SIGHUP to the shell and to the foreground job — each to its process
/// group, then to the process itself — and SIGKILL to whatever of them is
/// still there 120 ms later.
///
/// The bridge hangs the shell up when it closes the PTY, but a program that
/// ignores SIGHUP (`trap '' HUP`, and everything started under it, since an
/// ignored signal stays ignored across `exec`) would outlive the pane, and
/// the bridge's thread would wait on the shell for ever. Background jobs lead
/// process groups of their own and are left alone, as on macOS: an
/// interactive shell hangs up its own jobs when it is hung up, and a `nohup`
/// job is meant to survive.
///
/// The late SIGKILL goes through pidfds taken at close, so it can only reach
/// the processes it was meant for, never one that has since been given a pid
/// of theirs. macOS signals each group by its id, unconditionally; here a
/// group is signalled by its id — the SIGHUP and the SIGKILL alike — only
/// once its leader's pidfd has just shown the leader still there, alive or a
/// zombie, which is what keeps the id from having been reused: a process's
/// pid, and so the group id it gave its group, is not handed out again while
/// the process is there. The check and the signal run with the bridge's
/// reaps held, so the shell cannot be reaped between them
/// (`PidfdTarget.signalGroupWhileThere`). A group can outlive its leader — `true | sh -c 'trap
/// "" HUP; exec sleep 600'` once `true` is reaped — and its id is then only a
/// number, so every process in the groups at close is held by a pidfd of its
/// own as well, and a group whose leader is gone gets its signals through
/// those, one process at a time. What such a group starts after the close is
/// not held and is not signalled; macOS's group kill would reach it. It runs
/// on a global queue, needing neither the pane nor its window, and never
/// blocks the main loop.
///
/// Unlike macOS, nothing is signalled, at close or later, unless it is in the
/// session the pane's shell leads: a pid read from a PTY as its shell exits
/// can already name another pane's job.
nonisolated enum TerminalJobTeardown {
    static let gracePeriod = DispatchTimeInterval.milliseconds(120)

    /// Kills scheduled and not yet sent, oldest first, for
    /// `finishPendingKills`.
    private static let scheduled = Mutex<[KillBatch]>([])
    /// Entered for each batch, left once its kills have been sent, by
    /// whichever of the timer and `finishPendingKills` got to it.
    private static let sending = DispatchGroup()
    /// `kill(-group, signal)`; a test may stand in for it to see which group
    /// ids are signalled by number.
    nonisolated(unsafe) static var signalGroup: @Sendable (_ group: Int32, _ signal: Int32) -> Void = {
        _ = kill(-$0, $1)
    }

    /// Runs `body` while the bridge reaps none of its shells — a check and a
    /// signal, no more: a pane's PTY thread waits meanwhile to reap.
    static func withReapsHeld(_ body: () -> Void) {
        terminal_alacritty_hold_reaps()
        defer { terminal_alacritty_release_reaps() }
        body()
    }

    /// Hangs up `pids` — each a process group leader's id, or an id the
    /// group still carries — now, and kills what is left of their groups
    /// after the grace period. Pids at or below 1 are skipped, and so is
    /// everything outside `session`, the session the pane's shell leads.
    ///
    /// The pids are read from the pane's PTY a moment before, but a pid is
    /// only a number: one read as the shell exits can name another pane's
    /// job, so nothing is signalled that is not in the pane's own session.
    /// Ids can be reused, but a group's not while anything is in it and a
    /// session's not while anything is in that session, and a group never
    /// spans two sessions: a group with a process in `session` is the pane's.
    static func hangUp(_ pids: [Int32], inSession session: Int32) {
        let pids = Set(pids.filter { $0 > 1 })
        guard session > 1, !pids.isEmpty else { return }
        // Taken before anything is signalled, while every pid is still the
        // process it was read from.
        let leaders = Dictionary(uniqueKeysWithValues: pids.compactMap { pid in
            PidfdTarget(leader: pid, inSession: session).map { (pid, $0) }
        })
        var targets = Array(leaders.values)
        let members = ProcessStat.members(ofGroups: pids, inSessions: [session])
        let groups = Set(members.values.map(\.group))
        var held: [PidfdTarget] = []
        for pid in members.keys where !pids.contains(pid) {
            if let member = PidfdTarget(member: pid, ofGroups: pids, inSessions: [session]) {
                held.append(member)
            }
        }
        targets += held
        for pid in pids {
            // Interactive shells and their foreground jobs lead distinct
            // process groups. The group, then the leader as a fallback for an
            // unusual launch configuration — macOS's `signalTerminalJob`. The
            // pids were read a moment ago, as macOS reads them. The group by
            // its id only while its leader is there to pin the id; without
            // one, each member held.
            if let leader = leaders[pid] {
                if groups.contains(pid) { leader.signalGroupWhileThere(SIGHUP) }
                leader.signal(SIGHUP)
            } else {
                for member in held where member.group == pid { member.signal(SIGHUP) }
            }
        }
        guard !targets.isEmpty else { return }
        let batch = KillBatch(targets: targets, deadline: .now() + gracePeriod)
        scheduled.withLock { $0.append(batch) }
        sending.enter()
        DispatchQueue.global().asyncAfter(deadline: batch.deadline) { send(batch) }
    }

    /// Sends every kill already scheduled, each at its own deadline, and
    /// returns once all of them have gone — at once when none is pending.
    /// For a process about to exit, which would otherwise take the kills,
    /// and the timers they wait on, with it. Sends them itself rather than
    /// waiting for the global queue, which a busy process may not get to in
    /// time; blocks for at most the grace period, plus a bounded wait for a
    /// batch the queue is sending at that moment.
    static func finishPendingKills() {
        for batch in scheduled.withLock({ $0 }) {
            let now = DispatchTime.now().uptimeNanoseconds
            let deadline = batch.deadline.uptimeNanoseconds
            if deadline > now { Thread.sleep(forTimeInterval: Double(deadline - now) / 1e9) }
            send(batch)
        }
        // A few syscalls; the bound only limits a stuck queue.
        _ = sending.wait(timeout: .now() + .seconds(1))
    }

    /// Sends `batch`'s kills unless something already took it.
    private static func send(_ batch: KillBatch) {
        let isMine = scheduled.withLock { batches in
            guard let index = batches.firstIndex(where: { $0 === batch }) else { return false }
            batches.remove(at: index)
            return true
        }
        guard isMine else { return }
        batch.targets.forEach { $0.forceStop() }
        sending.leave()
    }
}

/// The kills one close owes, and when.
private nonisolated final class KillBatch: Sendable {
    let targets: [PidfdTarget]
    let deadline: DispatchTime

    init(targets: [PidfdTarget], deadline: DispatchTime) {
        self.targets = targets
        self.deadline = deadline
    }
}

/// One process held by a pidfd.
private nonisolated final class PidfdTarget: Sendable {
    private let pid: Int32
    private let pidfd: Int32
    /// Whether the kill goes to the process's group as well.
    private let killsGroup: Bool
    /// The group it was in when the scan saw it; for a leader, its own pid.
    let group: Int32

    /// A group's leader, whose group is killed with it. Nil when the process
    /// is already gone or is not in `session` — checked once the pidfd holds
    /// it, as for a member.
    convenience init?(leader pid: Int32, inSession session: Int32) {
        self.init(pid: pid, group: pid, killsGroup: true)
        guard ProcessStat.read(pid: pid)?.session == session, isAlive else { return nil }
    }

    /// A process found in `groups` in the scan of `/proc`. Nil when it is
    /// already gone, or is not the process the scan saw: the pid is checked
    /// again once the pidfd holds it, and still alive after that check means
    /// the check read the process the pidfd holds.
    convenience init?(member pid: Int32, ofGroups groups: Set<Int32>, inSessions sessions: Set<Int32>) {
        guard let stat = ProcessStat.read(pid: pid) else { return nil }
        self.init(pid: pid, group: stat.group, killsGroup: false)
        guard let held = ProcessStat.read(pid: pid), held == stat, groups.contains(stat.group),
              sessions.contains(stat.session), isAlive
        else { return nil }
    }

    private init?(pid: Int32, group: Int32, killsGroup: Bool) {
        let pidfd = terminal_pidfd_open(pid)
        guard pidfd >= 0 else { return nil }
        self.pid = pid
        self.pidfd = pidfd
        self.group = group
        self.killsGroup = killsGroup
    }

    deinit {
        close(pidfd)
    }

    /// Still there to signal — a zombie included, whose pid is still its own.
    private var isAlive: Bool { terminal_pidfd_send_signal(pidfd, 0) == 0 }

    /// `signal` to the process alone, if it is still the one held.
    func signal(_ signal: Int32) {
        _ = terminal_pidfd_send_signal(pidfd, signal)
    }

    /// `signal` to the group this process leads, by its id, if the pidfd
    /// shows the leader still there — alive or a zombie, either of which
    /// keeps the id from being anyone else's: the kernel hands out no pid,
    /// and so no new group id, that an unreaped process still has. A leader
    /// gone leaves the id free to be handed out again, so nothing is sent by
    /// number then.
    ///
    /// The check and the `kill` are two calls, and a reap between them would
    /// free the id under the signal. So both run with the bridge's reaps held
    /// (`terminal_alacritty_hold_reaps`), and the pane's shell — the bridge's
    /// child — is still unreaped at the `kill` if the check saw it. A
    /// foreground job is the shell's child, reaped by the shell, which no
    /// lock here holds: for it the gap stays the two calls, and a reap in it
    /// frees the id only for a pid the kernel hands out after cycling through
    /// every other one.
    func signalGroupWhileThere(_ signal: Int32) {
        guard killsGroup else { return }
        TerminalJobTeardown.withReapsHeld {
            guard isAlive else { return }
            TerminalJobTeardown.signalGroup(pid, signal)
        }
    }

    /// SIGKILL to the process, and to its group for a leader, if the process
    /// is still there.
    func forceStop() {
        guard isAlive else { return }
        signalGroupWhileThere(SIGKILL)
        _ = terminal_pidfd_send_signal(pidfd, SIGKILL)
    }
}

/// The two fields of `/proc/<pid>/stat` the teardown needs.
nonisolated struct ProcessStat: Equatable {
    var group: Int32
    var session: Int32

    /// From one `stat` line: `pid (comm) state ppid pgrp session …`. `comm`
    /// is whatever name the process gave itself, spaces and parentheses
    /// included, so the fields are counted from its last `)`.
    static func parse(_ line: Substring) -> ProcessStat? {
        guard let close = line.lastIndex(of: ")") else { return nil }
        let fields = line[line.index(after: close)...].split(separator: " ", maxSplits: 4)
        guard fields.count >= 4, let group = Int32(fields[2]), let session = Int32(fields[3]) else { return nil }
        return ProcessStat(group: group, session: session)
    }

    static func read(pid: Int32, proc: String = "/proc") -> ProcessStat? {
        // procfs reports a size of 0, so this reads to the end rather than
        // trusting `stat`. A line is a few hundred bytes.
        let descriptor = open("\(proc)/\(pid)/stat", O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 1024)
        while bytes.count < 16384 {
            let count = chunk.withUnsafeMutableBytes { Glibc.read(descriptor, $0.baseAddress, $0.count) }
            guard count > 0 else { break }
            bytes += chunk[..<count]
        }
        return parse(Substring(decoding: bytes, as: UTF8.self))
    }

    /// Every process in one of `groups` and one of `sessions`, from `proc`,
    /// with what its `stat` said.
    static func members(
        ofGroups groups: Set<Int32>, inSessions sessions: Set<Int32>, proc: String = "/proc"
    ) -> [Int32: ProcessStat] {
        guard !groups.isEmpty, !sessions.isEmpty,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: proc)
        else { return [:] }
        var members: [Int32: ProcessStat] = [:]
        for entry in entries {
            guard let pid = Int32(entry), pid > 1, let stat = read(pid: pid, proc: proc),
                  groups.contains(stat.group), sessions.contains(stat.session)
            else { continue }
            members[pid] = stat
        }
        return members
    }
}
