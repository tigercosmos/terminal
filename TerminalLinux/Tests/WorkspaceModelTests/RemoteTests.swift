//
//  RemoteTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// Following a terminal onto the host it has ssh'd into, short of a real
/// host: which destination Terminal connects with and how, where its
/// control sockets go, the remote root, the checksum a remote save checks,
/// and files and comparisons going disconnected. The real ssh round trips
/// are the shell check's (`ShellCheck+Remote.swift`), against a private
/// server.
///
/// Serialized: `RemoteConnections` keeps the socket directory for the
/// process, and these tests set it.
@Suite(.serialized)
struct RemoteTests {
    private func parse(_ command: String) -> RemoteShellDestination? {
        parseSSHArguments(command.split(separator: " ").map(String.init))
    }

    /// A destination ssh fails on at once, with no network: the "proxy" is
    /// `false`, and `-F /dev/null` keeps the user's `~/.ssh/config` out.
    private func unreachable() throws -> RemoteShellDestination {
        dropSSHAgentsForTests()
        let parsed = try #require(parseSSHArguments([
            "ssh", "-F", "/dev/null", "-o", "ProxyCommand=/bin/false", "-o", "IdentityFile=/dev/null",
            "-o", "UserKnownHostsFile=/dev/null", "-o", "GlobalKnownHostsFile=/dev/null", "nowhere",
        ]))
        return try #require(RemoteConnections.prepared(parsed))
    }

    // MARK: - The destination Terminal connects with

    @Test func theUsersWayInIsKeptAndTerminalsOptionsGoInFront() throws {
        RemoteConnections.useSocketDirectory(nil)
        let parsed = try #require(parse("ssh -p 2222 -i /k/id -F /k/config -J jump -o ProxyCommand=nc%h -4 me@build"))
        let prepared = try #require(RemoteConnections.prepared(parsed))
        #expect(prepared.destination == "me@build")
        #expect(prepared.host == "build")
        #expect(Array(RemoteConnections.hardening.prefix(8)) == [
            "-o", "ClearAllForwardings=yes", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-o", "PermitLocalCommand=no",
        ])
        #expect(prepared.reachOptions == ["-S", "none"] + RemoteConnections.hardening + [
            "-p", "2222", "-i", "/k/id", "-F", "/k/config", "-J", "jump", "-o", "ProxyCommand=nc%h", "-4",
        ])
        #expect(RemoteConnections.prepared(parsed) == prepared, "the same command gives the same destination")
    }

    /// What would run something here, grant the host something, or turn a
    /// one-shot command into something else is not repeated.
    @Test func optionsThatRunOrGrantSomethingAreDropped() throws {
        RemoteConnections.useSocketDirectory(nil)
        let parsed = try #require(parseSSHArguments([
            "ssh", "-o", "LocalCommand=touch /tmp/x", "-o", "PermitLocalCommand=yes", "-o", "remotecommand tmux",
            "-o", "ForwardAgent=yes", "-o", "LocalForward 8080 localhost:80", "-o", "ControlPath=/tmp/theirs",
            "-o", "RequestTTY=force", "-o", "Port=22", "host",
        ]))
        let prepared = try #require(RemoteConnections.prepared(parsed))
        let userPart = Array(prepared.reachOptions.dropFirst(2 + RemoteConnections.hardening.count))
        #expect(userPart == ["-o", "Port=22"])
    }

    /// `ssh -- -oProxyCommand=…` leaves a destination TerminalCore would put
    /// where ssh reads options: never followed.
    @Test func aDestinationThatReadsAsAnOptionIsRefused() throws {
        let parsed = try #require(parseSSHArguments(["ssh", "--", "-oProxyCommand=touch /tmp/pwned"]))
        #expect(parsed.destination.hasPrefix("-"))
        #expect(RemoteConnections.prepared(parsed) == nil)
        let spaced = try #require(parseSSHArguments(["ssh", "--", "host name"]))
        #expect(RemoteConnections.prepared(spaced) == nil)
        let control = try #require(parseSSHArguments(["ssh", "--", "host\u{1b}]"]))
        #expect(RemoteConnections.prepared(control) == nil)
    }

    @Test func socketsGoInAPrivateDirectory() throws {
        let temporary = TemporaryPaths()
        defer {
            RemoteConnections.useSocketDirectory(nil)
            temporary.remove()
        }
        let directory = temporary.root.appendingPathComponent("ssh")
        #expect(RemoteConnections.useSocketDirectory(directory))
        var info = stat()
        #expect(lstat(directory.path, &info) == 0 && info.st_mode & 0o777 == 0o700)

        let parsed = try #require(parse("ssh -p 2222 build"))
        let prepared = try #require(RemoteConnections.prepared(parsed))
        let path = try #require(RemoteConnections.socketPath(of: prepared))
        #expect(path.hasPrefix(directory.path + "/"))
        #expect(Array(prepared.reachOptions.prefix(6)) == [
            "-S", path, "-o", "ControlMaster=auto", "-o", "ControlPersist=\(RemoteConnections.persistSeconds)",
        ])
        #expect(RemoteConnections.prepared(parse("ssh -p 2223 build")!).flatMap(RemoteConnections.socketPath(of:)) != path,
                "another way in is another master")

        // The user's own master is ridden on, never replaced or closed.
        let theirsParsed = try #require(parse("ssh -S /home/me/.ssh/m build"))
        let theirs = try #require(RemoteConnections.prepared(theirsParsed))
        #expect(RemoteConnections.socketPath(of: theirs) == nil)
        #expect(theirs.reachOptions.filter { $0 == "-S" }.count == 1 && theirs.reachOptions.contains("/home/me/.ssh/m"))
    }

    @Test func aDirectoryOpenToOthersIsClosedAndALinkIsRefused() throws {
        let temporary = TemporaryPaths()
        defer {
            RemoteConnections.useSocketDirectory(nil)
            temporary.remove()
        }
        let open = temporary.root.appendingPathComponent("open")
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: false)
        chmod(open.path, 0o755)
        #expect(RemoteConnections.useSocketDirectory(open))
        var info = stat()
        #expect(lstat(open.path, &info) == 0 && info.st_mode & 0o777 == 0o700)

        let link = temporary.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: open)
        #expect(!RemoteConnections.useSocketDirectory(link))
        #expect(RemoteConnections.socketDirectory == nil)
        let plain = try #require(parse("ssh build"))
        let prepared = try #require(RemoteConnections.prepared(plain))
        #expect(Array(prepared.reachOptions.prefix(2)) == ["-S", "none"], "no private directory, no multiplexing")
    }

    // MARK: - The session

    /// The ssh process decides the destination; OSC 7 only the directory,
    /// and only when it names that destination.
    @Test func theRemoteRootIsTheShellsReportForThatHostOnly() async throws {
        RemoteConnections.useSocketDirectory(nil)
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 11
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "-F", "/dev/null", "build.example"]) }
        session.resolveSSHConnection = { _ in nil }
        let destination = try #require(session.remoteDestination)
        #expect(destination.destination == "build.example")

        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv/app", host: "build", isLocal: false)))
        #expect(session.remoteRoot(on: destination) == .loginDirectory, "the login directory until the first answer")
        let revision = session.remoteLocationRevision
        try #require(await poll(timeout: 5, every: .milliseconds(20)) { session.remoteLocationRevision != revision })
        #expect(session.remoteRoot(on: destination) == .located("/srv/app"))
        #expect(session.workingDirectory == nil, "and never this machine's directory")
    }

    @Test func noReportAndNoConnectionIsTheLoginDirectory() async throws {
        RemoteConnections.useSocketDirectory(nil)
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 11
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "-F", "/dev/null", "far"]) }
        session.resolveSSHConnection = { _ in nil }
        let destination = try #require(session.remoteDestination)
        _ = session.remoteRoot(on: destination)
        try #require(await poll(timeout: 5, every: .milliseconds(20)) { !session.isLocatingRemote && session.remoteLocation != nil })
        #expect(session.remoteRoot(on: destination) == .loginDirectory)
    }

    /// An ssh the panels refuse to follow is still ssh in front: its OSC 7
    /// is not taken for this machine's directory.
    @Test func aRefusedDestinationStillKeepsReportsRemote() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 11
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "--", "-oProxyCommand=x"]) }
        #expect(session.remoteDestination == nil)
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/etc", host: "far", isLocal: false)))
        #expect(session.workingDirectory == nil)
        #expect(session.remoteHost == "far")
    }

    // MARK: - Where a printed path is

    /// The context menu's question. Outside ssh: this machine, from the
    /// directory a Ctrl-click uses. Inside ssh: the host, from the remote
    /// shell's directory once it is established — never this machine's —
    /// and nothing to resolve against before then.
    @Test func aPrintedPathIsOnTheHostTheForegroundSSHIsOn() async throws {
        RemoteConnections.useSocketDirectory(nil)
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 10
        #expect(session.linkLocation == .local(directory: session.linkBaseDirectory))

        surface.foregroundPID = 11
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "-F", "/dev/null", "build.example"]) }
        session.resolveSSHConnection = { _ in nil }
        let destination = try #require(session.remoteDestination)
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv/app", host: "build", isLocal: false)))
        let revision = session.remoteLocationRevision
        // Asking is what starts the enquiry, as the panels' asking does.
        #expect(session.linkLocation == .remote(destination, directory: nil), "not yet established")
        try #require(await poll(timeout: 5, every: .milliseconds(20)) { session.remoteLocationRevision != revision })
        #expect(session.linkLocation == .remote(destination, directory: "/srv/app"))

        // Left for another program here — this test's own process, which is
        // certainly no ssh: this machine again.
        session.resolveRemoteDestination = { _ in nil }
        surface.foregroundPID = getpid()
        if case .local = session.linkLocation {} else {
            Issue.record("a non-ssh foreground job is this machine's: \(session.linkLocation)")
        }
    }

    /// An ssh Terminal will not connect through is still ssh: what it
    /// prints is the far side's, so no path of it is this machine's either.
    @Test func aPathPrintedInARefusedSSHIsOnNoMachineTerminalReaches() throws {
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 11
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "--", "-oProxyCommand=x"]) }
        #expect(session.remoteDestination == nil)
        #expect(session.linkLocation == .unreachableHost)
    }

    /// Every running terminal by session, with its destination when it is
    /// in ssh and none when it is not; an ended one is left out. The live
    /// destinations are made of the same reads.
    @Test func destinationsBySessionNameEachRunningTerminal() throws {
        RemoteConnections.useSocketDirectory(nil)
        let (workspace, factory) = makeWorkspace()
        let project = workspace.projects[0]
        let local = try #require(project.selectedSession)
        let remote = project.newSession()
        let ended = project.newSession()
        for session in [local, remote, ended] {
            let surface = try #require(factory.surface(for: session))
            surface.childPID = 10
            surface.foregroundPID = session === local ? 10 : 11
        }
        remote.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "-F", "/dev/null", "build.example"]) }
        ended.resolveRemoteDestination = remote.resolveRemoteDestination
        let destination = try #require(remote.remoteDestination)
        #expect(ended.remoteDestination == destination)
        ended.terminate()

        let destinations = workspace.remoteDestinationsBySession
        #expect(Set(destinations.keys) == [local.id, remote.id])
        #expect(destinations[local.id] == .some(nil), "a terminal outside ssh is listed, with no destination")
        #expect(destinations[remote.id] == destination)
        #expect(workspace.liveRemoteDestinations == [destination])
    }

    /// What `~` on a host stands for needs an answer from it: none from a
    /// host that cannot be reached.
    @Test func aHostThatDoesNotAnswerNamesNoHome() async throws {
        RemoteConnections.useSocketDirectory(nil)
        let destination = try unreachable()
        let home = await Task.detached { TerminalSession.hostHome(on: destination) }.value
        #expect(home == nil)
    }

    // MARK: - The checksum a remote save checks

    @Test func theChecksumIsPOSIXCksums() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/cksum") else { return }
        var random = SystemRandomNumberGenerator()
        let samples: [Data] = [
            Data(), Data("hello\n".utf8), Data("a".utf8),
            Data((0..<300).map { _ in UInt8.random(in: 0...255, using: &random) }),
            Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
        ]
        for sample in samples {
            #expect(RemoteDocumentIO.checksum(sample) == cksum(sample), "for \(sample.count) bytes")
        }
    }

    private func cksum(_ data: Data) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/cksum")
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try? process.runWithDefaultSignals()
        input.fileHandleForWriting.write(data)
        try? input.fileHandleForWriting.close()
        let answer = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Unreachable and disconnected

    /// `BatchMode` and a host ssh cannot reach: the read fails at once, with
    /// ssh's own words, and nothing is left writable.
    @Test func anUnreachableHostFailsFastAndSaysSo() async throws {
        let document = FileDocument(path: "/srv/notes.txt", location: .remote(try unreachable()))
        let started = Date()
        document.loadIfNeeded()
        try #require(await poll(timeout: 10, every: .milliseconds(20)) {
            if case .unavailable(let reason) = document.content { return reason != String(localized: "Loading…") }
            return false
        })
        #expect(Date().timeIntervalSince(started) < 8)
        guard case .unavailable(let reason) = document.content else { throw Unexpected() }
        #expect(!reason.isEmpty && !reason.unicodeScalars.contains { $0.properties.generalCategory == .control })
        #expect(document.isReadOnly)
    }

    @Test func aRemoteFileGoesReadOnlyWhenItsConnectionGoes() throws {
        let destination = try unreachable()
        let (workspace, _) = makeWorkspace()
        let file = try #require(workspace.openFile(.remote(path: "/srv/notes.txt", destination: destination)))
        workspace.updateRemoteConnections(live: [])
        #expect(file.document.isDisconnected && file.isReadOnly)
        guard case .unavailable(let reason) = file.document.content else { throw Unexpected() }
        #expect(reason == FileDocument.connectionLostMessage(host: "nowhere"))
        #expect(!file.document.save() || !file.isDirty, "nothing to write, and no way to")

        workspace.updateRemoteConnections(live: [destination])
        #expect(!file.document.isDisconnected)
        #expect(workspace.hasRemoteContent)
    }

    @Test func aRemoteComparisonIsReadOnlyAndGoesDisconnected() throws {
        let destination = try unreachable()
        let compare = CompareTab(repository: GitDirectory("/srv/repo", on: destination), path: "a.txt", sides: .unstaged)
        #expect(!compare.isEditable, "edited in an editor tab, not here")
        compare.setConnected(false)
        #expect(compare.isDisconnected && !compare.canBlame(.new))
        #expect(compare.error == CompareTab.connectionLostMessage(host: "nowhere"), "never loaded: says why in its place")
        #expect(compare.reload() == nil)
        let local = CompareTab(repository: GitDirectory("/srv/repo"), path: "a.txt", sides: .unstaged)
        local.setConnected(false)
        #expect(!local.isDisconnected, "a comparison here has no connection to lose")
    }
}

private struct Unexpected: Error {}
