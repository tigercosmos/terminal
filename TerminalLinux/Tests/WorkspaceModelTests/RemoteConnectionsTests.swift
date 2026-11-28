//
//  RemoteConnectionsTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import HeldProcesses
import TerminalCore
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// Who owns a control socket, and when Terminal's connections end — with
/// the real `/usr/bin/ssh -O check` and `-O exit` talking to a listening
/// socket that stands in for a master, so nothing reaches the network.
/// Nothing a test makes is deleted: each works in a fresh directory, left
/// behind, and ends only the processes it started itself, by their PIDs.
///
/// Part of `RemoteTests`, which is serialized for `RemoteConnections`.
extension RemoteTests {
    /// A Unix socket listening where a master would, speaking as much of
    /// ssh's multiplexing protocol (PROTOCOL.mux) as `ssh -O check` and
    /// `ssh -O exit` use: the hello, then one request. `answering: false` is
    /// a master too wedged to reply: connections wait in the backlog, never
    /// taken. `reportedPID` is what it tells `-O check` it is; nil hangs up.
    /// `exits: false` takes an exit request and never answers it.
    private nonisolated final class FakeMaster: @unchecked Sendable {
        let descriptor: Int32
        private let reportedPID: pid_t?
        private let exits: Bool
        private let lock = NSLock()
        private var exitRequests = 0
        private var checkRequests = 0
        /// Exit requests left unanswered, open until the master goes.
        private var unanswered: [Int32] = []

        init(at path: String, answering: Bool = true, reportedPID: pid_t? = nil, exits: Bool = true) throws {
            self.reportedPID = reportedPID
            self.exits = exits
            descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: bytes.prefix(raw.count - 1))
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, listen(descriptor, 16) == 0 else { throw ConnectionTestFailure() }
            guard answering else { return }
            let listener = descriptor
            Thread.detachNewThread { [weak self] in
                while true {
                    var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                    let polled = Glibc.poll(&ready, 1, 100)
                    guard let master = self else { return }
                    guard polled > 0 else { continue }
                    guard ready.revents & Int16(POLLIN) != 0 else { return }
                    let connection = accept(listener, nil, nil)
                    if connection >= 0 { master.serve(connection) }
                }
            }
        }

        /// How many `-O exit` it was sent, and `-O check`.
        var exitsAsked: Int { lock.withLock { exitRequests } }
        var checksAsked: Int { lock.withLock { checkRequests } }

        private func serve(_ connection: Int32) {
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            // MUX_MSG_HELLO, version 4, no extensions; then the client's.
            guard send([0x0000_0001, 4], on: connection), receive(connection) != nil,
                  let request = receive(connection), request.count >= 2
            else {
                Glibc.close(connection)
                return
            }
            switch request[0] {
            case 0x1000_0004:  // MUX_C_ALIVE_CHECK → MUX_S_ALIVE
                lock.withLock { checkRequests += 1 }
                if let reportedPID { _ = send([0x8000_0005, request[1], UInt32(reportedPID)], on: connection) }
            case 0x1000_0005:  // MUX_C_TERMINATE → MUX_S_OK
                lock.withLock { exitRequests += 1 }
                guard exits else { return lock.withLock { unanswered.append(connection) } }
                _ = send([0x8000_0001, request[1]], on: connection)
            default:
                break
            }
            Glibc.close(connection)
        }

