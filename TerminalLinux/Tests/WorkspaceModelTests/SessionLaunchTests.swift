//
//  SessionLaunchTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// What a session hands the pane to start with, the PID file and replay the
/// shim makes of it, and the session's view of the processes behind it.
struct SessionLaunchTests {
    private func options(_ temporary: TemporaryPaths, replaysHistory: Bool = false,
                         cliEnvironment: [String: String] = [:]) -> TerminalLaunchOptions {
        TerminalLaunchOptions(
            replaysHistory: replaysHistory, cliEnvironment: cliEnvironment,
            temporaryDirectory: temporary.root, loginShell: "/bin/zsh"
        )
    }

    // MARK: - The plan

    @Test func aPlainShellRunsAsALoginShellBehindThePIDFile() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let session = TerminalSession(launch: TerminalSessionLaunch(workingDirectory: "/srv"))
        let plan = session.prepareLaunch(options(temporary))
        defer { session.terminate() }

        let pidFile = try #require(plan.pidFile)
        #expect(plan.workingDirectory == "/srv")
        #expect(plan.programArguments == nil)
        #expect(plan.replayFile == nil)
        #expect(plan.pathOverride == nil)
        #expect(plan.environment == ["TERMINAL_SESSION_ID": session.id.uuidString])
        #expect(plan.command == [
            "/bin/sh", "-c",
            "(umask 077; printf '%s\\n' \"$$\" > '\(pidFile.path)'); exec '/bin/zsh' -l",
        ])
        // The private directory is the session's own, 0700.
        #expect(try permissions(of: pidFile.deletingLastPathComponent()) == 0o700)
        #expect(session.prepareLaunch(options(temporary)) == plan, "asked again, the same plan")
    }

    /// A restored directory deleted since — or a Mac's path — cannot hold
    /// the shell, which starts at home. The model says so from the start,
    /// so a split, the snapshot and the panels follow the shell there.
    @Test func aDirectoryThatIsGoneStartsTheShellAtHomeAndTheModelKnows() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        // The app's home rule, not `NSHomeDirectory()`: on Linux that is the
        // password database's, and these tests also run under a throwaway
        // `HOME`, where the shell starts in that home instead.
        let home = AppPaths.home()
        let gone = temporary.root.appendingPathComponent("deleted").path
        let file = temporary.root.appendingPathComponent("file")
        try Data().write(to: file)
        for missing in [gone, file.path] {
            let session = TerminalSession(launch: TerminalSessionLaunch(workingDirectory: missing))
            #expect(session.startingDirectory == home)
            #expect(session.currentDirectoryPath == home)
            #expect(session.prepareLaunch(options(temporary)).workingDirectory == home)
            session.terminate()
        }
        let present = TerminalSession(launch: TerminalSessionLaunch(workingDirectory: temporary.root.path))
        #expect(present.currentDirectoryPath == temporary.root.path)
        #expect(TerminalSession().currentDirectoryPath == home)

        let (workspace, _) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        project.newSession(directory: gone)
        project.split(toward: .right)
        #expect(project.selectedSession?.launch.workingDirectory == home)
        let saved = workspace.makeSnapshot(historyEntry: { _ in nil }).snapshot
        #expect(!String(decoding: try SessionSnapshotFile.encode([saved]), as: UTF8.self).contains("deleted"))
    }

    /// The tab is named after the shell the launch runs until the shell
    /// names itself: the same rule for both, the password database first.
    @Test func theFirstTitleNamesTheShellTheLaunchRuns() {
        let shell = UserDirectories.loginShell()
        #expect(TerminalSession().title == (shell as NSString).lastPathComponent)
        #expect(TerminalSession(launch: TerminalSessionLaunch(commandArguments: ["/usr/bin/htop"])).title == "htop")
    }

    @Test func aCommandIsExecutedThroughEnvWithEveryArgumentQuoted() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let session = TerminalSession(launch: TerminalSessionLaunch(
            commandArguments: ["git", "log", "it's $HOME"], environmentPath: "/caller/bin:/usr/bin"
        ))
        let plan = session.prepareLaunch(options(temporary, cliEnvironment: [
            "PATH": "/app/bin:/usr/bin", "TERMINAL_CLI_TOKEN": "t", "TERM": "dumb",
            "TERM_PROGRAM": "other", "TERMINAL_SESSION_ID": "forged",
        ]))
        defer { session.terminate() }

        #expect(plan.programArguments == ["git", "log", "it's $HOME"])
        #expect(plan.command?.last?.hasSuffix(#"; exec /usr/bin/env -- 'git' 'log' 'it'\''s $HOME'"#) == true)
        // The caller's PATH wins over the CLI service's, and is applied by
        // the pane; what the pane sets itself is never passed again.
        #expect(plan.pathOverride == "/caller/bin:/usr/bin")
        #expect(plan.environment == [
            "TERMINAL_CLI_TOKEN": "t", "TERMINAL_SESSION_ID": session.id.uuidString,
        ])
    }

    @Test func theCLIServicesPATHIsUsedWithoutACallerPATH() {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let session = TerminalSession(launch: TerminalSessionLaunch(environmentPath: ""))
        let plan = session.prepareLaunch(options(temporary, cliEnvironment: ["PATH": "/app/bin:/usr/bin"]))
        defer { session.terminate() }
        #expect(plan.pathOverride == "/app/bin:/usr/bin")
        #expect(plan.environment["PATH"] == nil)
    }

    @Test func withoutAPrivateDirectoryTheProgramRunsUnwrapped() {
        let session = TerminalSession(launch: TerminalSessionLaunch(commandArguments: ["htop"]))
        let plan = session.prepareLaunch(TerminalLaunchOptions(
            temporaryDirectory: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        ))
        #expect(plan.command == ["htop"])
        #expect(plan.pidFile == nil)
        #expect(plan.preludeCommands.isEmpty)
    }

    /// The shim run for real: it records its own PID — the PID the program
    /// then runs as — and prints the restored scrollback once, then deletes it.
    @Test func theShimWritesThePIDFileAndReplaysHistoryOnce() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let session = TerminalSession(launch: TerminalSessionLaunch(
            commandArguments: ["/bin/sh", "-c", "echo pid=$$"], restoredHistory: "$ ls\r\nREADME"
        ))
        let plan = session.prepareLaunch(options(temporary, replaysHistory: true, cliEnvironment: [:]))
        let replayFile = try #require(plan.replayFile)
        #expect(try permissions(of: replayFile) == 0o600)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec \"$@\"", "sh"] + (plan.command ?? [])
        let output = Pipe()
        process.standardOutput = output
        try process.runWithDefaultSignals()
        process.waitUntilExit()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        let pid = process.processIdentifier
        #expect(printed.hasPrefix("$ ls\r\nREADME\r\n"))
        #expect(printed.contains(TerminalHistorySerializer.restoredBannerSourceLabel))
        #expect(printed.hasSuffix("pid=\(pid)\n"))
        #expect(!FileManager.default.fileExists(atPath: replayFile.path), "replayed once")
        let pidFile = try #require(plan.pidFile)
        #expect(try String(contentsOf: pidFile, encoding: .utf8) == "\(pid)\n")
        #expect(try permissions(of: pidFile) == 0o600)

        // With no surface to ask, the PID comes from the file, and stays
        // known once the session has ended — when the directory goes.
        #expect(session.shellPID == pid)
        session.terminate()
        #expect(session.shellPID == pid)
        #expect(!FileManager.default.fileExists(atPath: pidFile.deletingLastPathComponent().path))
    }

    /// Whatever a launch was handed, the file the shim `cat`s onto the PTY
    /// holds nothing that acts on the terminal: no clipboard write, no
    /// query whose answer the new shell would read as typed input.
    @Test func theReplayFileIsInert() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let session = TerminalSession(launch: TerminalSessionLaunch(
            restoredHistory: "\u{1b}]52;c;Q0xJUC1TRUNSRVQ=\u{07}$ ls\u{1b}[6n\r\n\u{1b}[32mok\u{1b}]52;c;?"
        ))
        let plan = session.prepareLaunch(options(temporary, replaysHistory: true))
        defer { session.terminate() }
        let replay = try String(contentsOf: try #require(plan.replayFile), encoding: .utf8)
        #expect(HistoryTests.isInert(replay))
        #expect(replay.hasPrefix("$ ls\r\n\u{1b}[32mok\u{1b}[0m\r\n"))

        let nothing = TerminalSession(launch: TerminalSessionLaunch(restoredHistory: "\u{1b}]0;title\u{07}"))
        defer { nothing.terminate() }
        #expect(nothing.prepareLaunch(options(temporary, replaysHistory: true)).replayFile == nil)
    }

    @Test func noReplayWhenTheSettingIsOff() {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let session = TerminalSession(launch: TerminalSessionLaunch(restoredHistory: "old"))
        let plan = session.prepareLaunch(options(temporary, replaysHistory: false))
        defer { session.terminate() }
        #expect(plan.replayFile == nil)
        #expect(plan.preludeCommands.count == 1)
    }

    /// The cleanup removes the two files a launch writes by name and the
    /// directory only when empty, so anything else found there survives.
    @Test func removingALaunchDirectoryNeverTakesWhatItDidNotWrite() throws {
        let temporary = TemporaryPaths()
        let directory = temporary.root.appendingPathComponent("terminal-session-test", isDirectory: true)
        let nested = directory.appendingPathComponent("someone-elses", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let kept = nested.appendingPathComponent("work.txt")
        try Data("mine".utf8).write(to: kept)
        for name in TerminalSession.launchFileNames {
            try Data().write(to: directory.appendingPathComponent(name))
        }

        TerminalSession.removeLaunchFiles(in: directory)

        for name in TerminalSession.launchFileNames {
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path))
        }
        #expect(try String(contentsOf: kept, encoding: .utf8) == "mine", "a file it did not write stays")

        let empty = temporary.root.appendingPathComponent("terminal-session-empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try Data().write(to: empty.appendingPathComponent("shell.pid"))
        TerminalSession.removeLaunchFiles(in: empty)
        #expect(!FileManager.default.fileExists(atPath: empty.path), "left empty, the directory goes")
    }

    @Test func theLaunchDirectoryGoesWhenTheShellExits() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let directory = try #require(session.prepareLaunch(options(temporary)).pidFile).deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: directory.path))
        factory.surface(for: session)?.report(.exited(processAlive: false))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    // MARK: - Processes and OSC 7

    @Test func foregroundFactsAreAboutJobsOtherThanTheShell() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var asked: [Int32] = []
        session.resolveRemoteDestination = { pid in
            asked.append(pid)
            return parseSSHArguments(["ssh", "-p", "2222", "me@build"])
        }

        surface.childPID = ownPID
        surface.foregroundPID = ownPID
        #expect(session.shellPID == ownPID)
        #expect(session.foregroundDirectoryPath == nil, "the shell itself is in front")
        #expect(session.remoteDestination == nil)
        #expect(asked.isEmpty)

        // This test process stands in for a job: its directory is real.
        surface.childPID = 1
        surface.foregroundPID = ownPID
        session.cachedShellPID = 999_999
        #expect(session.foregroundDirectoryPath == FileManager.default.currentDirectoryPath)
        #expect(session.linkBaseDirectory == FileManager.default.currentDirectoryPath)
        #expect(session.remoteDestination?.host == "build")
        #expect(asked == [ownPID])
    }

    /// A shell names its machine as it was when it started; after a rename
    /// the name no longer matches. Outside ssh that is still this machine.
    @Test func aForeignHostIsBelievedOnlyInsideSSH() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 10
        var insideSSH = false
        session.resolveRemoteDestination = { _ in insideSSH ? parseSSHArguments(["ssh", "far"]) : nil }

        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv/app", host: "old-name", isLocal: false)))
        #expect(session.workingDirectory == "/srv/app")
        #expect(session.remoteHost == nil)

        insideSSH = true
        surface.foregroundPID = 11
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/home/far", host: "far", isLocal: false)))
        #expect(session.workingDirectory == "/srv/app", "never a path on another machine")
        #expect(session.remoteHost == "far")
        #expect(session.remoteWorkingDirectory == "/home/far")

        // Back home: a local report clears the remote one.
        insideSSH = false
        surface.foregroundPID = 10
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/tmp")))
        #expect(session.workingDirectory == "/tmp")
        #expect(session.remoteHost == nil)
        #expect(session.remoteWorkingDirectory == nil)

        // A relative path cannot be placed anywhere.
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "src", isLocal: false)))
        #expect(session.workingDirectory == "/tmp")
    }

    /// Inside ssh, every report comes from whatever runs on the far end;
    /// none may choose where new local splits start.
    @Test func noReportInsideSSHIsTakenAsLocal() throws {
        let (workspace, factory) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 10
        var insideSSH = false
        session.resolveRemoteDestination = { _ in insideSSH ? parseSSHArguments(["ssh", "far"]) : nil }
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv/app")))
        #expect(session.workingDirectory == "/srv/app", "outside ssh a hostless report is the shell's")

        insideSSH = true
        surface.foregroundPID = 11
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/etc")))
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/etc", host: "", isLocal: true)))
        #expect(session.workingDirectory == "/srv/app")
        #expect(session.remoteHost == nil)
        project.split(toward: .right)
        #expect(project.selectedSession?.launch.workingDirectory == "/srv/app")

        // Nor one naming this machine: a hostile server can name it as
        // easily as its own. It is kept apart as the far end's directory.
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/var", host: "me", isLocal: true)))
        #expect(session.workingDirectory == "/srv/app")
        #expect(session.remoteHost == "me")
        #expect(session.remoteWorkingDirectory == "/var")
        #expect(session.currentDirectoryPath == "/srv/app", "what a split beside it starts in")

        // Out of ssh, the same report is the shell's.
        insideSSH = false
        surface.foregroundPID = 10
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/var", host: "me", isLocal: true)))
        #expect(session.workingDirectory == "/var")
        #expect(session.remoteHost == nil)
    }

    // MARK: - History capture

    @Test func historyIsCapturedOnlyWhenAskedAndWhenSafe() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 10
        surface.scrollback = "$ make\r\nok\r\n\r\n"

        #expect(session.serializedHistory(captureLive: true, isEnabled: false) == nil)
        #expect(session.serializedHistory(captureLive: false, isEnabled: true) == nil, "nothing captured yet")
        #expect(session.serializedHistory(captureLive: true, isEnabled: true) == "$ make\r\nok")
        #expect(session.lastHistorySnapshot == "$ make\r\nok")

        // A full-screen program in front: its screen does not replace the
        // shell's history.
        surface.foregroundPID = 20
        surface.scrollback = "vim screen"
        #expect(session.serializedHistory(captureLive: true, isEnabled: true) == "$ make\r\nok")
        // A job printing to the primary screen does.
        surface.hasPrimaryScrollback = true
        #expect(session.serializedHistory(captureLive: true, isEnabled: true) == "vim screen")
        // A failed export keeps the last capture.
        surface.scrollback = nil
        #expect(session.serializedHistory(captureLive: true, isEnabled: true) == "vim screen")
    }
}
