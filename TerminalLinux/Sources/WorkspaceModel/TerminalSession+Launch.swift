//
//  TerminalSession+Launch.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalSession.swift (`surfaceEnvironment`,
//  `makeLaunchArtifacts`, `makeLaunchScript`, `shellPid`,
//  `foregroundDirectoryPath`, `remoteDestination`, `serializedHistory`,
//  `existingFileURL`) and terminal/TerminalCLIService.swift
//  (`terminalEnvironment`) at c8401e4.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore
import TerminalSurface

// How a session's launch is split between this model and the pane, so that
// nothing is set twice:
//
// | What                                   | Set by                                  |
// |----------------------------------------|-----------------------------------------|
// | TERM, COLORTERM                        | the pane (`TerminalLaunchScript.surfaceEnvironment`) |
// | TERMINAL_TERM, TERM_PROGRAM(_VERSION)  | the pane's launch script                |
// | WINDOWID, ALACRITTY_WINDOW_ID (unset)  | the pane's launch script                |
// | applying PATH                          | the pane (`TerminalPaneLaunch.pathOverride`) |
// | which PATH                             | this model: the CLI's caller's, else the CLI service's |
// | TERMINAL_SESSION_ID                    | this model                              |
// | TERMINAL_CLI_*, TERMINAL_AGENT_*       | the CLI service, passed in through `TerminalLaunchOptions` |
// | PID file, history replay               | this model, as a shim run before the shell |
// | LANG, LC_*                             | nobody: the user's environment, as on macOS |

/// What the app knows at launch that the session does not.
public nonisolated struct TerminalLaunchOptions: Sendable {
    /// `AppSettings.restoreTerminalHistory`: whether a restored session's
    /// scrollback is replayed above the new shell.
    public var replaysHistory: Bool
    /// The CLI service's variables for this one session — on macOS
    /// `TerminalCLIService.terminalEnvironment(for:)`: `TERMINAL_CLI_STATE`,
    /// `TERMINAL_CLI_TOKEN`, `TERMINAL_CLI_BUNDLE`, the
    /// `TERMINAL_AGENT_AUTOMATION*` family, and a `PATH` with the bundled
    /// `terminal` command's directory in front. Empty when the app runs
    /// without its automation service, as in tests.
    /// Variables the pane owns are dropped from it.
    public var cliEnvironment: [String: String]
    /// The divider's label in the app's language.
    public var restoredBannerLabel: String
    /// Where the session's private directory (PID file, replay) is made.
    public var temporaryDirectory: URL
    /// The shell to run when the session has no command.
    public var loginShell: String

    public init(
        replaysHistory: Bool = false,
        cliEnvironment: [String: String] = [:],
        restoredBannerLabel: String = TerminalHistorySerializer.restoredBannerSourceLabel,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        loginShell: String = UserDirectories.loginShell()
    ) {
        self.replaysHistory = replaysHistory
        self.cliEnvironment = cliEnvironment
        self.restoredBannerLabel = restoredBannerLabel
        self.temporaryDirectory = temporaryDirectory
        self.loginShell = loginShell
    }
}

/// A session's launch, shaped as the pane's `TerminalPaneLaunch` takes it:
/// the app's adapter copies the first four fields across one for one —
///
///     TerminalPaneLaunch(
///         workingDirectory: plan.workingDirectory, command: plan.command,
///         pathOverride: plan.pathOverride, environment: plan.environment
///     )
///
/// The PID file and the replay need a step before the shell starts, which the
/// pane's launch script has no hook for. `command` therefore wraps what the
/// session runs in a second `/bin/sh -c` that writes the PID file and replays
/// the history before `exec`ing the real program — the shell as a login
/// shell, or the argv. Every step `exec`s, so the shell keeps the PID the
/// pane spawned. Should the pane's script grow a hook for steps before its
/// `exec`, `preludeCommands` is what goes there, with `programArguments` in
/// place of `command`.
public nonisolated struct TerminalLaunchPlan: Equatable, Sendable {
    /// `TerminalPaneLaunch.workingDirectory`: `TerminalSession.startingDirectory`,
    /// already an existing directory, so the pane's own fallback to home
    /// never moves the shell somewhere the model does not know about.
    public var workingDirectory: String?
    /// `TerminalPaneLaunch.command`.
    public var command: [String]?
    /// `TerminalPaneLaunch.pathOverride`: the `PATH` the process gets, when
    /// it is not to inherit the app's.
    public var pathOverride: String?
    /// `TerminalPaneLaunch.environment`. Never holds a variable the pane
    /// sets (see the table at the top of this file), nor `PATH`.
    public var environment: [String: String]
    /// Where the shim records the shell's PID; nil when the private
    /// directory could not be made.
    public var pidFile: URL?
    /// The scrollback the shim prints and deletes; nil when there is none
    /// to replay.
    public var replayFile: URL?
    /// The shim's steps before its `exec`, each a complete `sh` command.
    public var preludeCommands: [String]
    /// What the session runs once the shim is done: the argv, or nil for
    /// the login shell.
    public var programArguments: [String]?
}

