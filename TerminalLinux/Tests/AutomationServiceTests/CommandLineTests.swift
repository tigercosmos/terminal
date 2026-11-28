//
//  CommandLineTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import TerminalCoreFixtures
import Testing
import WorkspaceModel

@testable import AutomationService

/// The built `terminal` command against a running service, end to end: a
/// real workspace whose terminals are real shells on pseudo-terminals
/// (`PTYTerminalSurface`), the real socket, and the command run as a
/// separate process — from outside any pane through an armed driver bridge,
/// and from inside a pane through the environment its shell was given.
///
/// What stands in for the app is the GTK pane only: the sessions factory
/// needs a display and a realized window, and this test target may not
/// depend on it. The same steps against the real app on a nested display
/// are `Tests/AutomationServiceTests/AppEndToEndTests.swift`.
///
/// Needs `terminal-cli` built beside the test bundle (`swift build
/// --product terminal-cli`); skipped otherwise.
extension LiveProcesses {
@Suite(.serialized, .enabled(if: CommandRun.executable != nil, "build terminal-cli first"))
struct CommandLineTests {
    @Test func theCommandDrivesTheAppFromOutsideAndInsideAPane() async throws {
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        let work = temporary.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        let workspace = Workspace()
        let factory = PTYSurfaceFactory(home: home.path, temporaryDirectory: temporary.root)
        workspace.surfaceFactory = factory
        let service = try AutomationService(
            workspace: workspace, paths: temporary.paths,
            configuration: AutomationService.Configuration(
                armed: true, commandExecutable: CommandRun.executable, inheritedPath: "/usr/bin:/bin"
            )
        )
        factory.cliEnvironment = service.cliEnvironment
        service.themeCatalog = { AutomationThemeCatalog(isDark: true, selectedDark: "Nord", selectedLight: "GitHub") }
        var presented = 0
        service.presentWindow = { presented += 1 }
        defer {
            service.stop()
            workspace.terminateAll()
            factory.closeAll()
        }
        let outside = CommandRun.outside(temporary, home: home)

        // Open a project: no arguments, from the work directory.
        let opened = try await CommandRun.run([], environment: outside, directory: work)
        #expect(opened.status == 0, "\(opened.stderr)")
        #expect(opened.stdout.isEmpty)
        #expect(presented == 1)
        let project = try #require(workspace.selectedProject)
        let session = try #require(project.sessions.first)
        #expect(session.launch.workingDirectory == work.path)

        // +pane list: one terminal, in the work directory.
        let listed = try await CommandRun.json(["+pane", "list"], environment: outside)
        let panes = try #require(listed.arrayValue)
        #expect(panes.count == 1)
        #expect(panes.first?["terminal_id"]?.stringValue == session.id.uuidString)
        let paneID = try #require(panes.first?["pane_id"]?.stringValue)

        // +pane run, then wait for its output: `cli-42` appears only if the
        // inner shell ran the quoted command, never in the echoed line.
        let ran = try await CommandRun.json(
            ["+pane", "run", "--pane", paneID, "--", "sh", "-c", "echo cli-$((40+2))"], environment: outside
        )
        #expect(ran["pane_id"]?.stringValue == paneID)
        let waited = try await CommandRun.json(
            ["+pane", "wait-output", "--pane", paneID, "--contains", "cli-42", "--timeout", "10000"],
            environment: outside
        )
        #expect(waited["text"]?.stringValue?.contains("cli-42") == true)
        let read = try await CommandRun.json(["+pane", "read", "--pane", paneID, "--lines", "5"], environment: outside)
        #expect(read["text"]?.stringValue?.contains("cli-42") == true)
        #expect(read["lines"]?.intValue == 5)

        // +pane split down, then send raw input to the new pane.
        let split = try await CommandRun.json(["+pane", "split", "--pane", paneID, "--down"], environment: outside)
        let newPane = try #require(split["pane_id"]?.stringValue)
        #expect(newPane != paneID)
        #expect(split["is_focused"]?.boolValue == false)
        let sent = try await CommandRun.json(
            ["+pane", "send", "--pane", newPane, "--text", "echo sent-$((6*7))", "--enter"], environment: outside
        )
        #expect(sent["pane_id"]?.stringValue == newPane)
        let echoed = try await CommandRun.json(
            ["+pane", "wait-output", "--pane", newPane, "--contains", "sent-42", "--timeout", "10000"],
            environment: outside
        )
        #expect(echoed["text"]?.stringValue?.contains("sent-42") == true)

        // debug.state: one project, its tab split top and bottom.
        let state = try await CommandRun.json(["+automation", "queryState"], environment: outside)
        let projects = try #require(state["projects"]?.arrayValue)
        #expect(projects.count == 1)
        let tab = try #require(projects.first?["tabs"]?.arrayValue?.first)
        #expect(tab["layout"]?["split"]?["axis"]?.stringValue == "vertical")
        #expect(tab["focused_pane_id"]?.stringValue == paneID)
        let terminals = tab["panes"]?.arrayValue?.compactMap { $0["terminal"] } ?? []
        #expect(terminals.count == 2)
        #expect(terminals.allSatisfy { $0["pid"]?.intValue != nil && $0["exited"]?.boolValue == false })

        // From inside the split pane: `terminal` on PATH, its own
        // capability, its own project. Not the first pane: a project the
        // command opens runs with the caller's `PATH`, as on macOS, and
        // this caller is outside any pane, so its `PATH` has no `terminal`.
        let current = temporary.root.appendingPathComponent("current.json")
        _ = try await CommandRun.json(
            ["+pane", "run", "--pane", newPane, "--", "sh", "-c",
             "terminal +pane current > \(current.path) && echo inside-$((1+1))"],
            environment: outside
        )
        _ = try await CommandRun.json(
            ["+pane", "wait-output", "--pane", newPane, "--contains", "inside-2", "--timeout", "10000"],
            environment: outside
        )
        let inside = try JSONDecoder().decode(KeroJSONValue.self, from: Data(contentsOf: current))
        #expect(inside["pane_id"]?.stringValue == newPane)
        #expect(inside["is_caller"]?.boolValue == true)
        #expect(inside["project_id"]?.stringValue == project.id.uuidString)

        // +themes --list prints the dark names; an unknown pane fails with
        // the macOS exit code and message shape.
        let themes = try await CommandRun.run(["+themes", "--list", "--dark"], environment: outside)
        #expect(themes.status == 0)
        #expect(themes.stdout.split(separator: "\n").first == "Default Dark")
        let missing = try await CommandRun.run(
            ["+pane", "get", "--pane", UUID().uuidString], environment: outside
        )
        #expect(missing.status == 1)
        #expect(missing.stderr.hasPrefix("terminal: pane_not_found: "))
        let agents = try await CommandRun.run(["+agent", "list"], environment: outside)
        #expect(agents.status == 1)
        #expect(agents.stderr.hasPrefix("terminal: not_available: "))
    }

