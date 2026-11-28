//
//  ShellCheck+Signals.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

extension ShellCheck {
    /// A pane's shell, and every command it runs, starts with no signal
    /// blocked and none of the signals a program relies on ignored. The
    /// bridge forks the shell from whichever thread opens the pane, and
    /// libdispatch's threads block nearly every signal; the app ignores
    /// SIGPIPE. A shell that inherited either could not be interrupted,
    /// terminated or hung up on, and its jobs would never be reaped.
    func programsStartWithDefaultSignals() async throws {
        let session = try unwrap(
            workspace.projects.flatMap(\.sessions).first { surface($0)?.childPID != nil }, "a terminal"
        )
        try await untilPrompt(session)
        let pid = try unwrap(surface(session)?.childPID, "its shell")
        let shellStatus = (try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8)) ?? ""
        let shellBlocked = Self.signalMask("SigBlk", in: shellStatus)
        expect(shellBlocked == 0, "the pane's shell blocks no signal (pid \(pid), SigBlk \(shellBlocked.map { String($0, radix: 16) } ?? "unread"))")

        // bash hands each command the mask and dispositions it was started
        // with, so a command's own reports what the shell itself was given —
        // the shell's own ignores SIGTERM and SIGQUIT, as an interactive
        // bash does. The marker is computed so the echoed command line
        // cannot match it.
        try await run(
            "grep -E '^Sig(Blk|Ign)' /proc/self/status; echo SIGNALS-$((40 + 2))", in: session,
            expecting: "SIGNALS-42"
        )
        let screen = text(session)
        let blocked = Self.signalMask("SigBlk", in: screen)
        let ignored = Self.signalMask("SigIgn", in: screen)
        expect(blocked == 0, "a command in the pane starts with no signal blocked (\(blocked.map { String($0, radix: 16) } ?? "unread"))")
        let expected: [(String, Int32)] = [
            ("HUP", SIGHUP), ("INT", SIGINT), ("QUIT", SIGQUIT), ("PIPE", SIGPIPE), ("TERM", SIGTERM), ("CHLD", SIGCHLD),
        ]
        // `/proc` numbers signal N as bit N - 1; an unread mask counts as all.
        let ignoredNames = expected.filter { name, signal in
            (ignored ?? .max) & (1 << UInt64(signal - 1)) != 0
        }.map(\.0)
        expect(ignoredNames.isEmpty, "and ignores none of SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM, SIGCHLD (\(ignoredNames))")
    }

    /// The hexadecimal mask `/proc/<pid>/status` prints after `name:`, from
    /// the last line that starts with it.
    static func signalMask(_ name: String, in text: String) -> UInt64? {
        text.split(separator: "\n").last { $0.hasPrefix(name + ":") }
            .flatMap { UInt64($0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces), radix: 16) }
    }
}