        /// One packet of big-endian words, after its length.
        private func send(_ words: [UInt32], on connection: Int32) -> Bool {
            let payload = words.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * $0)) } }
            let packet = (0..<4).map { UInt8(truncatingIfNeeded: UInt32(payload.count) >> (24 - 8 * $0)) } + payload
            // MSG_NOSIGNAL: a client that has hung up — `isListening`'s
            // probe does at once — must not take the test process with a
            // SIGPIPE, which this process does not ignore.
            return packet.withUnsafeBytes {
                Glibc.send(connection, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL))
            } == packet.count
        }

        /// One packet's payload as big-endian words, nil on a short read.
        private func receive(_ connection: Int32) -> [UInt32]? {
            func read(_ count: Int) -> [UInt8]? {
                var bytes = [UInt8](repeating: 0, count: count)
                var done = 0
                while done < count {
                    let got = bytes.withUnsafeMutableBytes { Glibc.read(connection, $0.baseAddress! + done, count - done) }
                    guard got > 0 else { return nil }
                    done += got
                }
                return bytes
            }
            func words(_ bytes: [UInt8]) -> [UInt32] {
                stride(from: 0, to: bytes.count - bytes.count % 4, by: 4).map { index in
                    bytes[index..<index + 4].reduce(0) { $0 << 8 | UInt32($1) }
                }
            }
            guard let header = read(4), let length = words(header).first, length <= 4096,
                  let payload = read(Int(length))
            else { return nil }
            return words(payload)
        }

        deinit {
            close(descriptor)
            for connection in unanswered { close(connection) }
        }
    }

    /// A socket directory of its own, short enough for `sun_path`.
    private func socketDirectory() throws -> URL {
        dropSSHAgentsForTests()
        let directory = ScratchDirectory.make(prefix: "rc").appendingPathComponent("ssh")
        #expect(RemoteConnections.useSocketDirectory(directory))
        return directory
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    private func build(_ extra: [String] = []) throws -> RemoteShellDestination {
        let parsed = try #require(parseSSHArguments(["ssh", "-F", "/dev/null"] + extra + ["build"]))
        return try #require(RemoteConnections.prepared(parsed))
    }

    private func waitFor(_ seconds: Double = 5, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await pause(0.05) }
        return condition()
    }

    // MARK: - Ownership

    /// Back on the same host before the old master's close ran: the close
    /// was for the old owner, and the new master is left alone.
    @Test func aCloseIssuedBeforeTheHostWasReenteredIsNotCarriedOut() async throws {
        defer { RemoteConnections.useSocketDirectory(nil) }
        _ = try socketDirectory()
        let destination = try build()
        let path = try #require(RemoteConnections.socketPath(of: destination))
        let master = try FakeMaster(at: path)

        RemoteConnections.closeSockets(keeping: [])
        // In the same turn, before the close could run: the pane is back.
        #expect(try build() == destination)
        try await pause(1.5)
        #expect(master.exitsAsked == 0, "the new owner's master was not asked to exit")

        // Leaving for real does close it.
        RemoteConnections.closeSockets(keeping: [])
        #expect(try await waitFor { master.exitsAsked >= 1 })
    }

    /// The pane is back on the host while the close is already on its way,
    /// off the main actor, past where the sweep decided on it: asked again
    /// the moment ssh would start, the close is not carried out.
    @Test func aPaneBackWhileTheCloseIsOnItsWayKeepsItsMaster() async throws {
        let paused = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        defer {
            RemoteConnections.pauseBeforeClose = { _ in }
            RemoteConnections.useSocketDirectory(nil)
        }
        _ = try socketDirectory()
        let destination = try build(["-p", "2250"])
        let path = try #require(RemoteConnections.socketPath(of: destination))
        let master = try FakeMaster(at: path)
        RemoteConnections.pauseBeforeClose = { closing in
            guard closing == path else { return }
            paused.signal()
            _ = resume.wait(timeout: .now() + 5)
        }

        RemoteConnections.closeSockets(keeping: [])
        let reached = await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: paused.wait(timeout: .now() + 5) == .success) }
        }
        try #require(reached, "the close reached its pause")
        #expect(try build(["-p", "2250"]) == destination)
        resume.signal()
        try await pause(1.5)
        #expect(master.exitsAsked == 0, "the stale close ended the returning pane's master")
    }

    /// A request on its way when the pane left can become a master after
    /// the close: the next sweep closes it.
    @Test func aMasterThatAppearsAfterTheCloseIsSweptUp() async throws {
        defer { RemoteConnections.useSocketDirectory(nil) }
        _ = try socketDirectory()
        let destination = try build(["-p", "2200"])
        let path = try #require(RemoteConnections.socketPath(of: destination))
        RemoteConnections.closeSockets(keeping: [])
        try await pause(0.3)
        // The late request's master.
        let master = try FakeMaster(at: path)
        RemoteConnections.closeSockets(keeping: [])
        #expect(try await waitFor { master.exitsAsked >= 1 }, "closed within a tick of appearing")
        // A path a terminal is on is never swept.
        _ = try build(["-p", "2200"])
        let before = master.exitsAsked
        RemoteConnections.closeSockets(keeping: [destination])
        try await pause(1.5)
        #expect(master.exitsAsked == before)
    }

    // MARK: - Quitting

    /// A copy of `/bin/sh` named `ssh`, which waits on a `sleep 120` of its
    /// own until it
    /// is signalled: an ssh process as `/proc` sees one — its executable
    /// `…/ssh` — with whatever arguments it is given after the script.
    private func fakeSSH(in directory: URL) throws -> String {
        let bin = directory.deletingLastPathComponent().appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fakeSSH = bin.appendingPathComponent("ssh").path
        if !FileManager.default.fileExists(atPath: fakeSSH) {
            // The shell itself, not `/bin/sh`'s link to it: a copied link
            // would point at a `dash` beside it that is not there.
            let shell = URL(fileURLWithPath: "/bin/sh").resolvingSymlinksInPath().path
            try FileManager.default.copyItem(atPath: shell, toPath: fakeSSH)
        }
        return fakeSSH
    }

    /// Starts `program` with `arguments` — `arguments[0]` its name —
    /// through the signal helper, in a session of its own when
    /// `ownSession`, as a pane's processes are.
    private func spawn(_ program: String, _ arguments: [String], ownSession: Bool = false) throws -> pid_t {
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // POSIX_SPAWN_SETSID, a GNU flag Swift's Glibc does not show.
        if ownSession { posix_spawnattr_setflags(&attributes, Int16(0x80)) }
        // Its standard streams are /dev/null, never this process's: a child
        // still holding the test runner's output would keep `swift test`
        // reading it for as long as the child lives.
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor: Int32 in [0, 1, 2] {
            posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", descriptor == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        var pid: pid_t = 0
        let words: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        try #require(ChildProcessSignals.posixSpawn(
            &pid, program, fileActions: &actions, attributes: &attributes, arguments: words, environment: environ
        ) == 0)
        return pid
    }

    /// Running, and not a zombie.
    private func isRunning(_ pid: pid_t) -> Bool {
        guard let state = LinuxProcessTable().status(of: pid)?.state else { return false }
        return state != "Z" && state != "X"
    }

    /// A fixture this test started, held by its pidfd from the moment it
    /// is known — checked to be the fake ssh, with its start time — so the
    /// test can end it on every way out, a failed expectation included, and
    /// never reach a process that got its PID later.
    private func hold(_ pid: pid_t, running program: String) throws -> HeldProcess {
        let table = LinuxProcessTable()
        return try #require(HeldProcess(pid) { pid in
            table.status(of: pid)?.startTicks != nil && table.executablePath(of: pid) == program
        }, "fixture \(pid) is not \(program)")
    }

    /// Ends a fixture through its pidfd, and reaps it if it is this test's
    /// own child.
    private func end(_ fixture: HeldProcess) {
        fixture.signal(SIGKILL)
        // Not this process's child, the wait fails at once with ECHILD.
        var status: Int32 = 0
        waitpid(fixture.pid, &status, 0)
    }

    /// Quitting takes a bounded time however many masters are wedged, and
    /// ends whatever of Terminal's ssh is still running at the deadline —
    /// a request of its own still connecting, a master that said which
    /// process it is but will not exit — and nothing else: not an ssh in a
    /// pane's session, nor one the user started, that names the same socket.
    @Test func quittingIsBoundedAndEndsOnlyTerminalsOwnSSH() async throws {
        defer { RemoteConnections.useSocketDirectory(nil) }
        let directory = try socketDirectory()
        var masters: [FakeMaster] = []
        var paths: [String] = []
        for port in ["2301", "2302", "2303"] {
            let path = try #require(RemoteConnections.socketPath(of: try build(["-p", port])))
            masters.append(try FakeMaster(at: path, answering: false))
            paths.append(path)
        }
        let ssh = try fakeSSH(in: directory)
        // Bounded, so that even a test process that dies before its
        // `defer`s leaves nothing running past two minutes.
        let block = "sleep 120 & wait"

        // A master that answers `-O check` as the process titled the way a
        // master titles itself, and takes `-O exit` without going. No `-S`
        // among its arguments, as a master has none after retitling: only
        // its answer over the socket can make it known.
        let wedgedPath = try #require(RemoteConnections.socketPath(of: try build(["-p", "2304"])))
        let wedged = try spawn(ssh, ["ssh: \(wedgedPath) [mux]", "-c", block])
        let heldWedged = try hold(wedged, running: ssh)
        defer { end(heldWedged) }
        masters.append(try FakeMaster(at: wedgedPath, reportedPID: wedged, exits: false))

        // Terminal's own request still connecting: its child, in its
        // session, with the socket as its `-S`.
        let request = try spawn(ssh, ["ssh", "-c", block, "-S", paths[0]])
        let heldRequest = try hold(request, running: ssh)
        defer { end(heldRequest) }
        // The same arguments in a pane's session: the user's.
        let inPane = try spawn(ssh, ["ssh", "-c", block, "-S", paths[0]], ownSession: true)
        let heldInPane = try hold(inPane, running: ssh)
        defer { end(heldInPane) }
        // And the same, started by the user outside Terminal: not its child.
        // Through a shell that exits at once and leaves it to the system;
        // not `Process`, whose wait on Linux lasts as long as any descendant.
        let record = paths[0] + ".outside"
        let launcher = try spawn("/bin/sh", [
            "sh", "-c", "\"$0\" -c '\(block)' -S \"$1\" </dev/null >/dev/null 2>&1 & echo $! > \"$2\"",
            ssh, paths[0], record,
        ])
        var launched: Int32 = 0
        waitpid(launcher, &launched, 0)
        let outside = try #require(Int32(try String(contentsOfFile: record, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        let heldOutside = try hold(outside, running: ssh)
        defer { end(heldOutside) }
        #expect(try await waitFor { [request, inPane, outside].allSatisfy(isRunning) })

        let started = Date()
        RemoteConnections.closeAll()
        #expect(Date().timeIntervalSince(started) < RemoteConnections.quitTimeout + 1.5,
                "one bound for everything, not three seconds a master")
        #expect(masters.last?.checksAsked ?? 0 >= 1, "the master was asked which process it is")
        #expect(try await waitFor(2) { !isRunning(request) }, "the request still connecting was ended")
        #expect(try await waitFor(2) { !isRunning(wedged) }, "the master that would not exit was ended")
        #expect(isRunning(inPane), "an ssh in a pane's session was signalled")
        #expect(isRunning(outside), "an ssh the user started was signalled")
        _ = masters
    }

    /// A socket a crashed master left behind, nothing listening on it, is
    /// not what quitting waits for; one a master listens on — answering, or
    /// too wedged to take the connection from its backlog — is.
    @Test func onlyASocketSomethingListensOnHoldsUpQuitting() throws {
        defer { RemoteConnections.useSocketDirectory(nil) }
        _ = try socketDirectory()
        let stale = try #require(RemoteConnections.socketPath(of: try build(["-p", "2320"])))
        do { _ = try FakeMaster(at: stale, answering: false) }
        #expect(FileManager.default.fileExists(atPath: stale), "the socket file is still there")
        #expect(!RemoteConnections.isListening(stale))

        let answering = try #require(RemoteConnections.socketPath(of: try build(["-p", "2321"])))
        let wedged = try #require(RemoteConnections.socketPath(of: try build(["-p", "2322"])))
        let masters = [try FakeMaster(at: answering), try FakeMaster(at: wedged, answering: false)]
        #expect(RemoteConnections.isListening(answering))
        #expect(RemoteConnections.isListening(wedged))
        _ = masters
    }

    /// What `-O check` says is taken only from a master for that very
    /// socket: a process with another title — anything that is not
    /// `ssh: <path> [mux]` — is not held, and so never signalled.
    @Test func aMasterIsHeldOnlyIfItIsTheSocketsMaster() async throws {
        defer { RemoteConnections.useSocketDirectory(nil) }
        let directory = try socketDirectory()
        let ssh = try fakeSSH(in: directory)
        let destination = try build(["-p", "2310"])
        let path = try #require(RemoteConnections.socketPath(of: destination))
        let impostor = try spawn(ssh, ["ssh", "-c", "sleep 120 & wait", "-S", path])
        let heldImpostor = try hold(impostor, running: ssh)
        defer { end(heldImpostor) }
        let master = try FakeMaster(at: path, reportedPID: impostor)

        let learned = RemoteConnections.learnMaster(at: path, for: destination, until: Date().addingTimeInterval(5))
        #expect(master.checksAsked == 1, "the real ssh -O check reached the fake master")
        #expect(learned == nil)
        #expect(RemoteConnections.masters.masters(for: [path]).isEmpty)
        // Asked once per socket file, not on every tick.
        #expect(RemoteConnections.learnMaster(at: path, for: destination, until: Date().addingTimeInterval(5)) == nil)
        #expect(master.checksAsked == 1)
    }

    @Test func theMasterPIDIsReadFromCheck() {
        #expect(RemoteConnections.masterPID(inCheckOutput: "Master running (pid=4242)\r\n") == 4242)
        #expect(RemoteConnections.masterPID(inCheckOutput: "Control socket connect(/x): No such file or directory\r\n") == nil)
        #expect(RemoteConnections.masterPID(inCheckOutput: "Master running (pid=)") == nil)
    }

    // MARK: - Options

    @Test func safeSessionSettingsGoInFrontWhereThisSshKnowsThem() {
        let old = RemoteConnections.hardening(forVersion: (7, 4))
        #expect(!old.contains("RemoteCommand=none") && !old.contains("SessionType=default"))
        let middle = RemoteConnections.hardening(forVersion: (8, 2))
        #expect(middle.contains("RemoteCommand=none") && !middle.contains("StdinNull=no"))
        let current = RemoteConnections.hardening(forVersion: (8, 9))
        for setting in ["RemoteCommand=none", "SessionType=default", "StdinNull=no", "ForkAfterAuthentication=no"] {
            #expect(current.contains(setting))
        }
        #expect(RemoteConnections.hardening(forVersion: nil) == RemoteConnections.hardening(forVersion: (6, 0)))
        #expect(RemoteConnections.openSSHVersion("OpenSSH_8.9p1 Ubuntu-3ubuntu0.18, OpenSSL 3.0.2 15 Mar 2022")! == (8, 9))
        #expect(RemoteConnections.openSSHVersion("OpenSSH_10.0p2, LibreSSL 3.3.6")! == (10, 0))
        #expect(RemoteConnections.openSSHVersion("Dropbear") == nil)
    }

    /// An alias whose `ssh_config` turns the session off still runs
    /// Terminal's command: checked against this machine's ssh, with `-G`.
    @Test func anAliasThatTurnsTheSessionOffLosesToTerminalsSettings() throws {
        dropSSHAgentsForTests()
        guard let version = RemoteConnections.clientVersion, version.major * 100 + version.minor >= 807 else { return }
        let directory = ScratchDirectory.make(prefix: "rc-config")
        let config = directory.appendingPathComponent("ssh_config").path
        try Data("Host build\n  SessionType none\n  StdinNull yes\n  ForkAfterAuthentication yes\n  RemoteCommand tmux\n".utf8)
            .write(to: URL(fileURLWithPath: config))
        RemoteConnections.useSocketDirectory(nil)
        let parsed = try #require(parseSSHArguments(["ssh", "-F", config, "build"]))
        let destination = try #require(RemoteConnections.prepared(parsed))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = destination.reachOptions + ["-G", "--", destination.destination]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.runWithDefaultSignals()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let lines = Set(text.split(separator: "\n").map(String.init))
        #expect(lines.contains("sessiontype default") && lines.contains("stdinnull no")
                    && lines.contains("forkafterauthentication no"))
        #expect(!text.contains("remotecommand tmux"))
    }

    // MARK: - The pane's own way of running ssh

    @Test func theUsersDirectoryAndAgentAreCarriedAndNameTheirOwnSocket() throws {
        defer { RemoteConnections.useSocketDirectory(nil) }
        _ = try socketDirectory()
        var parsed = try #require(parseSSHArguments(["ssh", "-F", "./ssh_config", "build"]))
        parsed.workingDirectory = "/work/a"
        parsed.agentSocket = "/run/agent"
        let a = try #require(RemoteConnections.prepared(parsed))
        #expect(a.workingDirectory == "/work/a" && a.agentSocket == "/run/agent")
        parsed.workingDirectory = "/work/b"
        let b = try #require(RemoteConnections.prepared(parsed))
        #expect(RemoteConnections.socketPath(of: a) != RemoteConnections.socketPath(of: b),
                "the same relative -F from another directory is another connection")
    }

    // MARK: - Where the terminal is, off the main actor

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []
        func record() { lock.withLock { onMain.append(Thread.isMainThread) } }
        var all: [Bool] { lock.withLock { onMain } }
    }

    @Test func theConnectionIsReadOffTheMainActorAndOnlyWhenNeeded() async throws {
        RemoteConnections.useSocketDirectory(nil)
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 11
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "-F", "/dev/null", "build"]) }
        let calls = Calls()
        session.resolveSSHConnection = { _ in
            calls.record()
            return nil
        }
        let destination = try #require(session.remoteDestination)
        _ = session.remoteRoot(on: destination)
        try #require(await poll(timeout: 5) { !session.isLocatingRemote && session.remoteLocation != nil })
        #expect(calls.all == [false], "read on the worker")

        // With the shell's own report, nothing of `/proc` is read at all.
        surface.report(.workingDirectoryChanged(PaneWorkingDirectory(path: "/srv/app", host: "build", isLocal: false)))
        session.remoteLocation = nil
        _ = session.remoteRoot(on: destination)
        try #require(await poll(timeout: 5) { !session.isLocatingRemote && session.remoteLocation != nil })
        #expect(session.remoteRoot(on: destination) == .located("/srv/app"))
        #expect(calls.all.count == 1)
    }

    @Test func anAnswerAboutAnSshThePaneHasLeftIsDropped() async throws {
        RemoteConnections.useSocketDirectory(nil)
        let (workspace, factory) = makeWorkspace()
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.childPID = 10
        surface.foregroundPID = 11
        session.resolveRemoteDestination = { _ in parseSSHArguments(["ssh", "-F", "/dev/null", "build"]) }
        let release = DispatchSemaphore(value: 0)
        session.resolveSSHConnection = { _ in
            // Bounded, so a read on the main actor fails the test rather
            // than hanging it.
            _ = release.wait(timeout: .now() + 2)
            return nil
        }
        let destination = try #require(session.remoteDestination)
        _ = session.remoteRoot(on: destination)
        surface.foregroundPID = 12
        release.signal()
        try #require(await poll(timeout: 5) { !session.isLocatingRemote })
        #expect(session.remoteLocation == nil, "the answer described another process's connection")
    }
}

private struct ConnectionTestFailure: Error {}

/// Takes the user's ssh agent and keyring out of this test process's
/// environment before a test starts ssh, which would otherwise inherit them
/// from the session that ran `swift test`. Process-wide, which only ever
/// keeps other tests away from them too.
func dropSSHAgentsForTests() {
    for name in ["SSH_AUTH_SOCK", "SSH_AGENT_PID", "SSH_ASKPASS", "GNOME_KEYRING_CONTROL"] { unsetenv(name) }
}