    /// `+agent skill` reads and writes under the home it is given. Foundation
    /// on Linux takes the home from the password database whatever `HOME`
    /// says, so the status once read the real `~/.agents` and `~/.claude` of
    /// whoever ran it under a throwaway `HOME` — and an install would have
    /// linked into them.
    @Test func theSkillCommandsStayInTheHomeTheyAreGiven() async throws {
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let outside = CommandRun.outside(temporary, home: home)
        func paths(_ result: KeroJSONValue) -> [String] {
            (result["destinations"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue }
        }

        let status = try await CommandRun.json(["+agent", "skill", "status", "--json"], environment: outside)
        #expect(!paths(status).isEmpty)
        // A requirement, not an expectation: the install below writes where
        // the status looked, so it must not run if that was anywhere else.
        let elsewhere = paths(status).filter { !$0.hasPrefix(home.path + "/") }
        try #require(elsewhere.isEmpty, "the status looked outside \(home.path): \(elsewhere)")

        let installed = try await CommandRun.json(["+agent", "skill", "install", "--json"], environment: outside)
        #expect(paths(installed) == paths(status))
        for path in paths(installed) {
            #expect(FileManager.default.fileExists(atPath: path + "/SKILL.md"), "nothing installed at \(path)")
        }
    }

    /// macOS's `--force` replaces or removes the skill folder as a whole;
    /// here only Terminal's entries in it, and the command says what it left.
    @Test func aFileOfTheUsersInTheSkillFolderSurvivesEverySkillCommand() async throws {
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        let skill = home.appendingPathComponent(".claude/skills/terminal-automation")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let outside = CommandRun.outside(temporary, home: home)
        let status = try await CommandRun.json(["+agent", "skill", "status", "--provider", "claude", "--json"], environment: outside)
        try #require(status["destinations"]?.arrayValue?.first?["path"]?.stringValue == skill.path)

        _ = try await CommandRun.json(["+agent", "skill", "install", "--provider", "claude", "--json"], environment: outside)
        let notes = skill.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: notes)

        let refused = try await CommandRun.run(["+agent", "skill", "install", "--provider", "claude"], environment: outside)
        #expect(refused.status == 1)
        #expect(refused.stderr == "terminal: The skill at \(skill.path) has local changes. Re-run with --force to replace it.\n")
        let forced = try await CommandRun.run(["+agent", "skill", "install", "--provider", "claude", "--force"], environment: outside)
        #expect(forced.status == 0, "\(forced.stderr)")
        #expect(forced.stdout.contains("    Left in place: notes.txt\n"), "\(forced.stdout)")
        let refusedRemoval = try await CommandRun.run(["+agent", "skill", "uninstall", "--provider", "claude"], environment: outside)
        #expect(refusedRemoval.status == 1)
        let removed = try await CommandRun.json(
            ["+agent", "skill", "uninstall", "--provider", "claude", "--force", "--json"], environment: outside
        )
        let destination = removed["destinations"]?.arrayValue?.first
        #expect(destination?["left_in_place"]?.arrayValue?.compactMap(\.stringValue) == ["notes.txt"])
        #expect(destination?["state"]?.stringValue == "modified")

        #expect((try? String(contentsOf: notes, encoding: .utf8)) == "mine")
        #expect(!FileManager.default.fileExists(atPath: skill.appendingPathComponent("SKILL.md").path))
    }

