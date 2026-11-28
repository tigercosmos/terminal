//
//  ResponseBoundsTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import AgentModel
import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AutomationService

/// What untrusted text can do to an answer and to what the app keeps: each
/// field is bounded in bytes, a hook's labels are one line of plain text,
/// an answer too large for a client is refused in a way it can read, and a
/// malformed `argv` is an error rather than no arguments.
@MainActor
struct ResponseBoundsTests {
    /// Sixteen panes whose programs set 64 KiB titles: the list still fits
    /// what a client accepts, each title cut to its bound.
    @Test func aListOfPanesWithHugeTitlesStillReachesTheClient() async throws {
        let fixture = try ServiceFixture(armed: true)
        defer { fixture.tearDown() }
        let title = String(repeating: "t", count: 65_536)
        for _ in 0..<16 {
            let session = fixture.workspace.newProject().sessions[0]
            fixture.factory.surface(for: session)?.report(.titleChanged(title))
        }
        #expect(fixture.workspace.projects.allSatisfy { $0.sessions[0].title == title })
        let driver = try #require(fixture.service.capabilities.driverSecret)
        let request = KeroAutomationRequest(
            version: 1, id: "list", method: "pane.list", token: driver, terminalID: "", params: [:]
        )
        // TerminalCore's own client, which refuses an answer over 1 MiB.
        let response = try await fixture.exchange(request)
        let panes = try #require(response.result?.arrayValue)
        #expect(panes.count == 16)
        #expect(panes.allSatisfy { ($0["title"]?.stringValue?.utf8.count ?? .max) <= AutomationRouter.maximumLabelBytes })

        let state = try await fixture.exchange(KeroAutomationRequest(
            version: 1, id: "state", method: "debug.state", token: driver, terminalID: "", params: [:]
        ))
        #expect(state.ok, "\(String(describing: state.error))")
    }

    /// An answer that would still be too large — two mebibytes here — is
    /// replaced by one saying so, with the request's ID, rather than one
    /// the client rejects unread.
    @Test func anAnswerOverTheClientsLimitIsRefusedReadably() async throws {
        let temporary = TemporaryPaths()
        let directory = AutomationRuntimeDirectory.location(paths: temporary.paths)
        try directory.prepare()
        let path = directory.socketURL(pid: getpid()).path
        let server = try AutomationSocketServer(path: path) { request, _, reply in
            reply(.success(id: request.id, result: .string(String(repeating: "r", count: 2 << 20))))
        }
        defer { server.stop() }
        let request = KeroAutomationRequest(version: 1, id: "big", method: "x", token: "", terminalID: "", params: [:])
        let response = try await offMain { try KeroAutomationSocketServer.exchange(path: path, request: request) }
        #expect(response.error?.code == "response_too_large")
        #expect(response.id == "big")
    }

    @Test func boundsCountBytesAndCutBetweenScalars() throws {
        // One grapheme: a letter and a hundred thousand combining marks.
        let grapheme = "a" + String(repeating: "\u{0301}", count: 100_000)
        #expect(grapheme.count == 1)
        let cut = try #require(AutomationRouter.bounded(grapheme, maxBytes: 80).stringValue)
        #expect(cut.utf8.count <= 80)
        #expect(cut.unicodeScalars.first == "a")
        // Never half a scalar: "é" is two bytes, so 3 bytes hold one.
        #expect(AutomationRouter.bounded("éé", maxBytes: 3).stringValue == "é")
        #expect(AutomationRouter.bounded("short", maxBytes: 80).stringValue == "short")

        #expect(AutomationRouter.label("worker\nNeeds attention", maxBytes: 80) == "worker Needs attention")
        #expect(AutomationRouter.label("a\u{1B}[31mb\u{7F}c\u{85}d", maxBytes: 80) == "a [31mb c d")
        #expect(AutomationRouter.label("abc\u{202E}fed\u{2066}x\u{2069}", maxBytes: 80) == "abcfedx")
        #expect(AutomationRouter.label("line\u{2028}two", maxBytes: 80) == "line two")
        #expect(AutomationRouter.label(grapheme, maxBytes: 80).utf8.count <= 80)
    }

    /// A hook's subagent type and id, and its reason, reach the model as
    /// one bounded line: no line breaks, no bidirectional controls, no
    /// grapheme stretched by combining marks.
    @Test func aHooksLabelsAreOneBoundedLineOfPlainText() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        fixture.run(.claude, in: session, pid: 4_000_050)
        fixture.monitor.tick()

        #expect(await fixture.route("agent.report", from: session, [
            "state": .string("blocked"), "reason": .string("Needs\napproval\u{202E}"),
        ]).ok)
        #expect(fixture.monitor.status(for: session.id)?.reason == "Needs approval")

        let stretched = "E" + String(repeating: "\u{0301}", count: 200_000)
        #expect(await fixture.route("agent.subagents", from: session, [
            "change": .string("start"), "id": .string("one\n"), "type": .string(stretched),
        ]).ok)
        #expect(await fixture.route("agent.subagents", from: session, [
            "change": .string("start"), "id": .string("two"), "type": .string("worker\nNeeds attention\u{202E}"),
        ]).ok)
        let kept = try #require(fixture.monitor.state(for: session.id)?.subagents)
        #expect(kept.map(\.id) == ["one ", "two"])
        #expect(kept[0].type.utf8.count <= 80)
        #expect(kept[1].type == "worker Needs attention")
        // A stop names the id as it was sent, and still matches.
        #expect(await fixture.route("agent.subagents", from: session, [
            "change": .string("stop"), "id": .string("one\n"),
        ]).ok)
        #expect(fixture.monitor.state(for: session.id)?.subagents.map(\.id) == ["two"])

    }

    /// `argv` that is not a list of strings is an error: before, a string or
    /// a list holding a number started the agent with no arguments at all.
    @Test func aMalformedAgentArgvIsInvalid() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        for argv: KeroJSONValue in [.string("--flag"), .array([.string("--model"), .number(4)]), .null, .bool(true)] {
            let response = await fixture.route("agent.start", from: session, [
                "alias": .string("a"), "kind": .string("claude"), "argv": argv,
            ])
            #expect(response.error?.code == "invalid_params", "\(argv)")
        }
        #expect(fixture.surface(session).sentText.isEmpty)
        #expect(fixture.monitor.status(for: session.id) == nil)
        // No argv at all, and an empty one, are no arguments.
        #expect(await fixture.route("agent.start", from: session, [
            "alias": .string("a"), "kind": .string("claude"), "argv": .array([]),
        ]).ok)
        #expect(fixture.surface(session).sentText == ["'claude'\r"])
    }
}
