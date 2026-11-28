//
//  HeldProcessTests.swift
//  TerminalLinux
//

import Foundation
import Glibc
import HeldProcesses
import TerminalCore
import TestScratch
import Testing

/// A process held by a pidfd is signalled through it, and only while it is
/// the process held. Each test spawns and reaps its own `sleep` by hand, so
/// nothing else reaps it under the test.
struct HeldProcessTests {
    private func spawnSleep() throws -> pid_t {
        var pid: pid_t = 0
        let words = ["/bin/sleep", "30"]
        let arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        try #require(ChildProcessSignals.posixSpawn(&pid, "/bin/sleep", arguments: arguments, environment: environ) == 0)
        return pid
    }

    private func reap(_ pid: pid_t) {
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }

    @Test func aHeldProcessIsSignalledUntilItIsReaped() async throws {
        let pid = try spawnSleep()
        let held = try #require(HeldProcess(pid))
        #expect(held.pid == pid)
        #expect(held.isPresent && !held.hasExited)

        #expect(held.signal(SIGKILL) == 0)
        #expect(await poll(timeout: 5) { held.hasExited }, "the pidfd polls readable once it has exited")
        // A zombie still holds its PID: there to signal, harmlessly.
        #expect(held.isPresent)
        reap(pid)
        #expect(!held.isPresent)
        // Reaped, its PID is free for anyone; the pidfd reaches no one.
        #expect(held.signal(SIGTERM) == ESRCH)
    }

    @Test func aProcessThatIsNotTheOneMeantIsNotHeld() throws {
        let pid = try spawnSleep()
        defer {
            kill(pid, SIGKILL)
            reap(pid)
        }
        var checked: [pid_t] = []
        #expect(HeldProcess(pid) { checked.append($0); return false } == nil)
        #expect(checked == [pid], "the check ran once the pidfd held it")
        #expect(HeldProcess(0) == nil)
        #expect(HeldProcess(-1) == nil)
    }

    /// The check reads the process after the pidfd holds it; if the process
    /// is reaped meanwhile, what was read may be of another process that took
    /// the PID, so nothing is held.
    @Test func aProcessReapedDuringTheCheckIsNotHeld() throws {
        let pid = try spawnSleep()
        let held = HeldProcess(pid) { pid in
            kill(pid, SIGKILL)
            reap(pid)
            return true
        }
        #expect(held == nil)
    }

    @Test func aPIDWithNoProcessIsNotHeld() throws {
        let pid = try spawnSleep()
        kill(pid, SIGKILL)
        reap(pid)
        #expect(HeldProcess(pid) == nil)
    }
}
