//
//  ThemePreviewOwnershipTests.swift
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

/// Whose a theme preview is, asked over the real socket as the command asks:
/// the process the kernel names, never a PID the request claims, and never
/// an invocation another one replaced.
@Suite(.serialized)
struct ThemePreviewOwnershipTests {
    private func launchRequest(
        _ fixture: ServiceFixture, _ method: String, _ params: [String: KeroJSONValue]
    ) -> KeroAutomationRequest {
        let session = fixture.workspace.projects.first?.sessions.first ?? fixture.workspace.newProject().sessions[0]
        let token = fixture.environment(of: session)[AutomationEnvironment.cliToken] ?? ""
        return KeroAutomationRequest(version: 1, id: UUID().uuidString, method: method, token: token, terminalID: "", params: params)
    }

    private func preview(_ id: String, _ theme: String, pid: Int32 = getpid()) -> [String: KeroJSONValue] {
        ["id": .string(id), "pid": .number(Double(pid)), "appearance": .string("dark"), "theme": .string(theme)]
    }

    /// Over the real socket, a preview is the process that sent it: a
    /// request naming some other PID — here a sleeper's — neither hands the
    /// preview to that process nor ends it when that process dies.
    @Test func aPreviewBelongsToTheSocketPeerNotToTheClaimedPID() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let router = fixture.service.router
        let log = ThemeControlLog()
        router.themePreviews.control = log.control

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.runWithDefaultSignals()
        let claimed = preview("a", "Nord", pid: sleeper.processIdentifier)
        let shown = try await fixture.exchange(launchRequest(fixture, "theme.preview", claimed))
        #expect(shown.ok, "\(String(describing: shown.error))")
        #expect(router.themePreviews.ownerPID == getpid(), "owned by the sender, not the PID it named")
        kill(sleeper.processIdentifier, SIGKILL)
        // Polled rather than waited for: a wait would hold the main actor,
        // which other suites' requests are answered on.
        while sleeper.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        // Three of the monitor's checks.
        try await Task.sleep(nanoseconds: 1_600_000_000)
        #expect(log.calls == [.preview("Nord", dark: true)], "the named process's end is not the preview's")
        let cancelled = try await fixture.exchange(launchRequest(fixture, "theme.cancel", ["id": .string("a")]))
        #expect(cancelled.result?["restored"]?.boolValue == true)
        #expect(log.calls.last == .restore)
    }

    /// A's preview is replaced by B's, and B cancels: A, which never
    /// previewed again, must not save its old choice over the themes B put
    /// back — nor cancel anything.
    @Test func anInvocationWhosePreviewWasReplacedCannotSaveLater() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let log = ThemeControlLog()
        fixture.service.router.themePreviews.control = log.control

        #expect(try await fixture.exchange(launchRequest(fixture, "theme.preview", preview("a", "Nord"))).ok)
        #expect(try await fixture.exchange(launchRequest(fixture, "theme.preview", preview("b", "Dracula"))).ok)
        let cancelled = try await fixture.exchange(launchRequest(fixture, "theme.cancel", ["id": .string("b")]))
        #expect(cancelled.result?["restored"]?.boolValue == true)
        let late = try await fixture.exchange(launchRequest(fixture, "theme.save", [
            "id": .string("a"), "appearance": .string("dark"), "theme": .string("Nord"),
        ]))
        #expect(late.error?.code == "preview_replaced")
        let lateCancel = try await fixture.exchange(launchRequest(fixture, "theme.cancel", ["id": .string("a")]))
        #expect(lateCancel.result?["restored"]?.boolValue == false)
        #expect(log.calls == [.preview("Nord", dark: true), .preview("Dracula", dark: true), .restore])

        // Previewing again makes it the owner again, which may save.
        #expect(try await fixture.exchange(launchRequest(fixture, "theme.preview", preview("a", "Nord"))).ok)
        let saved = try await fixture.exchange(launchRequest(fixture, "theme.save", [
            "id": .string("a"), "appearance": .string("dark"), "theme": .string("Nord"),
        ]))
        #expect(saved.ok)
        #expect(log.calls.last == .save("Nord", dark: true))
    }
}
