//
//  StartedProcess.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore

/// A process a check started, known by its PID and the kernel's record of
/// when it started, so a signal never reaches whatever process took the PID
/// after this one exited and was reaped.
package struct StartedProcess {
    package let pid: Int32
    /// Field 22 of `/proc/<pid>/stat`, read when the process was started.
    package let startTicks: UInt64?

    package init(pid: Int32) {
        self.pid = pid
        startTicks = processStartTicks(pid: pid)
    }

    /// Sends `signal` to that one process while it is still the one started:
    /// never PID 0, 1 or a negative number, which name a group or every
    /// process. False when nothing was sent.
    @discardableResult
    package func send(_ signal: Int32) -> Bool {
        guard pid > 1, let startTicks, processStartTicks(pid: pid) == startTicks else { return false }
        return kill(pid, signal) == 0
    }
}