extension TerminalSession {
    // MARK: - Launch

    /// The launch for this session's pane, making its private directory the
    /// first time: the PID file's home, and the replay of `launch.restoredHistory`
    /// — made inert, `TerminalHistorySerializer.replayable` — when
    /// `options.replaysHistory` is on. Called by the surface factory
    /// before it starts the pane; later calls return the same plan. The
    /// directory is removed when the session ends.
    public func prepareLaunch(_ options: TerminalLaunchOptions = TerminalLaunchOptions()) -> TerminalLaunchPlan {
        if let launchPlan { return launchPlan }

        var environment = options.cliEnvironment
        for variable in Self.paneOwnedVariables { environment[variable] = nil }
        let cliPath = environment.removeValue(forKey: "PATH")
        // The session's own name, whatever the CLI service says: it is what
        // automation and agent hooks use to find their pane.
        environment["TERMINAL_SESSION_ID"] = id.uuidString
        // The PATH the CLI's caller had wins over the one with the bundled
        // command in front, as on macOS: a command run from the CLI should
        // find what it would have found in the caller's own shell.
        let path = [launch.environmentPath, cliPath].lazy.compactMap { $0 }.first { !$0.isEmpty }

        let artifacts = makeLaunchDirectory(options)
        var prelude: [String] = []
        if let pidFile = artifacts.pidFile {
            // The PID file is the only thing the shim creates, so the
            // tightened mask stays inside a subshell: `umask` outlives the
            // `exec`, and a terminal that leaves the user's shell at 077
            // silently makes every file they create private. `$$` still
            // expands to the shim's PID inside the subshell — the PID `exec`
            // hands on to the shell.
            prelude.append("(umask 077; printf '%s\\n' \"$$\" > \(ShellText.quoted(pidFile.path)))")
        }
        if let replayFile = artifacts.replayFile {
            let quoted = ShellText.quoted(replayFile.path)
            // Plain `rm` on the one file this pane's launch wrote, not
            // macOS's `rm -f`: the file is the app's own (0600, in its own
            // 0700 directory), so nothing needs forcing, and a forced delete
            // is not something to run in the user's shell on their behalf.
            prelude.append("if [ -r \(quoted) ]; then /bin/cat \(quoted); /bin/rm -- \(quoted); fi")
        }

        let program = launch.commandArguments
        let command: [String]?
        if prelude.isEmpty {
            command = program
        } else {
            let exec = program.map { "exec /usr/bin/env -- " + $0.map(ShellText.quoted).joined(separator: " ") }
                ?? "exec \(ShellText.quoted(options.loginShell)) -l"
            command = ["/bin/sh", "-c", (prelude + [exec]).joined(separator: "; ")]
        }

        let plan = TerminalLaunchPlan(
            workingDirectory: startingDirectory, command: command, pathOverride: path,
            environment: environment, pidFile: artifacts.pidFile, replayFile: artifacts.replayFile,
            preludeCommands: prelude, programArguments: program
        )
        launchPlan = plan
        return plan
    }

    /// Set by the pane, whatever the CLI service would put in its place.
    static let paneOwnedVariables: Set<String> = [
        "TERM", "COLORTERM", "TERMINAL_TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
    ]

    /// Makes `terminal-session-<UUID>` (0700) under the temporary directory,
    /// with the replay file (0600) in it when there is history to replay.
    /// A failure costs the PID file and the replay, never the terminal.
    private func makeLaunchDirectory(_ options: TerminalLaunchOptions) -> (pidFile: URL?, replayFile: URL?) {
        let directory = options.temporaryDirectory
            .appendingPathComponent("terminal-session-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            launchDirectory = directory
            var replayFile: URL?
            // Made inert here too, whoever built the launch: this is the
            // last step before the bytes reach the terminal.
            if options.replaysHistory,
               let history = launch.restoredHistory.flatMap({ TerminalHistorySerializer.replayable($0) }) {
                let file = directory.appendingPathComponent("history.vt")
                let contents = TerminalHistorySerializer.replayContents(
                    history: history, label: options.restoredBannerLabel
                )
                try PrivateFile.write(Data(contents.utf8), to: file)
                replayFile = file
            }
            return (directory.appendingPathComponent("shell.pid"), replayFile)
        } catch {
            Self.removeLaunchFiles(in: directory)
            launchDirectory = nil
            return (nil, nil)
        }
    }

