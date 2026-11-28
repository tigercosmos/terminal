//
//  CodexProcessSignalsTests.swift
//  TerminalLinux
//
//  `codex` runs from a background task, whose thread blocks nearly every
//  signal; see TerminalCore's ChildProcessSignals.swift.
//

import Foundation
import TestScratch
import Testing

@testable import AgentModel

struct CodexProcessSignalsTests {
    @Test func aCommandStartsWithNoSignalBlocked() async {
        let outcome = await Task.detached {
            CodexIntegration.runProcess(
                URL(fileURLWithPath: "/bin/sh"),
                // `exec`: dash clears its mask when it forks a command.
                arguments: ["-c", "exec grep '^SigBlk' /proc/self/status"],
                environment: [:], timeout: 10
            )
        }.value

        #expect(outcome.status == 0)
        #expect(outcome.output.trimmingCharacters(in: .whitespacesAndNewlines) == "SigBlk:\t0000000000000000")
    }

    /// A command past its deadline ends at SIGTERM. With SIGTERM blocked it
    /// waited out the two seconds meant for a shell that ignores it, then
    /// took SIGKILL. Told apart by what the program saw rather than by how
    /// long it took, which a loaded machine stretches past any short bound.
    @Test func aCommandPastItsDeadlineEndsAtTheFirstSignal() async throws {
        // A fresh directory, left behind, for the mark.
        let mark = ScratchDirectory.make(prefix: "codex-signals").path + "/terminated"
        let outcome = await Task.detached {
            CodexIntegration.runProcess(
                URL(fileURLWithPath: "/bin/sh"),
                // SIGTERM leaves the mark and ends the sleep with the shell;
                // SIGKILL leaves none.
                arguments: ["-c", "trap 'echo > \"$0\"; kill $!; exit 0' TERM; /bin/sleep 30 & wait", mark],
                environment: [:], timeout: 1
            )
        }.value

        #expect(outcome.status == -1)
        #expect(FileManager.default.fileExists(atPath: mark), "the command did not see the SIGTERM at its deadline")
    }
}
