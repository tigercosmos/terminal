//
//  ChildProcessExitLinux.swift
//  TerminalCore
//

#if os(Linux)
import Foundation
import Glibc

/// A spawned child's exit, read from the kernel rather than from `Process`.
///
/// Foundation on Linux learns that a child exited by waiting for EOF on a
/// socket it leaves open in the child, and every descendant inherits that
/// socket. Until the last of them closes it, `isRunning` stays true,
/// `terminationHandler` does not run, `waitUntilExit()` blocks, and
/// `terminationStatus` traps. Git leaves exactly such descendants behind — an
/// auto-detached `gc`, a credential-cache daemon — and so does ssh, whose
/// `ControlPersist` master lives on for the whole persist window. Waiting on
/// Foundation would turn each of those into a hang or a false timeout.
///
/// So the exit is asked of the kernel with `waitid(…, WNOWAIT)`, which reports
/// it without reaping: Foundation still reaps the child when its socket
/// closes, and no pid is ever released for reuse while Foundation might still
/// wait on it. Exposes the slice of `Process` the callers use, under the same
/// names, so Darwin passes the `Process` itself where Linux passes this.
nonisolated final class ChildProcessExit: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var status: Int32?

    /// Starts watching an already launched `process`. With `exited`, a thread
    /// waits for the exit and signals it once, the way callers on Darwin use
    /// `terminationHandler`.
    init(_ process: Process, signalling exited: DispatchSemaphore? = nil) {
        self.process = process
        guard let exited else { return }
        let watcher = Thread { [self] in
            waitUntilExit()
            exited.signal()
        }
        watcher.qualityOfService = Thread.current.qualityOfService
        watcher.start()
    }

    var isRunning: Bool {
        if recordedStatus != nil { return false }
        switch inspect(options: WNOHANG) {
        case .exited: return false
        case .running: return true
        case .reaped: return process.isRunning
        }
    }

    /// Never `Process.waitUntilExit()`: that runs a run loop on the calling
    /// thread and, on leaving, releases the process's run loop source, which
    /// Foundation's own exit handling releases too. One waiter it wakes only
    /// after that handling; a second — and here there are two, the watcher
    /// thread and the caller — can wake in the middle of it, and the source
    /// is released twice: CI crashed so. Foundation reaped the child here, so
    /// it has the status, and it sets `isRunning` false only after storing it.
    func waitUntilExit() {
        if recordedStatus != nil { return }
        if case .reaped = inspect(options: 0) {
            while process.isRunning { usleep(1_000) }
        }
    }

    /// The exit code, or the signal that ended the child, as `Process`
    /// reports it. Only meaningful once `isRunning` is false.
    var terminationStatus: Int32 {
        recordedStatus ?? process.terminationStatus
    }

    private var recordedStatus: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    private enum State {
        case running, exited
        /// Foundation got there first; it has the status now.
        case reaped
    }

    private func inspect(options: Int32) -> State {
        var info = siginfo_t()
        var result: Int32
        repeat {
            result = waitid(P_PID, id_t(process.processIdentifier), &info, WEXITED | WNOWAIT | options)
        } while result == -1 && errno == EINTR
        guard result == 0 else { return .reaped }
        // With `WNOHANG` and nothing to report, the kernel leaves the pid zero.
        guard info._sifields._sigchld.si_pid != 0 else { return .running }

        let code = info._sifields._sigchld.si_status
        lock.lock()
        status = code
        lock.unlock()
        return .exited
    }
}
#endif
