//
//  PointerCheck+Diagnosis.swift
//  TerminalLinux
//

import CheckSupport
import Foundation

/// What a failed wait needs besides the screen: the shell's terminal modes,
/// the job in the foreground, and the last keys GTK delivered.
///
/// A typed line missing from the screen is either output the emulator never
/// parsed or input nobody echoed. The reader script leaves ECHO off for the
/// rest of the run, so its absence alone proves nothing; the modes tell the
/// two apart. The job's name tells a program from a shell that has forked
/// but not yet exec'd it, which a Ctrl+C cannot interrupt.
extension PointerCheck {
    /// The PTY's local modes and the foreground job. The modes are read
    /// through the shell's own standard input. It is opened without becoming
    /// anyone's controlling terminal and closed at once. The shell keeps its
    /// own descriptors, so this is never the slave's last close.
    func terminalState() -> String {
        guard let session = pane.session, let pid = session.childPID else { return "no shell" }
        let link = "/proc/\(pid)/fd/0"
        let name = (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) ?? "?"
        // Asked of the master, through the bridge: the slave opened here is
        // not this process's controlling terminal, so `tcgetpgrp` fails on it.
        let group = session.foregroundPID ?? -1
        let job = "foreground \(group) (\(group > 0 ? ProcessProbe.name(of: group) ?? "gone" : "?")), shell \(pid)"
        let fd = open(link, O_RDONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return "\(name): not readable (errno \(errno)); \(job)" }
        defer { close(fd) }
        var modes = termios()
        guard tcgetattr(fd, &modes) == 0 else { return "\(name): no termios (errno \(errno)); \(job)" }
        let flags: [(Int32, String)] = [
            (ECHO, "echo"), (ICANON, "icanon"), (ISIG, "isig"), (IEXTEN, "iexten"), (ECHOCTL, "echoctl"),
        ]
        let local = flags.map { (modes.c_lflag & tcflag_t($0.0) != 0 ? "" : "-") + $0.1 }
        return "\(name) \(local.joined(separator: " ")); \(job)"
    }

    /// The last presses GTK delivered to the window, as keyval/state.
    func recentKeys(_ count: Int = 8) -> String {
        keyLog.suffix(count)
            .map { String(format: "0x%x/0x%x", $0.keyval, $0.state) }
            .joined(separator: " ")
    }
}
