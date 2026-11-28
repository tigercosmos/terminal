//
//  ContractReplayTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import AgentModel
import Foundation
import TerminalCore
import TerminalCoreFixtures
import Testing
import WorkspaceModel

@testable import AutomationService

/// TerminalCore's automation cases (`Tests/Fixtures/Automation`) replayed
/// against this router: each request, sent as its caller would send it after
/// its given state is set up, answers with the shape or the error code the
/// case says. The cases are the protocol both frontends speak; a change to
/// this router that moves an answer, or to the cases, fails here.
///
/// Every case is replayed, the ones macOS answers differently included —
/// those differences are Linux's on purpose, listed at the top of
/// `AutomationFixtures.swift`.
struct ContractReplayTests {
    @Test(arguments: try AutomationFixture.load().cases)
    func eachCaseAnswersAsTheProtocolSays(_ item: AutomationFixture.Case) async throws {
        let fixture = try AutomationFixture.load()
        let replay = try ContractReplay()
        defer { replay.tearDown() }

        let response: KeroAutomationResponse
        if let raw = item.raw {
            let path = replay.agents.service.service.socketPath
            let bytes = raw.bytes
            let answer = try await offMain { rawExchange(path, send: bytes) }
            response = try #require(decodeResponse(answer), "\(item.name): no answer on the socket")
        } else {
            // Every case but one with no project at all has the caller's.
            if !item.given.contains("nothing-focused") { _ = replay.caller }
            for given in item.given {
                try await replay.apply(given)
            }
            let params = fixture.resolving(item.params) { replay.placeholders[$0] }
            let unresolved = fixture.placeholders(in: .object(params))
            try #require(unresolved.isEmpty, "\(item.name): nothing stands for \(unresolved.sorted())")
            let request = try replay.request(item, params: params)
            // The peer the socket would have read: this process, unless the
            // case says it is gone.
            response = await replay.router.route(request, peer: replay.peer)
        }

        if let code = item.error {
            #expect(!response.ok, "\(item.name): answered \(response.result.map { "\($0)" } ?? "nothing")")
            #expect(response.error?.code == code, "\(item.name): \(response.error?.code ?? "no error") \(response.error?.message ?? "")")
        } else if let shape = item.result {
            try #require(response.ok, "\(item.name): \(response.error?.code ?? "?"): \(response.error?.message ?? "")")
            let result = try #require(response.result, "\(item.name): no result")
            let mismatch = fixture.mismatch(result, shape)
            #expect(mismatch == nil, "\(item.name): \(mismatch ?? "")")
        }
    }

    /// The replay knows every word the cases may use, so a case that adds a
    /// given or a placeholder fails here until the replay implements it.
    @Test func theReplayImplementsTheWholeVocabulary() throws {
        let fixture = try AutomationFixture.load()
        #expect(ContractReplay.givens == fixture.givens)
        #expect(ContractReplay.placeholders == fixture.placeholders)
        #expect(ContractReplay.callers == fixture.callers)
    }

    /// Every agent state but `created` is one a hook may report, and every
    /// state the protocol names is one a pane snapshot can show: the agent
    /// phases fixture, against this router.
    @Test func everyReportableStateIsTakenAndShown() async throws {
        let phases = try AgentPhaseFixture.load()
        for name in phases.phases {
            let replay = try ContractReplay()
            defer { replay.tearDown() }
            try await replay.apply("agent-running")
            let reported = await replay.router.route(
                replay.agents.service.request("agent.report", from: replay.caller, ["state": .string(name)])
            )
            if phases.reportable.contains(name) {
                #expect(reported.ok, "\(name): \(reported.error?.code ?? "")")
                // Shown as a state the protocol names: an idle after a turn
                // reads as done until the pane is seen.
                let shown = reported.result?["agent"]?["state"]?.stringValue ?? ""
                #expect(phases.phases.contains(shown), "\(name) is shown as \(shown)")
            } else {
                #expect(reported.error?.code == "invalid_params", "\(name)")
            }
        }
    }
}

