//
//  ProcessSignals.swift
//  TerminalLinux
//
//  Ported from terminal/SessionInfoModel.swift (`kill(_:force:)`) at
//  c8401e4, with the checks macOS leaves to the user's eye.
//

import Foundation
import Glibc
import HeldProcesses
import TerminalCore

/// Why a signal was not sent.
nonisolated enum SignalRefusal: Error, Equatable {
    /// PID 1 or below — a process group, every process, init — or the pane's
    /// own shell, which the panel never ends (macOS lists only the shell's
    /// descendants, so it never offers to).
    case notOffered
    /// The process the row showed has exited, or its PID now belongs to
    /// another process.
    case gone
    /// Not the user's own in every user ID: another user's, or set-user-ID.
    case notOwned
    /// The kernel refused `step`, with this `errno` — anything but "no such
    /// process", which is `gone`: a kernel without pidfds (`ENOSYS`), a
    /// process out of descriptors (`EMFILE`), a sandbox's filter (`EPERM`).
    /// The process may well be running; the panel says what failed rather
    /// than that it exited.
    case failed(SignalStep, Int32)
}

/// Where a signal failed.
nonisolated enum SignalStep: Equatable, Sendable {
    /// `pidfd_open`: holding the process.
    case hold
    /// The signal 0 through the pidfd that proves it still runs.
    case probe
    /// The signal itself.
    case send
}

/// Sends Terminate or Force Kill to one process the panel listed, and only to
/// that process.
///
/// macOS calls `kill(pid, …)` with the PID the row showed. Here the row's PID
/// may have been reused since the poll that showed it, so the process is
/// first held by a pidfd, which refers to one process and never to whatever
/// takes its PID later; then its `stat` is read again and must still show
/// the row's start time and the user's IDs; then the pidfd is checked to be
/// alive, which proves the `stat` just read was of the process the pidfd
/// holds — a PID is not reused while its process, or its zombie, lives. Only
/// then does the signal go, through the pidfd.
///
/// What remains: start times count clock ticks (10 ms), so a process that
/// exited and whose PID was taken by a new process within the same tick as
/// its own start would pass the comparison. That needs the PID space to wrap
/// inside 10 ms; the pidfd still delivers only to the process it holds.
nonisolated struct ProcessSignaller: Sendable {
    var table: LinuxProcessTable
    var user: uid_t
    /// `pidfd_open(2)`, `pidfd_send_signal(2)` and `close(2)` — the calls
    /// `HeldProcess` makes, shared with the workspace's connections; a test
    /// may stand in for the kernel.
    var open: @Sendable (pid_t) -> Int32 = { HeldProcess.openDescriptor($0) }
    var send: @Sendable (_ pidfd: Int32, _ signal: Int32) -> Int32 = { HeldProcess.sendSignal($0, $1) }
    var close: @Sendable (Int32) -> Void = { _ = Glibc.close($0) }

    init(table: LinuxProcessTable = LinuxProcessTable(), user: uid_t = getuid()) {
        self.table = table
        self.user = user
    }

    /// Sends `signal` to `target` if it is still the process the row showed
    /// and the user's own. `shell` is the pane's shell, never signalled.
    func signal(_ target: ProcessIdentity, _ signal: Int32, sparing shell: pid_t) -> Result<Void, SignalRefusal> {
        guard target.pid > 1, target.pid != shell else { return .failure(.notOffered) }
        let pidfd = open(target.pid)
        guard pidfd >= 0 else { return .failure(Self.refusal(errno, at: .hold)) }
        defer { close(pidfd) }
        guard let status = table.status(of: target.pid), status.startTicks == target.startTicks,
              status.state != "Z", status.state != "X"
        else { return .failure(.gone) }
        guard status.isOwned(by: user) else { return .failure(.notOwned) }
        // Alive after the read: the read was of the process the pidfd holds.
        guard send(pidfd, 0) == 0 else { return .failure(Self.refusal(errno, at: .probe)) }
        guard send(pidfd, signal) == 0 else { return .failure(Self.refusal(errno, at: .send)) }
        return .success(())
    }

    /// `ESRCH` is the process gone; any other `errno` is a call that
    /// failed, kept — whether the process runs is not known.
    private static func refusal(_ error: Int32, at step: SignalStep) -> SignalRefusal {
        error == ESRCH ? .gone : .failed(step, error)
    }
}