    func removeLaunchDirectory() {
        guard let launchDirectory else { return }
        Self.removeLaunchFiles(in: launchDirectory)
        self.launchDirectory = nil
    }

    /// The names a launch directory can hold: the shim's PID file and the
    /// history replay.
    static let launchFileNames = ["shell.pid", "history.vt"]

    /// Removes the two files a launch writes, each by its own name, and then
    /// the directory only if that left it empty — never the tree. macOS
    /// removes the directory recursively; here a path that turned out to be
    /// wrong, or a directory something else was put in, loses nothing.
    /// Best effort: it sits in the temporary directory, which the system
    /// cleans anyway, and nothing the user sees depends on it going.
    static func removeLaunchFiles(in directory: URL) {
        for name in launchFileNames {
            unlink(directory.appendingPathComponent(name).path)
        }
        rmdir(directory.path)
    }

    // MARK: - Processes

    /// The PID of the shell — the launch shim, which `exec`s the shell and so
    /// keeps the PID while the foreground PID moves to jobs and back. The
    /// surface's child PID, else the PID file the shim writes; once known it
    /// is kept, even after exit.
    public var shellPID: Int32? {
        if let cachedShellPID { return cachedShellPID }
        guard !hasExited else { return nil }
        if let pid = surface?.childPID, pid > 0 {
            cachedShellPID = pid
            return pid
        }
        guard let pidFile = launchPlan?.pidFile,
              let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
        else { return nil }
        cachedShellPID = pid
        return pid
    }

    /// The foreground job's PID when the job is something other than the
    /// shell.
    var foregroundJobPID: Int32? {
        guard let foreground = surface?.foregroundPID, foreground > 0, foreground != shellPID
        else { return nil }
        return foreground
    }

    /// The working directory of the foreground job, when that job is not the
    /// shell. Coding agents change their own directory when they move to
    /// another checkout — Claude Code's worktree switch is a `chdir` inside
    /// `claude` — and the shell never moves, so no OSC 7 arrives. Kept apart
    /// from `currentDirectoryPath`, which must stay true to the shell.
    public var foregroundDirectoryPath: String? {
        foregroundJobPID.flatMap { processWorkingDirectory(pid: $0) }
    }

    /// The ssh connection the foreground job *is*, when it is one. Read from
    /// the process every time rather than remembered: the user can leave the
    /// host at any moment, and a remembered one would leave the panels on a
    /// machine the terminal has left.
    ///
    /// The value is the one Terminal connects with (`RemoteConnections.prepared`):
    /// the user's destination and the options that reach it, with Terminal's
    /// control socket and safety options in front; nil for an ssh command
    /// whose destination could be read as an option.
    public var remoteDestination: RemoteShellDestination? {
        foregroundJobPID.flatMap { resolveRemoteDestination($0) }.flatMap(RemoteConnections.prepared)
    }

    /// What a relative path in a clicked link is resolved against: the
    /// foreground job's directory, else the shell's — how the program that
    /// printed it would resolve it. The pane's pointer and context menu take
    /// it as their `workingDirectory`, and `PaneLinkTarget(resolving:relativeTo:)`
    /// (SurfacePointer) does the rest, `:line:col` peeling included.
    public var linkBaseDirectory: String {
        foregroundDirectoryPath ?? currentDirectoryPath
    }

    // MARK: - History

    /// The scrollback to save for this session, or nil for none.
    ///
    /// Without `captureLive` this is the last capture (or the history the
    /// session was restored with): the debounced autosave never reads live
    /// terminal contents. With it, a fresh capture replaces that — unless a
    /// full-screen program has the screen. The alternate screen has no
    /// scrollback, and neither does a primary screen with nothing above the
    /// viewport; the shell being the foreground job tells the second apart,
    /// since a full-screen program leads its own process group. In the first
    /// case the previous capture is kept, so quitting from inside `vim` does
    /// not replace the shell's history with vim's screen.
    ///
    /// - Parameter isEnabled: `AppSettings.restoreTerminalHistory`. Off, no
    ///   history is saved at all, captured or not.
    public func serializedHistory(captureLive: Bool, isEnabled: Bool) -> String? {
        guard isEnabled else { return nil }
        guard captureLive, let surface else { return lastHistorySnapshot }

        let shellIsForeground = shellPID != nil && surface.foregroundPID == shellPID
        if !shellIsForeground, !surface.hasPrimaryScrollback {
            return lastHistorySnapshot
        }
        let limit = TerminalHistorySerializer.persistedLineLimit
        guard let capture = surface.exportScrollback(maxLines: limit) else { return lastHistorySnapshot }
        let history = TerminalHistorySerializer.normalized(capture, maxLines: limit)
        lastHistorySnapshot = history
        return history
    }
}
