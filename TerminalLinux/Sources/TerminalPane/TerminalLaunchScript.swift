//
//  TerminalLaunchScript.swift
//  TerminalLinux
//

import AlacrittyHost
import Foundation
import TerminalCore
import TerminalSurface

/// What a pane runs: the user's login shell or a command, where, and with
/// what added to the environment. The Linux counterpart of the arguments
/// `TerminalSession.init` takes on macOS.
public struct TerminalPaneLaunch: Sendable {
    /// Where the shell starts. Nil, or a path that is not a directory, means
    /// the home directory.
    public var workingDirectory: String?
    /// An argv to run instead of the login shell; nil or empty runs the shell.
    public var command: [String]?
    /// Replaces `PATH` for the pane when set and not empty.
    public var pathOverride: String?
    /// Added after the surface's own variables, winning over them.
    public var environment: [String: String]

    public init(
        workingDirectory: String? = nil,
        command: [String]? = nil,
        pathOverride: String? = nil,
        environment: [String: String] = [:]
    ) {
        self.workingDirectory = workingDirectory
        self.command = command
        self.pathOverride = pathOverride
        self.environment = environment
    }
}

/// The `sh` shim every pane starts through, ported from the macOS
/// `TerminalSession`: advertise the emulator, then become either the
/// requested argv or the user's login shell.
///
/// Left out for now, each with a comment where it attaches: the PID file
/// (`makeLaunchArtifacts` on macOS) that lets the app find the shell's PID
/// independently of the emulator, history replay of a restored session's
/// scrollback, and the CLI service's environment (`TerminalCLIService`).
public nonisolated enum TerminalLaunchScript {
    /// How the surface identifies itself to programs.
    public struct Surface: Equatable, Sendable {
        /// `TERMINAL_TERM`: the real emulator.
        public var environmentName: String
        /// `TERM_PROGRAM` and `TERM_PROGRAM_VERSION`: a capability hint, which
        /// tools use to pick protocols the surface can actually render.
        public var termProgram: (name: String, version: String)

        public init(environmentName: String, termProgram: (name: String, version: String)) {
            self.environmentName = environmentName
            self.termProgram = termProgram
        }

        /// What `TerminalBackend.alacritty` reports on macOS. Both macOS
        /// surfaces advertise Ghostty, since they implement the Ghostty
        /// protocols Terminal relies on (OSC 777 notifications, OSC 9;4
        /// progress); keep this in step with `termProgram` there.
        public static let alacritty = Surface(
            environmentName: "alacritty", termProgram: (name: "ghostty", version: "1.3.2-dev")
        )

        public static func == (lhs: Surface, rhs: Surface) -> Bool {
            lhs.environmentName == rhs.environmentName
                && lhs.termProgram.name == rhs.termProgram.name
                && lhs.termProgram.version == rhs.termProgram.version
        }
    }

    /// The program and arguments a pane's session spawns for `launch`.
    public static func alacrittyLaunch(
        for launch: TerminalPaneLaunch, surface: Surface = .alacritty
    ) -> AlacrittyLaunch {
        let command = launch.command.flatMap { $0.isEmpty ? nil : $0 }
        let script = makeLaunchScript(
            surface: surface, shellPath: command?.first ?? UserDirectories.loginShell(), commandArguments: command
        )
        var environment = surfaceEnvironment(pathOverride: launch.pathOverride)
        environment.merge(launch.environment) { _, requested in requested }
        return AlacrittyLaunch(
            program: "/bin/sh",
            arguments: ["-c", script],
            workingDirectory: UserDirectories.existingDirectory(
                launch.workingDirectory, orHome: shellHome(launch.environment)
            ),
            environment: environment
        )
    }

    /// The script `/bin/sh -c` runs.
    ///
    /// Two macOS steps attach before the exports: the PID file, written from
    /// a subshell with a tightened umask, and the replay of restored history
    /// (`cat` then `rm` of a private file). Both need the launch-artifact
    /// directory, which this port does not create yet.
    public static func makeLaunchScript(
        surface: Surface, shellPath: String, commandArguments: [String]?
    ) -> String {
        var commands: [String] = []
        // TERMINAL_TERM exposes the actual surface. TERM_PROGRAM remains a
        // capability hint so tools select protocols Terminal can actually
        // render.
        commands.append("export TERMINAL_TERM=\(ShellText.quoted(surface.environmentName))")
        commands.append("export TERM_PROGRAM=\(ShellText.quoted(surface.termProgram.name))")
        if !surface.termProgram.version.isEmpty {
            commands.append(
                "export TERM_PROGRAM_VERSION=\(ShellText.quoted(surface.termProgram.version))"
            )
        } else {
            commands.append("unset TERM_PROGRAM_VERSION")
        }
        // Alacritty's PTY layer exports the window ID its host passed, and
        // the bridge passes 0 — there is no Alacritty window. On X11
        // `WINDOWID` is a promise that the terminal is that X window, and the
        // tools that read it (w3m's image viewer, ueberzug's X backend, xdotool
        // and xprop scripts) draw on it or query it. Window 0 is no window at
        // all, so they fail obscurely. The pane's real toplevel is no better:
        // GTK repaints over anything drawn into it from outside on its next
        // frame, Wayland has no XID to give, and a pane that moves between
        // windows would leave the variable naming the wrong one. Unset, such
        // tools take their documented no-X11 path. `ALACRITTY_WINDOW_ID`
        // names an Alacritty window for `alacritty msg`, of which there is
        // none either. (macOS leaves both at 0, where X11 hacks do not exist.)
        commands.append("unset WINDOWID ALACRITTY_WINDOW_ID")
        if let commandArguments {
            let argv = commandArguments.map(ShellText.quoted).joined(separator: " ")
            // `env` resolves argv[0] against the caller's PATH. Every argument
            // is quoted independently, so no command text is reparsed or
            // expanded by the launch shim.
            commands.append("exec /usr/bin/env -- \(argv)")
        } else {
            commands.append("exec \(ShellText.quoted(shellPath)) -l")
        }
        // Ghostty's macOS launcher prepends `exec -l` to a shell command.
        // Keeping the setup as one compound command means `exec -l` does not
        // stop after the first shell builtin.
        return commands.joined(separator: "; ")
    }

    /// The home the shell will have: `HOME` as the launch sets it, else as
    /// this process has it, when absolute; else the password database's —
    /// TerminalCore's `UserDirectories`, the rule `AppPaths.home` is too, seen
    /// from the shell. Not Foundation's `NSHomeDirectory()`, which on Linux
    /// reads only the password database: a pane with no directory of its own
    /// would start in the real home under a throwaway `HOME`.
    public static func shellHome(
        _ launchEnvironment: [String: String],
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        UserDirectories.home(in: [launchEnvironment, processEnvironment])
    }

    /// The variables every pane sets. The CLI service's (`TerminalCLIService`
    /// on macOS: the socket and session ID that let the `terminal` command
    /// reach its pane) merge in here once it exists on Linux.
    public static func surfaceEnvironment(pathOverride: String?) -> [String: String] {
        var environment = [
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
        ]
        if let pathOverride, !pathOverride.isEmpty {
            environment["PATH"] = pathOverride
        }
        // Locale belongs to the user's shell environment. Terminal's app
        // language must never synthesize or override LANG/LC_* for terminal
        // processes.
        return environment
    }
}
