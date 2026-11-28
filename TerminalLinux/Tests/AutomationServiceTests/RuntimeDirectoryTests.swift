//
//  RuntimeDirectoryTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AutomationService

/// The runtime directory, the stale-entry sweep, the driver bridge, and the
/// environment a pane's shell is given.
struct RuntimeDirectoryTests {
    @Test func entryNamesAreParsedStrictly() {
        #expect(AutomationRuntimeDirectory.entry(named: "automation-42.sock")?.pid == 42)
        #expect(AutomationRuntimeDirectory.entry(named: "automation-42.json")?.kind == .bridge)
        #expect(AutomationRuntimeDirectory.entry(named: "bin-7")?.kind == .bin)
        for name in ["automation-.sock", "automation-4x2.sock", "automation--1.sock", "automation-0.sock",
                     "automation-42.sock.bak", "bin-", "bin-7/terminal", "other.sock", "automation-٤٢.sock"] {
            #expect(AutomationRuntimeDirectory.entry(named: name) == nil, "\(name)")
        }
    }

    @Test func theDirectoryIsMadePrivateAndAnOpenOneIsClosed() throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        #expect(mode(of: directory.url.path) == 0o700)
        #expect(directory.isPrivate())

        chmod(directory.url.path, 0o755)
        #expect(!directory.isPrivate())
        try directory.prepare()
        #expect(mode(of: directory.url.path) == 0o700)
    }

    @Test func aPlantedLinkOrFileIsRefused() throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        let elsewhere = temporary.root.appendingPathComponent("elsewhere").path
        mkdir(temporary.root.appendingPathComponent("run").path, 0o700)
        mkdir(elsewhere, 0o700)
        symlink(elsewhere, directory.url.path)
        #expect(throws: AutomationError.self) { try directory.prepare() }
        #expect(!directory.isPrivate())

        let other = TemporaryPaths()
        let plain = AutomationRuntimeDirectory.location(paths: other.paths)
        mkdir(other.root.appendingPathComponent("run").path, 0o700)
        touch(plain.url.path)
        #expect(throws: AutomationError.self) { try plain.prepare() }
    }

    @Test func withNoRuntimeDirectoryItFallsBackToAPrivateTmpDirectory() {
        let paths = AppPaths(environment: [:], home: "/nonexistent")
        #expect(AutomationRuntimeDirectory.location(paths: paths, uid: 1234).url.path == "/tmp/terminal-1234")
    }

    @Test func staleEntriesOfDeadProcessesGoByNameAndKind() throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let base = directory.url.path

        // A dead instance's socket, bridge and command link.
        try bindAndAbandon("\(base)/automation-\(deadPID).sock")
        touch("\(base)/automation-\(deadPID).json", Data("{}".utf8))
        mkdir("\(base)/bin-\(deadPID)", 0o700)
        symlink("/bin/true", "\(base)/bin-\(deadPID)/terminal")
        // What must stay: a live process's entries, names this scheme does
        // not make, and a dead name whose file is the wrong kind.
        let parent = getppid()
        touch("\(base)/automation-\(parent).json")
        touch("\(base)/automation-12x.sock")
        touch("\(base)/notes.txt")
        touch("\(base)/automation-\(deadPID - 1).sock")
        mkdir("\(base)/bin-\(deadPID - 2)", 0o700)
        touch("\(base)/bin-\(deadPID - 2)/mine")

        let removed = Set(directory.removeStaleEntries())
        #expect(removed == [
            "\(base)/automation-\(deadPID).sock", "\(base)/automation-\(deadPID).json",
            "\(base)/bin-\(deadPID)/terminal", "\(base)/bin-\(deadPID)",
        ])
        let left = Set((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [])
        #expect(left == [
            "automation-\(parent).json", "automation-12x.sock", "notes.txt",
            "automation-\(deadPID - 1).sock", "bin-\(deadPID - 2)",
        ])
        #expect(FileManager.default.fileExists(atPath: "/bin/true"))
    }

    // MARK: - The pane environment

    @Test func eachShellGetsTheMacOSVariablesAndItsOwnCapability() throws {
        let command = URL(fileURLWithPath: "/bin/true")
        let fixture = try ServiceFixture(commandExecutable: command)
        defer { fixture.tearDown() }
        let project = fixture.workspace.newProject()
        let first = project.sessions[0]
        let second = project.newSession()
        let environment = fixture.environment(of: first)

        #expect(environment[AutomationEnvironment.cliState] == fixture.service.socketPath)
        #expect(environment[AutomationEnvironment.agentAutomationSocket] == fixture.service.socketPath)
        #expect(environment[AutomationEnvironment.cliBundle] == AppPaths.applicationID)
        #expect(environment[AutomationEnvironment.agentAutomation] == "1")
        #expect(environment[AutomationEnvironment.agentAutomationHelp] == "terminal +agent explain")
        #expect(environment[AutomationEnvironment.sessionID] == first.id.uuidString)
        let token = try #require(environment[AutomationEnvironment.agentAutomationToken])
        #expect(token.count == 64)
        #expect(token != environment[AutomationEnvironment.cliToken])
        #expect(fixture.environment(of: second)[AutomationEnvironment.agentAutomationToken] != token)
        #expect(fixture.environment(of: second)[AutomationEnvironment.cliToken]
            == environment[AutomationEnvironment.cliToken])
        // Nothing of the driver in an unarmed app.
        #expect(environment[AutomationEnvironment.armed] == nil)
        #expect(fixture.service.bridgeURL == nil)

        // `terminal` first on PATH, as a link to the command.
        let bin = try #require(fixture.service.commandDirectory)
        #expect(environment["PATH"] == "\(bin.path):/usr/bin:/bin")
        let link = bin.appendingPathComponent("terminal").path
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "/bin/true")

        // And the launch plan the pane runs carries all of it.
        let plan = first.prepareLaunch(TerminalLaunchOptions(cliEnvironment: environment))
        #expect(plan.environment[AutomationEnvironment.agentAutomationToken] == token)
        #expect(plan.pathOverride == "\(bin.path):/usr/bin:/bin")

        fixture.service.stop()
        #expect(AutomationRuntimeDirectory.fileType(link) == nil)
        #expect(AutomationRuntimeDirectory.fileType(bin.path) == nil)
        #expect(fixture.service.terminalEnvironment(for: first).isEmpty)
    }

    /// A `bin-<pid>` already there that others could write is not put on
    /// any pane's `PATH`: the panes run without the link rather than trust
    /// what is in it.
    @Test func anOpenCommandDirectoryIsNotUsed() throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let bin = directory.binDirectory(pid: getpid())
        #expect(mkdir(bin.path, 0o700) == 0)
        chmod(bin.path, 0o777)
        let workspace = Workspace()
        let service = try AutomationService(
            workspace: workspace, paths: temporary.paths,
            configuration: AutomationService.Configuration(
                armed: false, commandExecutable: URL(fileURLWithPath: "/bin/true"), inheritedPath: "/usr/bin:/bin"
            )
        )
        defer { service.stop() }
        #expect(service.commandDirectory == nil)
        #expect(AutomationRuntimeDirectory.fileType(bin.appendingPathComponent("terminal").path) == nil)
        #expect(service.terminalEnvironment(for: TerminalSession())["PATH"] == nil)
        chmod(bin.path, 0o700)
    }

    /// Pane capabilities are found by comparing each grant, as every
    /// secret is: the right one resolves among many, a near miss does not.
    @Test func aCapabilityIsFoundAmongManyAndANearMissIsNot() throws {
        let capabilities = AutomationCapabilities(armed: false)
        let sessions = (0..<20).map { _ in TerminalSession() }
        let tokens = sessions.map { capabilities.issue(for: $0) }
        guard case .terminal(let found)? = capabilities.caller(token: tokens[7], terminalID: sessions[7].id.uuidString)
        else {
            Issue.record("the seventh capability did not resolve")
            return
        }
        #expect(found === sessions[7])
        let nearMiss = String(tokens[7].dropLast()) + (tokens[7].last == "0" ? "1" : "0")
        #expect(capabilities.caller(token: nearMiss, terminalID: sessions[7].id.uuidString) == nil)
        #expect(capabilities.caller(token: tokens[7], terminalID: sessions[8].id.uuidString) == nil)
    }

    @Test func anArmedBuildWritesAPrivateBridgeAndDisarmsItsShells() throws {
        let fixture = try ServiceFixture(armed: true)
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        #expect(fixture.environment(of: session)[AutomationEnvironment.armed] == "")

        let url = try #require(fixture.service.bridgeURL)
        #expect(mode(of: url.path) == 0o600)
        let bridge = try #require(AutomationBridge.read(at: url))
        #expect(bridge.pid == getpid())
        #expect(bridge.socket == fixture.service.socketPath)
        #expect(bridge.token == fixture.service.capabilities.driverSecret)

        // Found from outside any pane, with only the XDG variables.
        let found = AutomationBridge.discover(environment: fixture.temporary.environment)
        #expect(found == .success(bridge))
        var chosen = fixture.temporary.environment
        chosen[AutomationEnvironment.instance] = "\(getpid())"
        #expect(AutomationBridge.discover(environment: chosen) == .success(bridge))
        chosen[AutomationEnvironment.instance] = "\(deadPID)"
        #expect(AutomationBridge.discover(environment: chosen) == .failure(.none))

        // A bridge others could read is not trusted.
        chmod(url.path, 0o644)
        #expect(AutomationBridge.read(at: url) == nil)
        chmod(url.path, 0o600)

        fixture.service.stop()
        #expect(AutomationRuntimeDirectory.fileType(url.path) == nil)
        #expect(AutomationBridge.discover(environment: fixture.temporary.environment) == .failure(.none))
    }

    @Test func secretsCompareByValue() {
        let secret = AutomationCapabilities.makeSecret()
        #expect(secret.count == 64)
        #expect(secret.allSatisfy { $0.isHexDigit })
        #expect(AutomationCapabilities.equal(secret, String(secret)))
        #expect(!AutomationCapabilities.equal(secret, String(secret.dropLast()) + "g"))
        #expect(!AutomationCapabilities.equal(secret, secret + "0"))
        #expect(AutomationCapabilities.makeSecret() != secret)
    }
}

/// Leaves a socket file at `path` with nothing listening on it — what a
/// crashed instance leaves.
func bindAndAbandon(_ path: String) throws {
    let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    var address = try AutomationSocketServer.address(for: path)
    let bound = withUnsafePointer(to: &address.value) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, address.length) }
    }
    close(descriptor)
    #expect(bound == 0)
}

/// Creates the file at `path` with `contents`.
func touch(_ path: String, _ contents: Data = Data()) {
    #expect(FileManager.default.createFile(atPath: path, contents: contents))
}
