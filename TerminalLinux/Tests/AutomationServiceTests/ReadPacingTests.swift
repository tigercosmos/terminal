//
//  ReadPacingTests.swift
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

/// What a client can make the main loop do: reads take turns with pauses
/// between them, a read that would wait too long is answered `busy`, and a
/// token no secret could be is refused before the main actor is asked.
@Suite(.serialized)
struct ReadPacingTests {
    /// Eight reads at once of a terminal whose export takes 20 ms: each
    /// starts only after a pause three times as long as the read before it
    /// (a 25 % share), so the main loop is free most of the time however
    /// many clients poll. Unpaced, they ran back to back.
    @Test func concurrentReadsTakeTurnsWithPausesBetween() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        surface.scrollback = "line 1\r\nline 2\r\n"
        let cost = 0.020
        var runs: [(start: Date, end: Date)] = []
        surface.onExport = {
            let start = Date()
            while Date().timeIntervalSince(start) < cost {}
            runs.append((start, Date()))
        }
        let router = fixture.service.router
        let requests = (0..<8).map { _ in fixture.request("pane.read", from: session) }
        let responses = await withTaskGroup(of: KeroAutomationResponse.self) { group in
            for request in requests { group.addTask { await router.route(request) } }
            return await group.reduce(into: []) { $0.append($1) }
        }

        let refused = responses.filter { !$0.ok }.compactMap(\.error?.code)
        #expect(refused.isEmpty, "\(refused)")
        #expect(runs.count == 8)
        let pauses = zip(runs, runs.dropFirst()).map { $1.start.timeIntervalSince($0.end) }
        // Three reads' cost, less scheduling slack.
        #expect(pauses.allSatisfy { $0 >= cost * 3 * 0.8 }, "pauses between reads: \(pauses)")
        let span = runs.last!.end.timeIntervalSince(runs.first!.start)
        let reading = runs.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
        #expect(reading / span <= 0.3, "reads took \(reading / span) of the main loop")
    }

    /// A read whose turn is further off than the pacer lets one wait is
    /// answered `busy` at once rather than queued.
    @Test func aReadThatWouldWaitTooLongIsTurnedAway() async throws {
        let pacer = AutomationReadPacer(share: 0.5, maximumWait: .milliseconds(250))
        #expect(await pacer.begin())
        // A 100 ms read: a 100 ms pause after it, and each turn after that
        // is 200 ms.
        pacer.end(cost: .milliseconds(100))
        #expect(pacer.estimate == .milliseconds(100))

        let waited = Task { @MainActor in await pacer.begin() }
        while pacer.waitingCount < 1 { await Task.yield() }
        // Behind one read: 100 ms of pause and 200 ms for that turn.
        #expect(await pacer.begin() == false)
        let started = ContinuousClock.now
        #expect(await waited.value)
        // After the 100 ms pause; the bound leaves room for a loaded machine.
        #expect(ContinuousClock.now - started <= .seconds(1), "the queued read gets its turn after the pause")
        pacer.end(cost: .milliseconds(1))
    }

    /// A pane read that is waiting for its turn when the app quits is
    /// answered `unavailable`, never read.
    @Test func aReadWaitingAtQuitIsNotRead() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        surface.scrollback = "text\r\n"
        var exports = 0
        surface.onExport = {
            exports += 1
            let start = Date()
            while Date().timeIntervalSince(start) < 0.02 {}
        }
        let router = fixture.service.router
        #expect(await router.route(fixture.request("pane.read", from: session)).ok)
        let late = fixture.request("pane.read", from: session)
        let waiting = Task { @MainActor in await router.route(late) }
        while router.readPacer.waitingCount < 1 { await Task.yield() }
        fixture.service.stop()
        #expect(await waiting.value.error?.code == "unavailable")
        #expect(exports == 1)
    }

    /// A token of the wrong length is answered on the server's own thread:
    /// the answer arrives while the main actor is held, which it could not
    /// if the request had gone to the router.
    @Test func aTokenOfTheWrongLengthIsRefusedOffTheMainActor() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let path = fixture.service.socketPath
        var request = fixture.request("pane.list", from: session)
        request = KeroAutomationRequest(
            version: 1, id: "long", method: request.method, token: String(repeating: "f", count: 900_000),
            terminalID: request.terminalID, params: [:]
        )
        let answered = DispatchSemaphore(value: 0)
        let box = ResponseBox()
        let sent = request
        DispatchQueue.global().async {
            box.response = try? KeroAutomationSocketServer.exchange(path: path, request: sent, timeout: 5)
            answered.signal()
        }
        // The main actor is held — by this wait — until the answer comes,
        // for two seconds at most.
        let inTime = answered.wait(timeout: .now() + 2) == .success
        #expect(inTime, "the refusal needed the main actor")
        if !inTime { _ = try await offMain { answered.wait() } }
        #expect(box.response?.error?.code == "unauthorized")
        #expect(box.response?.id == "long")

        // A real capability, of the right length, still reaches the router.
        let real = try await fixture.exchange(fixture.request("pane.list", from: session))
        #expect(real.ok)
    }

    @Test func secretsAreComparedOnlyAtTheirLength() {
        let secret = AutomationCapabilities.makeSecret()
        #expect(secret.utf8.count == AutomationCapabilities.secretLength)
        #expect(AutomationCapabilities.hasSecretLength(secret))
        #expect(!AutomationCapabilities.hasSecretLength(secret + "0"))
        #expect(!AutomationCapabilities.hasSecretLength(""))
        #expect(!AutomationCapabilities.equal(secret, secret + "0"))
        #expect(AutomationCapabilities.equal(secret, String(secret)))
    }
}

nonisolated final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: KeroAutomationResponse?
    var response: KeroAutomationResponse? {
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
