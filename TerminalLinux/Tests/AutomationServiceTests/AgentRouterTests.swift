//
//  AgentRouterTests.swift
//  TerminalLinux
//

import AgentModel
import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AutomationService

/// The `agent.*` methods against fake terminals and a monitor whose process
/// recognition is scripted: `kinds` says which PID is which agent.
@MainActor
final class AgentRouterFixture {
    let service: ServiceFixture
    let monitor: AgentMonitor
    var kinds: [Int32: KeroAgentKind] = [:]

    init(armed: Bool = false) throws {
        service = try ServiceFixture(armed: armed)
        var environment = AgentEnvironment.live(
            homeURL: service.temporary.root.appendingPathComponent("home"), variables: [:]
        )
        monitor = AgentMonitor(workspace: service.workspace, environment: environment)
        environment.recognize = { [unowned self] in self.kinds[$0] }
        environment.remoteDestination = { _ in nil }
        monitor.environment = environment
        monitor.notify = { _, _ in }
        service.service.agents = monitor
    }

    var workspace: Workspace { service.workspace }

    func surface(_ session: TerminalSession) -> FakeTerminalSurface { service.factory.surface(for: session)! }

    func route(
        _ method: String, from session: TerminalSession, _ params: [String: KeroJSONValue] = [:]
    ) async -> KeroAutomationResponse {
        await service.service.router.route(service.request(method, from: session, params))
    }

    /// `kind` running in the foreground of `session` as `pid`.
    func run(_ kind: KeroAgentKind, in session: TerminalSession, pid: Int32) {
        kinds[pid] = kind
        surface(session).foregroundPID = pid
    }

    func tearDown() { service.tearDown() }
}

@MainActor
struct AgentRouterTests {
    @Test func startTypesTheAgentsCommandAndDeclaresIt() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let started = await fixture.route("agent.start", from: session, [
            "alias": .string("builder"), "kind": .string("claude"), "argv": .array([.string("--model"), .string("x y")]),
        ])
        #expect(started.ok)
        #expect(fixture.surface(session).sentText == ["'claude' '--model' 'x y'\r"])
        let agent = try #require(started.result?["agent"]?.objectValue)
        #expect(agent["alias"]?.stringValue == "builder")
        #expect(agent["state"]?.stringValue == "working")
        #expect(agent["authority"]?.stringValue == "command")
        #expect(agent["process_id"] == .null)
        #expect(agent["unseen"]?.boolValue == false)

        // One agent per pane at a time.
        let again = await fixture.route("agent.start", from: session, ["alias": .string("b2"), "kind": .string("codex")])
        #expect(again.error?.code == "agent_already_declared")

