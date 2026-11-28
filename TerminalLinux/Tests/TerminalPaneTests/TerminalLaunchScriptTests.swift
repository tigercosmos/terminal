//
//  TerminalLaunchScriptTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing

@testable import TerminalPane

/// The launch shim ported from the macOS `TerminalSession`: the exact script,
/// and what it does when `sh` really runs it.
struct TerminalLaunchScriptTests {
    @Test func loginShellScriptMatchesTheMacOSShape() {
        let script = TerminalLaunchScript.makeLaunchScript(
            surface: .alacritty, shellPath: "/bin/zsh", commandArguments: nil
        )
        #expect(script == """
            export TERMINAL_TERM='alacritty'; export TERM_PROGRAM='ghostty'; \
            export TERM_PROGRAM_VERSION='1.3.2-dev'; unset WINDOWID ALACRITTY_WINDOW_ID; \
            exec '/bin/zsh' -l
            """)
    }

    @Test func commandArgumentsAreQuotedOneByOne() {
        let script = TerminalLaunchScript.makeLaunchScript(
            surface: .alacritty, shellPath: "/bin/sh", commandArguments: ["vim", "it's here", "$HOME;rm"]
        )
        #expect(script.hasSuffix(#"exec /usr/bin/env -- 'vim' 'it'\''s here' '$HOME;rm'"#))
    }

    @Test func emptyVersionIsUnsetRatherThanExportedEmpty() {
        let surface = TerminalLaunchScript.Surface(environmentName: "x", termProgram: (name: "y", version: ""))
        let script = TerminalLaunchScript.makeLaunchScript(surface: surface, shellPath: "/bin/sh", commandArguments: nil)
        #expect(script.contains("unset TERM_PROGRAM_VERSION"))
        #expect(!script.contains("export TERM_PROGRAM_VERSION"))
    }

    /// The script run by `/bin/sh` as the bridge runs it: the exports reach
    /// the program, the inherited `WINDOWID` (the bridge's 0) is gone, and an
    /// argument holding quotes and shell syntax arrives as one argument,
    /// unexpanded.
    @Test func shRunsTheScriptAsIntended() throws {
        let script = TerminalLaunchScript.makeLaunchScript(
            surface: .alacritty, shellPath: "/bin/sh",
            commandArguments: [
                "/bin/sh", "-c",
                #"printf '%s|%s|%s|%s|%s|%s' "$TERMINAL_TERM" "$TERM_PROGRAM" "$TERM_PROGRAM_VERSION" "${WINDOWID-unset}" "${ALACRITTY_WINDOW_ID-unset}" "$1""#,
                "argv0", "it's $HOME; `x`",
            ]
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = ["WINDOWID": "0", "ALACRITTY_WINDOW_ID": "0", "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        try process.runWithDefaultSignals()
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(text == "alacritty|ghostty|1.3.2-dev|unset|unset|it's $HOME; `x`")
    }

    @Test func surfaceEnvironmentSetsTermAndHonoursPath() {
        #expect(TerminalLaunchScript.surfaceEnvironment(pathOverride: nil)
            == ["TERM": "xterm-256color", "COLORTERM": "truecolor"])
        #expect(TerminalLaunchScript.surfaceEnvironment(pathOverride: "")["PATH"] == nil)
        #expect(TerminalLaunchScript.surfaceEnvironment(pathOverride: "/opt/bin")["PATH"] == "/opt/bin")
        // Locale is the user's: never synthesized.
        #expect(TerminalLaunchScript.surfaceEnvironment(pathOverride: nil).keys.allSatisfy {
            !$0.hasPrefix("LC_") && $0 != "LANG"
        })
    }

    @Test func workingDirectoryFallsBackHome() throws {
        let directory = NSTemporaryDirectory()
        #expect(UserDirectories.existingDirectory(directory, orHome: "/home/x") == directory)
        #expect(UserDirectories.existingDirectory("/no/such/dir", orHome: "/home/x") == "/home/x")
        #expect(UserDirectories.existingDirectory(nil, orHome: "/home/x") == "/home/x")
        // A file is not a directory to start in.
        #expect(UserDirectories.existingDirectory("/etc/hostname", orHome: "/home/x") == "/home/x")
        // And the launch goes by it.
        let launch = TerminalLaunchScript.alacrittyLaunch(
            for: TerminalPaneLaunch(workingDirectory: directory, environment: ["HOME": "/home/x"])
        )
        #expect(launch.workingDirectory == directory)
    }

    /// With no directory of its own, a pane starts in the home its shell
    /// will have — the launch's `HOME`, else the app's — not the password
    /// database's, which Foundation's `NSHomeDirectory()` reads on Linux
    /// whatever `HOME` says: under a throwaway `HOME`, the first pane
    /// started in the real one.
    @Test func aPaneWithNoDirectoryStartsInItsShellsHome() throws {
        let launchHome = FileManager.default.temporaryDirectory.path
        let launch = TerminalLaunchScript.alacrittyLaunch(
            for: TerminalPaneLaunch(workingDirectory: nil, environment: ["HOME": launchHome])
        )
        #expect(launch.workingDirectory == launchHome)

        #expect(TerminalLaunchScript.shellHome(["HOME": "/launch"], processEnvironment: ["HOME": "/app"]) == "/launch")
        #expect(TerminalLaunchScript.shellHome([:], processEnvironment: ["HOME": "/app"]) == "/app")
        // Relative or empty is not a home; the password database answers.
        let entry = try #require(getpwuid(getuid()))
        let database = String(cString: entry.pointee.pw_dir)
        #expect(TerminalLaunchScript.shellHome(["HOME": "relative"], processEnvironment: ["HOME": ""]) == database)
    }

    @Test func loginShellComesFromThePasswordDatabase() throws {
        let entry = try #require(getpwuid(getuid()))
        let expected = String(cString: entry.pointee.pw_shell)
        #expect(UserDirectories.loginShell(environment: [:]) == (expected.isEmpty ? "/bin/sh" : expected))
    }

    @Test func alacrittyLaunchRunsTheShimThroughSh() {
        let launch = TerminalLaunchScript.alacrittyLaunch(
            for: TerminalPaneLaunch(
                workingDirectory: "/no/such/dir", command: ["/bin/bash", "--norc"],
                environment: ["PS1": "$ ", "TERM": "dumb"]
            )
        )
        #expect(launch.program == "/bin/sh")
        #expect(launch.arguments.first == "-c")
        #expect(launch.arguments.last?.hasSuffix("exec /usr/bin/env -- '/bin/bash' '--norc'") == true)
        #expect(launch.workingDirectory == TerminalLaunchScript.shellHome([:]))
        // The caller's variables are added last and win.
        #expect(launch.environment["PS1"] == "$ ")
        #expect(launch.environment["TERM"] == "dumb")
        #expect(launch.environment["COLORTERM"] == "truecolor")
    }
}
