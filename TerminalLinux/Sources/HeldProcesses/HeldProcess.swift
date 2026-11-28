//
//  HeldProcess.swift
//  TerminalLinux
//
//  New on Linux. macOS signals the PIDs it read with `kill(2)`; here every
//  signal to a process the app did not just start goes through a pidfd.
//

import CProcessHandle
import Glibc

/// One process, held by a pidfd: a descriptor that refers to the process a
/// PID named when it was taken and never to whatever is given that PID
/// later. Every signal goes through it, so a process that exited — and whose
/// PID the kernel handed to something else — is never hit.
///
/// Holding is only half of it: the PID may already have been reused when it
/// is taken. So `init` takes the descriptor first and then lets the caller
/// read whatever proves the process is the one meant — its start time, its
/// executable, its arguments, its parent — and checks it is still there
/// afterwards. A PID is not reused while its process, or its zombie, is
/// there, so a process still present after those reads is the one they read.
///
/// The one shared primitive for this: the panels' Info signaller and the
/// workspace model's connections both hold processes through it, and the
/// pieces cannot import one another.
public nonisolated final class HeldProcess: Sendable {
    public let pid: pid_t
    private let descriptor: Int32

    /// Holds the process `pid` names now if `isExpected`, run once the
    /// descriptor holds it, says it is the one meant, and it is still there
    /// after. Nil when there is no such process, it is not the one meant, or
    /// it was reaped during the check.
    public init?(_ pid: pid_t, isExpected: (pid_t) -> Bool = { _ in true }) {
        guard pid > 0 else { return nil }
        let descriptor = Self.openDescriptor(pid)
        guard descriptor >= 0 else { return nil }
        guard isExpected(pid), Self.sendSignal(descriptor, 0) == 0 else {
            close(descriptor)
            return nil
        }
        self.pid = pid
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    /// Still there: running, or a zombie not yet reaped. Either way its PID
    /// — and, for a group leader, its process group's ID — is still its own.
    public var isPresent: Bool { Self.sendSignal(descriptor, 0) == 0 }

    /// Has exited, zombie or reaped: the descriptor polls readable.
    public var hasExited: Bool {
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&entry, 1, 0) > 0
    }

    /// Sends `signal` to the process held and to nothing else. 0, or the
    /// `errno` — ESRCH once it has been reaped.
    @discardableResult
    public func signal(_ signal: Int32) -> Int32 {
        Self.sendSignal(descriptor, signal) == 0 ? 0 : errno
    }

    /// `pidfd_open(2)`, for a caller that keeps the descriptor itself. -1
    /// with `errno` on failure.
    public static func openDescriptor(_ pid: pid_t) -> Int32 {
        held_process_pidfd_open(pid)
    }

    /// `pidfd_send_signal(2)` through `descriptor`. 0, or -1 with `errno`.
    public static func sendSignal(_ descriptor: Int32, _ signal: Int32) -> Int32 {
        held_process_pidfd_send_signal(descriptor, signal)
    }
}
