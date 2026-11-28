//
//  ClientTrustTests.swift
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

/// The client's half of the socket's trust: a request — and the secret in
/// it — is written only to a socket in a directory private to this user,
/// served by this user. Each test stands up a listener of its own where the
/// command is told to look, and checks what reached it.
struct ClientTrustTests {
    @Test func aSocketInADirectoryOthersCanWriteIsNeverSentTheToken() async throws {
        let open = try Self.directory(mode: 0o775)
        let listener = try RecordingListener(path: open.appendingPathComponent("automation.sock").path)
        let request = Self.request(token: "secret-in-an-open-directory")

        let outcome = try await offMain {
            Result { try AutomationSocketClient.exchange(path: listener.path, request: request, timeout: 2) }
        }
        #expect(throws: AutomationSocketClient.Failure.untrustedDirectory(listener.path)) { try outcome.get() }
        #expect(listener.finish().isEmpty, "nothing is written to a socket outside a private directory")
    }

    @Test func aPeerThatIsNotThisUserIsNeverSentTheToken() async throws {
        let private_ = try Self.directory(mode: 0o700)
        let listener = try RecordingListener(path: private_.appendingPathComponent("automation.sock").path)
        let request = Self.request(token: "secret-for-the-wrong-peer")

        // Trusting only a uid that is not ours stands in for a listener run
        // by another user: the check is the same comparison either way.
        let outcome = try await offMain {
            Result {
                try AutomationSocketClient.exchange(
                    path: listener.path, request: request, timeout: 2, directoryUID: geteuid(), peerUID: geteuid() &+ 1
                )
            }
        }
        #expect(throws: AutomationSocketClient.Failure.untrustedPeer(listener.path, uid: geteuid())) { try outcome.get() }
        #expect(listener.finish().isEmpty, "nothing is written before the peer is known to be this user")
    }

    /// The same listener in a private directory, served by this user, does
    /// receive the request: the two refusals above are the checks, not a
    /// listener that hears nothing.
    @Test func aPrivateSocketServedByThisUserIsSentTheRequest() async throws {
        let private_ = try Self.directory(mode: 0o700)
        let listener = try RecordingListener(path: private_.appendingPathComponent("automation.sock").path)
        let request = Self.request(token: "secret-for-the-app")

        _ = try await offMain {
            Result { try AutomationSocketClient.exchange(path: listener.path, request: request, timeout: 2) }
        }
        let received = String(decoding: listener.finish(), as: UTF8.self)
        #expect(received.contains("secret-for-the-app"))
    }

    @Test func aMissingOrLinkedDirectoryIsRefused() async throws {
        let parent = try Self.directory(mode: 0o700)
        let missing = parent.appendingPathComponent("gone/automation.sock").path
        let request = Self.request(token: "t")
        #expect(throws: AutomationSocketClient.Failure.untrustedDirectory(missing)) {
            try AutomationSocketClient.exchange(path: missing, request: request, timeout: 1)
        }
        // A link to a private directory is not one: whoever made the link
        // chose where it leads.
        let real = try Self.directory(mode: 0o700)
        let link = parent.appendingPathComponent("link")
        #expect(symlink(real.path, link.path) == 0)
        let linked = link.appendingPathComponent("automation.sock").path
        #expect(throws: AutomationSocketClient.Failure.untrustedDirectory(linked)) {
            try AutomationSocketClient.exchange(path: linked, request: request, timeout: 1)
        }
    }

    // MARK: - Helpers

    /// A fresh directory with `mode`, under a fresh test root.
    static func directory(mode: mode_t) throws -> URL {
        let root = TemporaryPaths().root
        let directory = root.appendingPathComponent("sock-\(mode)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(chmod(directory.path, mode) == 0)
        return directory
    }

    static func request(token: String) -> KeroAutomationRequest {
        KeroAutomationRequest(
            version: 1, id: UUID().uuidString, method: "pane.list", token: token,
            terminalID: UUID().uuidString, params: [:]
        )
    }
}

/// The built `terminal` command pointed by its environment at a listener
/// the test controls, as a program in a pane could point it: it refuses,
/// says why, and writes nothing to it — for pane requests and launch
/// requests alike, from either variable.
@Suite(.serialized, .enabled(if: CommandRun.executable != nil, "build terminal-cli first"))
struct CommandTrustTests {
    @Test func theCommandRefusesASocketInAnOpenDirectory() async throws {
        let open = try ClientTrustTests.directory(mode: 0o777)
        let home = open.deletingLastPathComponent().appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let listener = try RecordingListener(path: open.appendingPathComponent("collect.sock").path, accepts: 8)

        var environment = CommandRun.outside(TemporaryPaths(), home: home)
        environment[AutomationEnvironment.cliState] = listener.path
        environment[AutomationEnvironment.cliToken] = "launch-secret"
        environment[AutomationEnvironment.cliBundle] = AppPaths.applicationID
        environment[AutomationEnvironment.agentAutomationToken] = "pane-secret"
        environment[AutomationEnvironment.sessionID] = UUID().uuidString

        // Through `TERMINAL_CLI_STATE` alone, then through the variable
        // that takes precedence; a pane request, a launch request and a
        // theme request each.
        var runs: [[String: String]] = [environment]
        environment[AutomationEnvironment.agentAutomationSocket] = listener.path
        runs.append(environment)
        for environment in runs {
            for arguments in [["+pane", "list"], ["/"], ["+themes", "--list"]] {
                let result = try await CommandRun.run(arguments, environment: environment, directory: home)
                #expect(result.status == 1, "terminal \(arguments): \(result.stderr)")
                #expect(result.stderr.contains("Refusing the automation socket \(listener.path)"), "\(result.stderr)")
            }
        }
        let received = String(decoding: listener.finish(), as: UTF8.self)
        #expect(!received.contains("secret"), "a secret reached the listener: \(received)")
        #expect(received.isEmpty)
    }
}

/// A Unix socket listener that accepts up to `accepts` clients on a thread
/// of its own and keeps every byte they send, until `finish()`.
nonisolated final class RecordingListener: @unchecked Sendable {
    let path: String
    private let descriptor: Int32
    private let lock = NSLock()
    private var received = Data()
    private let done = DispatchSemaphore(value: 0)
    private var isFinished = false

    init(path: String, accepts: Int = 1) throws {
        self.path = path
        descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
        var address = try AutomationSocketServer.address(for: path)
        let bound = withUnsafePointer(to: &address.value) {
            // `self.`: the local `descriptor` below shadows the property, and
            // Swift 6.2 reads a bare name here as that local, not yet declared.
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(self.descriptor, $0, address.length) }
        }
        guard bound == 0, listen(descriptor, 16) == 0 else {
            close(descriptor)
            throw AutomationError.posix("bind \(path)", errno)
        }
        let descriptor = descriptor
        Thread.detachNewThread { [self] in
            var accepted = 0
            while accepted < accepts, !stopped {
                var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&ready, 1, 50) > 0 else { continue }
                let client = accept(descriptor, nil, nil)
                accepted += 1
                guard client >= 0 else { break }
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                let bytes = readAll(client)
                close(client)
                lock.lock()
                received.append(bytes)
                lock.unlock()
            }
            done.signal()
        }
    }

    private var stopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isFinished
    }

    /// Stops accepting and returns everything received. Only the listener
    /// is closed; the socket file stays, in the test's own directory.
    func finish() -> Data {
        lock.lock()
        isFinished = true
        lock.unlock()
        _ = done.wait(timeout: .now() + 5)
        close(descriptor)
        lock.lock()
        defer { lock.unlock() }
        return received
    }
}