/// One case's app: a workspace with fake terminals, an armed service (for
/// the driver), the agent monitor with scripted process recognition, the
/// theme control and catalog — what `given` then takes away or adds to.
@MainActor
final class ContractReplay {
    static let givens: Set<String> = [
        "second-terminal", "other-project", "file-pane", "diff-pane", "shell-busy", "nothing-focused", "agent",
        "agent-running", "agent-blocked", "agent-working", "two-codex-agents", "other-agent", "no-agent-monitor",
        "no-theme-control", "no-theme-catalog", "theme-preview-by-other", "peer-gone", "reads-busy",
        "caller-window-closed", "stopped",
    ]
    static let placeholders: Set<String> = [
        "$pane.caller", "$pane.other", "$pane.file", "$pane.diff", "$pane.foreign", "$pane.missing",
        "$dir.existing", "$dir.missing", "$pid.self",
    ]
    static let callers: Set<String> = ["terminal", "driver", "launcher", "forged"]

    let agents: AgentRouterFixture
    let themes = ThemeControlLog()
    private(set) var placeholders: [String: KeroJSONValue] = [:]
    /// The process on the socket's other end, as the socket reads it.
    private(set) var peer = AutomationProcessIdentity.current(pid: getpid())
    private var applied: Set<String> = []
    private var caller_: TerminalSession?
    private var other: TerminalSession?

    init() throws {
        agents = try AgentRouterFixture(armed: true)
        router.themePreviews.control = themes.control
        router.themeCatalog = { AutomationThemeCatalog(isDark: true, selectedDark: "Nord", selectedLight: "GitHub") }
        let root = agents.service.temporary.root
        placeholders["$pane.missing"] = .string(UUID().uuidString)
        placeholders["$dir.existing"] = .string(root.path)
        placeholders["$dir.missing"] = .string(root.appendingPathComponent("no-such-directory").path)
        placeholders["$pid.self"] = .number(Double(getpid()))
    }

    var router: AutomationRouter { agents.service.service.router }
    var workspace: Workspace { agents.workspace }

    /// The pane whose capability a `terminal` case sends: the first
    /// project's first terminal, made on first use.
    var caller: TerminalSession {
        if let caller_ { return caller_ }
        let session = workspace.newProject().sessions[0]
        caller_ = session
        placeholders["$pane.caller"] = paneID(of: session)
        return session
    }

    func tearDown() { agents.tearDown() }

    func request(_ item: AutomationFixture.Case, params: [String: KeroJSONValue]) throws -> KeroAutomationRequest {
        let method = try #require(item.method)
        let capabilities = agents.service.service.capabilities
        let token: String
        var terminalID = ""
        switch item.caller {
        case "terminal":
            let environment = agents.service.environment(of: caller)
            token = environment[AutomationEnvironment.agentAutomationToken] ?? ""
            terminalID = environment[AutomationEnvironment.sessionID] ?? ""
        case "driver":
            token = try #require(capabilities.driverSecret, "the service is armed")
        case "launcher":
            token = capabilities.launchSecret
        case "forged":
            token = "0"
            terminalID = caller.id.uuidString
        default:
            Issue.record("\(item.name): no caller \(item.caller ?? "nil")")
            token = ""
        }
        return KeroAutomationRequest(
            version: item.version, id: item.name, method: method, token: token, terminalID: terminalID, params: params
        )
    }