    /// `+agent wait --state` takes every agent state TerminalCore's phases
    /// fixture names, one at a time or all at once, and nothing else: the
    /// command's names are the protocol's. A name it takes gets as far as
    /// asking the app, which here has no agent integration.
    @Test func waitTakesEveryAgentStateTheProtocolNames() async throws {
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let workspace = Workspace()
        workspace.surfaceFactory = FakeSurfaceFactory()
        let service = try AutomationService(
            workspace: workspace, paths: temporary.paths,
            configuration: AutomationService.Configuration(
                armed: true, commandExecutable: CommandRun.executable, inheritedPath: "/usr/bin:/bin"
            )
        )
        defer {
            service.stop()
            workspace.terminateAll()
        }
        workspace.newProject()
        let outside = CommandRun.outside(temporary, home: home)
        func wait(_ states: String) async throws -> CommandRun.Result {
            try await CommandRun.run(
                ["+agent", "wait", "--pane", UUID().uuidString, "--state", states, "--timeout", "100"],
                environment: outside
            )
        }

        let phases = try AgentPhaseFixture.load()
        for states in phases.phases + [phases.phases.joined(separator: ",")] {
            let result = try await wait(states)
            #expect(result.status == 1)
            #expect(result.stderr.hasPrefix("terminal: not_available: "), "\(states): \(result.stderr)")
        }
        for states in ["thinking", "idle,thinking", "Idle"] {
            let result = try await wait(states)
            #expect(result.status == 1)
            #expect(result.stderr.contains("--state accepts"), "\(states): \(result.stderr)")
        }
    }

    @Test func outsideAnyPaneWithNoArmedAppTheCommandRefusesAsOnMacOS() async throws {
        let temporary = TemporaryPaths()
        let result = try await CommandRun.run(["+pane", "list"], environment: CommandRun.outside(temporary, home: temporary.root))
        #expect(result.status == 1)
        #expect(result.stderr == "terminal: `terminal` must be run inside a Terminal terminal.\n")

        let help = try await CommandRun.run(["+help"], environment: [:])
        #expect(help.status == 0)
        #expect(help.stdout.hasPrefix("Usage:\n  terminal\n"))
        let paneHelp = try await CommandRun.run(["+pane", "--help"], environment: [:])
        #expect(paneHelp.stdout.contains("terminal +pane wait-output [--pane ID] --contains TEXT [--timeout MS]"))
        let unknown = try await CommandRun.run(["+frobnicate"], environment: [:])
        #expect(unknown.status == 1)
        #expect(unknown.stderr == "terminal: Unknown Terminal command “+frobnicate”. Run `terminal +help`.\n")
    }
}
}

/// Running the built command as its own process.
enum CommandRun {
    struct Result: Sendable {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    /// `terminal-cli` beside the test bundle, as SwiftPM builds them.
    nonisolated static let executable: URL? = {
        guard let test = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") else {
            return nil
        }
        var directory = URL(fileURLWithPath: test).deletingLastPathComponent()
        // Inside an `.xctest` bundle directory on some layouts.
        if directory.pathExtension == "xctest" { directory.deleteLastPathComponent() }
        let candidate = directory.appendingPathComponent("terminal-cli")
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }()

    /// An environment with no pane in it: the test's own XDG directories, a
    /// plain PATH, and nothing of the caller's `TERMINAL_*`.
    static func outside(_ temporary: TemporaryPaths, home: URL) -> [String: String] {
        var environment = temporary.environment
        environment["HOME"] = home.path
        environment["PATH"] = "/usr/bin:/bin"
        environment["LANG"] = "C"
        return environment
    }

    static func run(_ arguments: [String], environment: [String: String], directory: URL? = nil) async throws -> Result {
        let executable = try #require(executable)
        return try await offMain {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            if let directory { process.currentDirectoryURL = directory }
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            process.standardInput = FileHandle.nullDevice
            try process.runWithDefaultSignals()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            let stderr = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Result(
                status: process.terminationStatus,
                stdout: String(decoding: stdout, as: UTF8.self),
                stderr: String(decoding: stderr, as: UTF8.self)
            )
        }
    }

    /// Runs the command and decodes its JSON, failing the test on a
    /// non-zero exit.
    static func json(_ arguments: [String], environment: [String: String]) async throws -> KeroJSONValue {
        let result = try await run(arguments, environment: environment)
        #expect(result.status == 0, "terminal \(arguments.joined(separator: " ")): \(result.stderr)")
        do {
            return try JSONDecoder().decode(KeroJSONValue.self, from: Data(result.stdout.utf8))
        } catch {
            Issue.record("terminal \(arguments.joined(separator: " ")) printed no JSON: \(result.stdout.debugDescription) \(result.stderr.debugDescription)")
            throw error
        }
    }
}