        // Recognized, it is `created` with its PID: what `+agent start` waits for.
        fixture.run(.claude, in: session, pid: 4_000_001)
        fixture.monitor.tick()
        let got = await fixture.route("agent.get", from: session, ["alias": .string("builder")])
        #expect(got.result?["agent"]?["state"]?.stringValue == "created")
        #expect(got.result?["agent"]?["process_id"]?.intValue == 4_000_001)
    }

    @Test func startRefusesWhatItCannotTypeSafely() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let project = fixture.workspace.newProject()
        let session = project.sessions[0]
        func code(_ params: [String: KeroJSONValue]) async -> String? {
            await fixture.route("agent.start", from: session, params).error?.code
        }
        #expect(await code(["alias": .string("a b"), "kind": .string("claude")]) == "invalid_alias")
        #expect(await code(["alias": .string(String(repeating: "a", count: 65)), "kind": .string("claude")]) == "invalid_alias")
        #expect(await code(["alias": .string("ok"), "kind": .string("rm -rf")]) == "invalid_agent_kind")
        #expect(await code(["alias": .string("ok"), "kind": .string("claude"), "argv": .array([.string("\u{1B}[201~")])])
            == "invalid_params")
        #expect(await code([
            "alias": .string("ok"), "kind": .string("claude"),
            "argv": .array(Array(repeating: .string("x"), count: 129)),
        ]) == "invalid_params")
        #expect(fixture.surface(session).sentText.isEmpty)

        // A shell running a job is busy.
        fixture.surface(session).foregroundPID = 1_234
        #expect(await code(["alias": .string("ok"), "kind": .string("claude")]) == "shell_busy")

        // An alias another agent of the project has.
        project.newSession()
        let other = project.sessions[1]
        fixture.surface(session).foregroundPID = fixture.surface(session).childPID
        #expect(await fixture.route("agent.start", from: other, ["alias": .string("one"), "kind": .string("codex")]).ok)
        #expect(await code(["alias": .string("one"), "kind": .string("claude")]) == "alias_in_use")
    }

    @Test func listAndGetStayInsideTheCallersProject() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let mine = fixture.workspace.newProject()
        mine.newSession()
        let theirs = fixture.workspace.newProject()
        fixture.run(.codex, in: mine.sessions[1], pid: 4_100_000)
        fixture.run(.codex, in: theirs.sessions[0], pid: 4_200_000)
        fixture.monitor.tick()

        let listed = await fixture.route("agent.list", from: mine.sessions[0])
        #expect(listed.result?.arrayValue?.compactMap { $0["terminal_id"]?.stringValue } == [mine.sessions[1].id.uuidString])
        // Its alias is its kind; the other project's `codex` is not reached.
        let byAlias = await fixture.route("agent.get", from: mine.sessions[0], ["alias": .string("codex")])
        #expect(byAlias.result?["terminal_id"]?.stringValue == mine.sessions[1].id.uuidString)
        let foreignPane = try #require(theirs.tabs[0].allPanes.first?.id.uuidString)
        let guessed = await fixture.route("agent.get", from: mine.sessions[0], ["pane_id": .string(foreignPane)])
        #expect(guessed.error?.code == "agent_not_found")
        // The caller's own pane has no agent.
        #expect(await fixture.route("agent.get", from: mine.sessions[0]).error?.code == "agent_not_found")

        // Two hand-started agents of one kind: the alias names neither.
        fixture.run(.codex, in: mine.sessions[0], pid: 4_100_001)
        fixture.monitor.tick()
        let ambiguous = await fixture.route("agent.get", from: mine.sessions[0], ["alias": .string("codex")])
        #expect(ambiguous.error?.code == "ambiguous_alias")
    }

    @Test func promptsAreGuarded() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        #expect(await fixture.route("agent.prompt", from: session, ["text": .string("hi")]).error?.code == "agent_not_found")
        _ = await fixture.route("agent.start", from: session, ["alias": .string("a"), "kind": .string("claude")])
        // Declared but not running yet.
        #expect(await fixture.route("agent.prompt", from: session, ["text": .string("hi")]).error?.code == "agent_not_running")
        fixture.run(.claude, in: session, pid: 4_000_010)
        fixture.monitor.tick()
        let surface = fixture.surface(session)
        let before = surface.sentText.count
        #expect(await fixture.route("agent.prompt", from: session, ["text": .string("a\u{1B}]52;c;x\u{07}")]).error?.code
            == "invalid_prompt")
        #expect(await fixture.route("agent.prompt", from: session, ["text": .string("")]).error?.code == "invalid_prompt")
        #expect(surface.sentText.count == before)

        #expect(await fixture.route("agent.prompt", from: session, ["text": .string("fix the bug")]).ok)
        #expect(Array(surface.sentText.suffix(2)) == ["fix the bug", "\r"])
        #expect(fixture.monitor.status(for: session.id)?.phase == .working)
        #expect(await fixture.route("agent.prompt", from: session, ["text": .string("one\r\ntwo")]).ok)
        #expect(surface.pastes == ["one\ntwo"])

        // Blocked takes no guarded prompt.
        _ = await fixture.route("agent.report", from: session, ["state": .string("blocked")])
        #expect(await fixture.route("agent.prompt", from: session, ["text": .string("go")]).error?.code == "agent_not_ready")
    }

    @Test func reportsAreUntrustedAndOnlyEverAboutTheCallersPane() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let project = fixture.workspace.newProject()
        project.newSession()
        let (caller, other) = (project.sessions[0], project.sessions[1])
        // A plain shell cannot make itself an agent.
        #expect(await fixture.route("agent.report", from: caller, ["state": .string("blocked")]).error?.code
            == "agent_not_recognized")
        fixture.run(.claude, in: caller, pid: 4_000_020)
        fixture.run(.claude, in: other, pid: 4_000_030)
        fixture.monitor.tick()

        func code(_ params: [String: KeroJSONValue]) async -> String? {
            await fixture.route("agent.report", from: caller, params).error?.code
        }
        #expect(await code(["state": .string("created")]) == "invalid_params")
        #expect(await code(["state": .string("<b>done</b>")]) == "invalid_params")
        #expect(await code([:]) == "invalid_params")
        #expect(await code(["state": .string("blocked"), "reason": .string(String(repeating: "x", count: 4_097))])
            == "invalid_params")

        // A pane ID in the report is ignored: it describes the caller.
        let otherPane = try #require(project.tabs[1].allPanes.first?.id.uuidString)
        let markup = "<span foreground='red'>pwned</span> & \u{202E}"
        let report = await fixture.route("agent.report", from: caller, [
            "state": .string("blocked"), "reason": .string(markup), "pane_id": .string(otherPane),
        ])
        #expect(report.ok)
        #expect(fixture.monitor.status(for: caller.id)?.phase == .blocked)
        // Kept as text, markup and all — only the bidirectional override is
        // dropped, so the reason cannot reorder what is drawn after it.
        #expect(fixture.monitor.status(for: caller.id)?.reason == "<span foreground='red'>pwned</span> & ")
        #expect(fixture.monitor.status(for: other.id)?.phase == .idle)

        // The reporter chain is bounded and must name the pane's agent.
        let chain: [KeroJSONValue] = [.number(-5), .string("1"), .number(9e12)]
            + Array(repeating: .number(99), count: 100)
        #expect(AutomationRouter.reporterPIDs(KeroAutomationRequest(
            version: 1, id: "x", method: "agent.report", token: "", terminalID: "",
            params: ["reporter_pids": .array(chain)]
        ))?.count == 29)
        #expect(await code(["state": .string("idle"), "reporter_pids": .array([.number(7)])]) == "agent_not_recognized")
        #expect(await code(["state": .string("idle"), "reporter_pids": .array([.number(4_000_020)])]) == nil)
    }

    @Test func subagentReportsAreBounded() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        fixture.run(.claude, in: session, pid: 4_000_040)
        fixture.monitor.tick()
        func code(_ params: [String: KeroJSONValue]) async -> String? {
            await fixture.route("agent.subagents", from: session, params).error?.code
        }
        #expect(await code(["change": .string("start"), "id": .string("a")]) == "invalid_params")
        #expect(await code(["change": .string("start"), "id": .string(String(repeating: "i", count: 257)),
                            "type": .string("Explore")]) == "invalid_params")
        #expect(await code(["change": .string("explode")]) == "invalid_params")
        #expect(await code(["change": .string("remaining")]) == "invalid_params")
        #expect(await code(["change": .string("start"), "id": .string("a"), "type": .string(String(repeating: "T", count: 500))])
            == nil)
        let got = await fixture.route("agent.get", from: session)
        let subagents = try #require(got.result?["agent"]?["subagents"]?.arrayValue)
        #expect(subagents.count == 1)
        #expect(subagents[0]["type"]?.stringValue?.count == 80)
        #expect(await code(["change": .string("remaining"), "count": .number(0)]) == nil)
        #expect(await fixture.route("agent.get", from: session).result?["agent"]?["subagents"]?.arrayValue?.isEmpty == true)
    }

    @Test func aReadOfAWorkingFullScreenAgentWaitsForItToSettle() async throws {
        let fixture = try AgentRouterFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        _ = await fixture.route("agent.start", from: session, ["alias": .string("a"), "kind": .string("claude")])
        fixture.run(.claude, in: session, pid: 4_000_050)
        fixture.monitor.tick()
        _ = await fixture.route("agent.prompt", from: session, ["text": .string("go")])
        fixture.surface(session).visibleText = "working…"
        let early = await fixture.route("pane.read", from: session, ["require_idle_agent": .bool(true)])
        #expect(early.error?.code == "agent_not_idle")
        // Without the flag, or once settled, the read is the screen.
        #expect(await fixture.route("pane.read", from: session).ok)
        _ = await fixture.route("agent.report", from: session, ["state": .string("idle")])
        #expect(await fixture.route("pane.read", from: session, ["require_idle_agent": .bool(true)]).ok)
    }
}
