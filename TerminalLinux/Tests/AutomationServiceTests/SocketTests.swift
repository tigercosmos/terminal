//
//  SocketTests.swift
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

/// The socket as a client meets it: who may connect, where it lives and
/// with which modes, and what it does with requests that are too big,
/// malformed, slow, or never come.
struct SocketTests {
    // MARK: - Round trips

    @Test func aRequestRoundTripsThroughTheSocketTheWayTheCommandSendsIt() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let request = fixture.request("pane.current", from: session)
        let response = try await fixture.exchange(request)
        #expect(response.ok)
        #expect(response.id == request.id)
        #expect(response.version == 1)
        #expect(response.result?["terminal_id"]?.stringValue == session.id.uuidString)

        let refused = try await fixture.exchange(KeroAutomationRequest(
            version: 1, id: "nope", method: "pane.list", token: "guess", terminalID: session.id.uuidString,
            params: [:]
        ))
        #expect(refused.ok == false)
        #expect(refused.id == "nope")
        #expect(refused.error?.code == "unauthorized")
    }

    @Test func malformedAndOversizedRequestsAreAnsweredAndClosed() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let path = fixture.service.socketPath

        let garbage = try await offMain { decodeResponse(rawExchange(path, send: Data("not json\n".utf8))) }
        #expect(garbage?.error?.code == "invalid_request")
        #expect(garbage?.id == "unknown")

        let wrongShape = try await offMain { decodeResponse(rawExchange(path, send: Data("{\"version\":1}\n".utf8))) }
        #expect(wrongShape?.error?.code == "invalid_request")

        // A megabyte and a little more with no newline: refused once the
        // limit passes, without waiting for the rest.
        let huge = Data(repeating: 0x61, count: 1_048_576 + 9_000)
        let oversized = try await offMain { decodeResponse(rawExchange(path, send: huge)) }
        #expect(oversized?.error?.code == "request_too_large")

        // An empty connection closed at once is an invalid request, not a hang.
        let empty = try await offMain { decodeResponse(rawExchange(path, send: Data())) }
        #expect(empty?.error?.code == "invalid_request")
    }

    /// Ordering and lower bounds only, no upper one: on a loaded machine a
    /// round trip can take longer than any limit short enough to wait out.
    @Test func aSilentClientTimesOutWithoutBlockingOthers() async throws {
        // Served while a silent client holds its connection, its limit a
        // minute off: the answer cannot have waited for that client.
        do {
            var limits = AutomationSocketServer.Limits()
            limits.requestTimeout = 60
            let fixture = try ServiceFixture(limits: limits)
            defer { fixture.tearDown() }
            let session = fixture.workspace.newProject().sessions[0]
            let silent = connectSocket(fixture.service.socketPath)
            #expect(silent >= 0)
            defer { close(silent) }
            let response = try await fixture.exchange(fixture.request("pane.current", from: session))
            #expect(response.ok)
            var waiting = pollfd(fd: silent, events: Int16(POLLIN), revents: 0)
            #expect(poll(&waiting, 1, 0) == 0, "the silent client was answered first")
        }

        // And the silent client is answered once its limit has passed, not
        // before: timed from before it connects, since the server's clock
        // for it cannot start earlier than that.
        var limits = AutomationSocketServer.Limits()
        limits.requestTimeout = 0.5
        let fixture = try ServiceFixture(limits: limits)
        defer { fixture.tearDown() }
        let started = Date()
        let silent = connectSocket(fixture.service.socketPath)
        #expect(silent >= 0)
        defer { close(silent) }
        let answer = try await offMain { decodeResponse(readAll(silent)) }
        #expect(answer?.error?.code == "request_timeout")
        #expect(Date().timeIntervalSince(started) >= 0.45)
    }

    @Test func connectionsPastTheLimitAreTurnedAway() async throws {
        // The server itself, whose count of clients the test can wait on.
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let path = directory.socketURL(pid: getpid()).path
        var limits = AutomationSocketServer.Limits()
        // Long enough that the holders keep their slots however slowly the
        // rest of the test runs.
        limits.requestTimeout = 60
        limits.maximumClients = 2
        let server = try AutomationSocketServer(path: path, limits: limits) { request, _, reply in
            reply(.success(id: request.id, result: .null))
        }
        defer { server.stop() }
        let holders = [connectSocket(path), connectSocket(path)]
        defer { holders.forEach { close($0) } }
        // Both accepted and holding their slots, writing nothing: waited
        // for, not assumed after a fixed pause.
        let deadline = Date().addingTimeInterval(30)
        while server.clientCount < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(server.clientCount == 2, "the two holders were never both accepted")

        let turnedAway = try await offMain { decodeResponse(rawExchange(path, send: Data("{}\n".utf8))) }
        #expect(turnedAway?.error?.code == "busy")
    }

    /// A request read before quit whose turn on the main actor comes after
    /// `stop()` is answered `unavailable` over the socket, and never opens
    /// a project in the workspace being taken down.
    @Test func aRequestReadBeforeStopIsRefusedAfterIt() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let launch = fixture.environment(of: session)[AutomationEnvironment.cliToken] ?? ""
        let request = KeroAutomationRequest(
            version: 1, id: "late", method: "app.openProject", token: launch, terminalID: "",
            params: ["directory": .string("/")]
        )
        let before = fixture.workspace.projects.count

        // Sent while the main actor is held, so the request is read and
        // decoded and its turn queued before the quit — and held only that
        // long: other suites share the main actor.
        let client = connectSocket(fixture.service.socketPath)
        try #require(client >= 0)
        defer { close(client) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let line = try JSONEncoder().encode(request) + Data([0x0A])
        #expect(line.withUnsafeBytes { send(client, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) } == line.count)
        // The bytes the server has not read yet; none once it has the line.
        let unread = { () -> Int32 in
            var count: Int32 = -1
            _ = ioctl(client, UInt(TIOCOUTQ), &count)
            return count
        }
        let deadline = Date().addingTimeInterval(5)
        while unread() != 0, Date() < deadline { usleep(1_000) }
        #expect(unread() == 0)
        usleep(50_000) // its decoding and the handler's hop, microseconds
        fixture.service.stop()

        let answer = try await offMain { decodeResponse(readAll(client)) }
        #expect(answer?.id == "late")
        #expect(answer?.error?.code == "unavailable")
        #expect(fixture.workspace.projects.count == before)
    }

    // MARK: - Who may connect

    @Test func anotherUsersConnectionIsClosedUnanswered() async throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let path = directory.socketURL(pid: getpid()).path
        let handled = Counter()
        // Serving only a uid that is not ours stands in for a peer that is
        // not this user: the check is the same comparison either way.
        let server = try AutomationSocketServer(path: path, allowedUID: geteuid() &+ 1) { request, _, reply in
            handled.increment()
            reply(.success(id: request.id, result: .null))
        }
        defer { server.stop() }

        let request = KeroAutomationRequest(version: 1, id: "1", method: "pane.list", token: "", terminalID: "", params: [:])
        let line = try JSONEncoder().encode(request) + Data([0x0A])
        let answer = try await offMain { rawExchange(path, send: line) }
        #expect(answer?.isEmpty == true)
        #expect(handled.value == 0)
    }

    @Test func thePeerIsWhoTheKernelSaysItIs() async throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let path = directory.socketURL(pid: getpid()).path
        let seen = PeerBox()
        let server = try AutomationSocketServer(path: path) { request, peer, reply in
            seen.peer = peer
            reply(.success(id: request.id, result: .null))
        }
        defer { server.stop() }
        let request = KeroAutomationRequest(version: 1, id: "1", method: "x", token: "", terminalID: "", params: [:])
        let response = try await offMain { try KeroAutomationSocketServer.exchange(path: path, request: request) }
        #expect(response.ok)
        #expect(seen.peer == AutomationSocketServer.Peer(pid: getpid(), uid: geteuid(), gid: getegid()))
    }

    // MARK: - Where it lives

    @Test func theSocketIsPrivateInAPrivateDirectory() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let path = fixture.service.socketPath
        #expect(path == fixture.temporary.root.appendingPathComponent("run/terminal/automation-\(getpid()).sock").path)
        #expect(path == fixture.temporary.paths.automationSocket(pid: getpid())?.path)
        #expect(mode(of: fixture.service.directory.url.path) == 0o700)
        #expect(mode(of: path) == 0o600)
        #expect(AutomationRuntimeDirectory.fileType(path) == S_IFSOCK)

        fixture.service.stop()
        #expect(AutomationRuntimeDirectory.fileType(path) == nil)
    }

    @Test func theListenerIsNotInheritedByShells() throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        // Every socket this process has open on the automation path.
        let descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []
        var checked = 0
        for name in descriptors {
            guard let descriptor = Int32(name),
                  let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(name)"),
                  target.hasPrefix("socket:"),
                  let local = Self.localAddress(of: descriptor), local == fixture.service.socketPath
            else { continue }
            #expect(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0)
            checked += 1
        }
        #expect(checked == 1)
    }

    private static func localAddress(of descriptor: Int32) -> String? {
        var address = sockaddr_un()
        var length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard result == 0, address.sun_family == sa_family_t(AF_UNIX) else { return nil }
        return withUnsafePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: 108) { String(cString: $0) }
        }
    }
}

nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

nonisolated final class PeerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AutomationSocketServer.Peer?
    var peer: AutomationSocketServer.Peer? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}
