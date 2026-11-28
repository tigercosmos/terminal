//
//  CheckSupportTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing

@testable import CheckSupport

/// The check programs' shared rules, where they need no X server: which
/// display names the guard reads as a private server at all, and how a run
/// is counted. A real Xvfb is what the checks themselves run on.
struct CheckSupportTests {
    @Test func onlyALocalDisplaySpelledColonNIsRead() {
        #expect(NestedDisplay.localDisplayNumber(":87") == 87)
        #expect(NestedDisplay.localDisplayNumber(":87.0") == 87)
        #expect(NestedDisplay.localDisplayNumber(":0") == 0)
        for spelling in ["", ":", "87", "localhost:0", "unix:0", ":0.", ":.0", ":87.0.1", ":8a", ": 87", ":-1"] {
            #expect(NestedDisplay.localDisplayNumber(spelling) == nil, "\(spelling)")
        }
    }

    /// Each refusal comes before any file is read for the name: the desktop,
    /// another spelling of it, and a display the check was not pointed at.
    @Test func theDesktopAndAnyOtherNameAreRefused() {
        for (name, expected) in [(":0", ":0"), (":0.0", ":0.0"), ("unix:0", "unix:0"), ("localhost:87", "localhost:87"),
                                 (":87", ":88")] {
            #expect(throws: CheckFailure.self, "\(name) pointed at \(expected)") {
                try NestedDisplay.validate(name, expected: expected)
            }
        }
        // The rest of the proof — DISPLAY agreeing, and a server lock held
        // by this user's Xvfb or Xephyr — fails for a number nothing serves.
        #expect(throws: CheckFailure.self) { try NestedDisplay.validate(":65531", expected: ":65531") }
        #expect(NestedDisplay.refusal(for: ":0")?.contains("display 0 is the desktop") == true)
    }

    @Test func aReportCountsPassesAndNamesEachFailureByItsStep() async {
        let report = CheckReport()
        await report.step("first") {
            report.expect(true, "holds")
            report.expectEqual(2, 3, "two is three")
        }
        let continued = await report.step("second") { throw CheckFailure("timed out") }
        report.record("GLib logged 1 critical(s)")
        #expect(!continued)
        #expect(report.passes == 1)
        #expect(report.failures == [
            "first: two is three: got 2, expected 3", "second: timed out", "GLib logged 1 critical(s)",
        ])
        #expect(!report.isClean)
    }

    /// A condition that already holds is never waited for, so this needs no
    /// main loop.
    @Test func aConditionThatHoldsReturnsAtOnce() async throws {
        let waiter = ConditionWaiter(tick: 10)
        try await waiter.until("nothing", timeout: 0.01) { true }
    }

    /// The name is the program's once it has exec'd, and nothing for a pid
    /// that is gone or never was.
    @Test func aProcessIsNamedAfterTheProgramItExecd() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        // Through the helper, as every launch goes: the child starts with no
        // signal blocked, whatever this thread's mask is.
        try sleeper.runWithDefaultSignals()
        defer {
            kill(sleeper.processIdentifier, SIGKILL)
            sleeper.waitUntilExit()
        }
        #expect(ProcessProbe.name(of: sleeper.processIdentifier) == "sleep")
        // The kernel keeps 15 bytes of a name.
        let ownName = String(decoding: ProcessInfo.processInfo.processName.utf8.prefix(15), as: UTF8.self)
        #expect(ProcessProbe.name(of: getpid()) == ownName)
        // Above any pid_max the kernel allows.
        #expect(ProcessProbe.name(of: Int32.max) == nil)
    }
}