    /// Sets up `given`, and what it builds on, once.
    func apply(_ given: String) async throws {
        guard applied.insert(given).inserted else { return }
        let project = { [unowned self] in workspace.projects.first { $0.sessions.contains { $0 === self.caller } }! }
        switch given {
        case "nothing-focused":
            // No project is made: the driver's request finds no pane.
            precondition(caller_ == nil, "nothing-focused comes before anything that makes the caller")
        case "second-terminal":
            let session = project().newSession()
            other = session
            placeholders["$pane.other"] = paneID(of: session)
        case "other-project":
            _ = caller
            let session = workspace.newProject().sessions[0]
            placeholders["$pane.foreign"] = paneID(of: session)
        case "file-pane":
            let path = agents.service.temporary.root.appendingPathComponent("notes.txt").path
            _ = FileManager.default.createFile(atPath: path, contents: Data("notes\n".utf8))
            let file = project().openFile(path)
            placeholders["$pane.file"] = paneID(ofContent: file.id)
        case "diff-pane":
            // A directory that is no repository: the pane is a diff whatever
            // it would show.
            let repository = GitDirectory(agents.service.temporary.root.path)
            let diff = project().openDiff(repository: repository, path: "a.txt", staged: false, untracked: false)
            placeholders["$pane.diff"] = paneID(ofContent: diff.id)
        case "shell-busy":
            agents.surface(caller).foregroundPID = 1_234
        case "agent":
            let started = await agents.route("agent.start", from: caller, ["alias": .string("a1"), "kind": .string("claude")])
            try #require(started.ok, "agent.start: \(started.error?.code ?? "")")
        case "agent-running":
            try await apply("agent")
            agents.run(.claude, in: caller, pid: 4_000_100)
            agents.monitor.tick()
        case "agent-blocked":
            try await apply("agent-running")
            let reported = await agents.route("agent.report", from: caller, ["state": .string("blocked")])
            try #require(reported.ok, "agent.report: \(reported.error?.code ?? "")")
        case "agent-working":
            try await apply("agent-running")
            let prompted = await agents.route("agent.prompt", from: caller, ["text": .string("go")])
            try #require(prompted.ok, "agent.prompt: \(prompted.error?.code ?? "")")
            agents.surface(caller).visibleText = "working…"
        case "two-codex-agents":
            try await apply("second-terminal")
            agents.run(.codex, in: caller, pid: 4_100_001)
            agents.run(.codex, in: try #require(other), pid: 4_100_002)
            agents.monitor.tick()
        case "other-agent":
            try await apply("second-terminal")
            let started = await agents.route(
                "agent.start", from: try #require(other), ["alias": .string("taken"), "kind": .string("codex")]
            )
            try #require(started.ok, "agent.start: \(started.error?.code ?? "")")
        case "no-agent-monitor":
            agents.service.service.agents = nil
        case "no-theme-control":
            router.themePreviews.control = nil
        case "no-theme-catalog":
            router.themeCatalog = nil
        case "theme-preview-by-other":
            let shown = await router.route(KeroAutomationRequest(
                version: 1, id: "given", method: "theme.preview",
                token: agents.service.service.capabilities.launchSecret, terminalID: "",
                params: [
                    "id": .string("other"), "appearance": .string("dark"), "theme": .string("Nord"),
                ]
            ), peer: peer)
            try #require(shown.ok, "theme.preview: \(shown.error?.code ?? "")")
        case "peer-gone":
            peer = nil
        case "reads-busy":
            // A read holds the turn and the last one cost something, so the
            // next would wait longer than the zero this pacer allows.
            let pacer = AutomationReadPacer(share: 0.5, maximumWait: .zero)
            router.readPacer = pacer
            _ = await pacer.begin()
            pacer.end(cost: .milliseconds(10))
            _ = await pacer.begin()
        case "caller-window-closed":
            _ = caller
            router.workspaces = { [] }
        case "stopped":
            _ = caller
            agents.service.service.stop()
        default:
            Issue.record("no given \(given)")
        }
    }

    private func paneID(of session: TerminalSession) -> KeroJSONValue {
        paneID(ofContent: session.id)
    }

    private func paneID(ofContent id: UUID) -> KeroJSONValue {
        for project in workspace.projects {
            for tab in project.tabs {
                if let pane = tab.paneID(forContent: id) { return .string(pane.uuidString) }
            }
        }
        Issue.record("no pane holds \(id)")
        return .null
    }
}

extension AutomationFixture.Case: @retroactive CustomTestStringConvertible {
    public var testDescription: String { name }
}
