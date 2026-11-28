//
//  ChildProcessReapingTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore

#if os(Linux)
import Glibc

/// What ``ChildProcessSignals`` does to SIGCHLD. An ignored SIGCHLD crosses
/// `exec`, so the helper replaces it with a handler — and once did so with
/// `SA_NOCLDWAIT`, which has the kernel reap every child by itself: no
/// `waitid`, no GLib child watch and no Foundation wait could then see a
/// child exit. Nothing in the app ignores SIGCHLD; a supervisor that starts
/// it can.
///
/// In a process of its own (an exit test): SIGCHLD's disposition is the
/// whole process's, and the other suites start and wait for children
/// beside this one. Changed here, it once took their children's exits —
/// Foundation's `Process` waits through its own SIGCHLD handler, which a
/// default or ignored disposition replaces — and their waits timed out
/// now and then in a full parallel run.
struct ChildProcessReapingTests {
    @Test func aChildStartedAfterAnIgnoredSIGCHLDCanStillBeWaitedFor() async {
        await #expect(processExitsWith: .success) {
            exit(ChildProcessReapingTests.ignoredSIGCHLDThenAChild())
        }
    }

    /// The test's body, in the exit test's process: 0 when every check
    /// holds, else the number of the first that failed.
    private static func ignoredSIGCHLDThenAChild() -> Int32 {
        // A SIGCHLD left as it is when it is not ignored.
        signal(SIGCHLD, SIG_DFL)
        ChildProcessSignals.catchIgnoredSignals()
        guard handler(of: SIGCHLD) == address(of: SIG_DFL) else { return 1 }

        // Ignored, as a supervisor can leave it, and replaced.
        signal(SIGCHLD, SIG_IGN)
        ChildProcessSignals.catchIgnoredSignals()
        var current = sigaction()
        sigaction(SIGCHLD, nil, &current)
        guard handler(of: SIGCHLD) != address(of: SIG_IGN) else { return 2 }
        // SIGCHLD was given SA_NOCLDWAIT.
        guard current.sa_flags & SA_NOCLDWAIT == 0 else { return 3 }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exit 7"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.runWithDefaultSignals()) != nil else { return 4 }

        // Asked the way `ChildProcessExit` asks: an auto-reaped child is
        // gone before anyone can, and this fails with `ECHILD`.
        var info = siginfo_t()
        var result: Int32
        repeat {
            result = waitid(P_PID, id_t(process.processIdentifier), &info, WEXITED | WNOWAIT)
        } while result == -1 && errno == EINTR
        guard result == 0 else { return 5 }
        guard info._sifields._sigchld.si_status == 7 else { return 6 }
        let exit = ChildProcessExit(process)
        exit.waitUntilExit()
        guard !exit.isRunning, exit.terminationStatus == 7 else { return 7 }
        return 0
    }

    private static func handler(of signal: Int32) -> Int {
        var current = sigaction()
        sigaction(signal, nil, &current)
        return unsafeBitCast(current.__sigaction_handler.sa_handler, to: Int.self)
    }

    private static func address<Handler>(of handler: Handler) -> Int {
        unsafeBitCast(handler, to: Int.self)
    }
}
#endif
