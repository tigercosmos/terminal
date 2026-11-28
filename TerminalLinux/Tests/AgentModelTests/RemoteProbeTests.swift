//
//  RemoteProbeTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AgentModel

/// The remote agent probe's local half: what it reads of the pane's ssh
/// process, and where.
struct RemoteProbeTests {
    /// Where the connection was read, from the worker.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []
        func record() { lock.withLock { onMain.append(Thread.isMainThread) } }
        var all: [Bool] { lock.withLock { onMain } }
    }

    /// `/proc` is walked for the ssh connection on the probe's worker, not
    /// on the main actor that draws the window, and its answer still lands.
    @Test @MainActor func theConnectionIsReadOffTheMainActor() async throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let destination = try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "far"]))
        fixture.surface(session).foregroundPID = 4242
        let reads = Reads()
        fixture.monitor.environment.remoteDestination = { _ in destination }
        fixture.monitor.environment.sshConnection = { _ in
            reads.record()
            return nil
        }
        fixture.monitor.tick()
        let state = try #require(fixture.monitor.states[session.id])
        #expect(state.observation.remoteProbeID != nil, "the enquiry is out")
        let deadline = Date().addingTimeInterval(5)
        while state.observation.remoteProbeID != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(reads.all == [false])
        // No socket of its own: never borrow another's, as before.
        #expect(state.observation.remotePolling.isUnavailable)
    }

    /// An answer about an ssh the pane has since left is dropped.
    @Test @MainActor func anAnswerForAnotherForegroundIsDropped() async throws {
        let fixture = AgentFixture()
        let session = fixture.newTerminal()
        let destination = try #require(parseSSHArguments(["ssh", "-F", "/dev/null", "far"]))
        let surface = fixture.surface(session)
        surface.foregroundPID = 4242
        let release = DispatchSemaphore(value: 0)
        fixture.monitor.environment.remoteDestination = { _ in destination }
        fixture.monitor.environment.sshConnection = { _ in
            // Bounded, so a read made on the main actor fails the test
            // instead of hanging it.
            _ = release.wait(timeout: .now() + 2)
            return nil
        }
        fixture.monitor.tick()
        let state = try #require(fixture.monitor.states[session.id])
        surface.foregroundPID = 4343
        release.signal()
        let deadline = Date().addingTimeInterval(5)
        while state.observation.remoteProbeID != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!state.observation.remotePolling.isUnavailable, "the old ssh's answer is not this one's")
    }
}
