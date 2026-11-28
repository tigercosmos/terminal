//
//  QuitAndStaleTests.swift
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

/// The two ends of an app's run as a client sees them: at `stop()`, clients
/// still waiting to be accepted are answered `unavailable` rather than
/// dropped; after a crash, a bridge whose PID was reused by another process
/// is recognized as dead.
struct QuitAndStaleTests {
    /// Clients left in the listen backlog — the accepting queue held, as a
    /// busy moment at quit would — are each answered `unavailable` under
    /// their own request's ID; one that has sent nothing yet under `unknown`.
    @Test func clientsInTheBacklogAtStopAreAnsweredUnavailable() async throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let path = directory.socketURL(pid: getpid()).path
        let handled = Counter()
        let server = try AutomationSocketServer(path: path) { request, _, reply in
            handled.increment()
            reply(.success(id: request.id, result: .null))
        }
        let held = DispatchSemaphore(value: 0)
        let holding = DispatchSemaphore(value: 0)
        server.queue.async {
            holding.signal()
            held.wait()
        }
        holding.wait()

        var clients: [Int32] = []
        for index in 0..<3 {
            let client = connectSocket(path)
            try #require(client >= 0)
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let request = KeroAutomationRequest(
                version: 1, id: "queued-\(index)", method: "pane.list", token: "", terminalID: "", params: [:]
            )
            let line = try JSONEncoder().encode(request) + Data([0x0A])
            #expect(line.withUnsafeBytes { send(client, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) } == line.count)
            clients.append(client)
        }
        let silent = connectSocket(path)
        try #require(silent >= 0)
        defer { (clients + [silent]).forEach { close($0) } }

        server.stop()
        held.signal()

        for (index, client) in clients.enumerated() {
            let answer = try await offMain { decodeResponse(readAll(client)) }
            #expect(answer?.error?.code == "unavailable", "client \(index)")
            #expect(answer?.id == "queued-\(index)")
        }
        let quiet = try await offMain { decodeResponse(readAll(silent)) }
        #expect(quiet?.error?.code == "unavailable")
        #expect(quiet?.id == "unknown")
        #expect(handled.value == 0)
        #expect(AutomationRuntimeDirectory.fileType(path) == nil)
    }

    @Test func aProcessStartTimeIsReadFromProc() throws {
        let own = try #require(AutomationBridge.startTime(of: getpid()))
        #expect(own > 0)
        #expect(AutomationBridge.startTime(of: getpid()) == own)
        #expect(AutomationBridge.startTime(of: getppid()).map { $0 <= own } == true, "a parent starts first")
        #expect(AutomationBridge.startTime(of: deadPID) == nil)
    }

    /// A bridge naming a live PID that some other process now has — this
    /// test's own, with a start time that is not its — is not live: not
    /// discovered, and swept with its socket at the next launch. One with
    /// the right start time, or none recorded, still is.
    @Test func aBridgeWhosePIDWasReusedIsStale() throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let pid = getppid()
        let socket = directory.socketURL(pid: pid).path
        let actual = try #require(AutomationBridge.startTime(of: pid))

        let reused = AutomationBridge(pid: pid, socket: socket, token: "t", startTime: actual &+ 1)
        try reused.write(to: directory.bridgeURL(pid: pid))
        #expect(!reused.isLive)
        #expect(AutomationBridge.discover(environment: temporary.environment) == .failure(.none))
        var chosen = temporary.environment
        chosen[AutomationEnvironment.instance] = "\(pid)"
        #expect(AutomationBridge.discover(environment: chosen) == .failure(.none))

        try bindAndAbandon(socket)
        let removed = Set(directory.removeStaleEntries(currentPID: getpid()))
        #expect(removed == [directory.bridgeURL(pid: pid).path, socket])

        let same = AutomationBridge(pid: pid, socket: socket, token: "t", startTime: actual)
        try same.write(to: directory.bridgeURL(pid: pid))
        #expect(same.isLive)
        #expect(AutomationBridge.discover(environment: temporary.environment) == .success(same))
        #expect(directory.removeStaleEntries(currentPID: getpid()).isEmpty)

        // Written before start times were recorded: it still decodes, but
        // proves nothing about who has the PID now, so it is never live.
        let decoded = try JSONDecoder().decode(
            AutomationBridge.self,
            from: Data(#"{"version":1,"pid":\#(pid),"socket":"\#(socket)","token":"t","bundle":"\#(AppPaths.applicationID)"}"#.utf8)
        )
        #expect(decoded.startTime == nil)
        #expect(!decoded.isLive)
    }

    /// A bridge with no start time naming a live PID — a dead app's, kept
    /// from before start times were recorded, whose PID something else has
    /// now — is neither discovered nor trusted. The launch sweep takes that
    /// one file, by its name, and leaves the PID's socket: the bridge says
    /// nothing either way about what else belongs to that process.
    @Test func aBridgeWithoutAStartTimeIsNeverTrusted() throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let pid = getppid()
        let socket = directory.socketURL(pid: pid).path
        let older = AutomationBridge(pid: pid, socket: socket, token: "t", startTime: nil)
        try older.write(to: directory.bridgeURL(pid: pid))
        #expect(!older.isLive)
        #expect(AutomationBridge.discover(environment: temporary.environment) == .failure(.none))
        var chosen = temporary.environment
        chosen[AutomationEnvironment.instance] = "\(pid)"
        #expect(AutomationBridge.discover(environment: chosen) == .failure(.none))

        try bindAndAbandon(socket)
        #expect(directory.removeStaleEntries(currentPID: getpid()) == [directory.bridgeURL(pid: pid).path])
        #expect(AutomationRuntimeDirectory.fileType(socket) == S_IFSOCK)
    }
}
