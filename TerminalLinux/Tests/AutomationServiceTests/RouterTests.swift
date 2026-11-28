//
//  RouterTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import AutomationService

/// Every `+pane` method against the model with fake terminals, called the
/// way the socket calls it: a request carrying the capability a pane's
/// shell was given.
struct RouterTests {
    // MARK: - Authorization

    @Test func aPaneCapabilityResolvesOnlyWithItsOwnSession() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let first = fixture.workspace.newProject().sessions[0]
        let second = fixture.workspace.newProject().sessions[0]

        let own = await fixture.service.router.route(fixture.request("pane.current", from: first))
        #expect(own.ok)
        #expect(own.result?["terminal_id"]?.stringValue == first.id.uuidString)
        #expect(own.result?["is_caller"]?.boolValue == true)

        // The first pane's token sent under the second pane's ID.
        var borrowed = fixture.request("pane.current", from: first)
        borrowed = KeroAutomationRequest(
            version: 1, id: "x", method: "pane.current", token: borrowed.token,
            terminalID: second.id.uuidString, params: [:]
        )
        #expect(await fixture.service.router.route(borrowed).error?.code == "unauthorized")

        let forged = KeroAutomationRequest(
            version: 1, id: "y", method: "pane.list", token: "0", terminalID: first.id.uuidString, params: [:]
        )
        #expect(await fixture.service.router.route(forged).error?.code == "unauthorized")

        let future = KeroAutomationRequest(
            version: 2, id: "z", method: "pane.list", token: "0", terminalID: "", params: [:]
        )
        #expect(await fixture.service.router.route(future).error?.code == "unsupported_version")
    }

    @Test func aCapabilityEndsWithItsTerminal() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let project = fixture.workspace.newProject()
        let session = project.sessions[0]
        let request = fixture.request("pane.current", from: session)
        #expect(await fixture.service.router.route(request).ok)

        project.closeContent(.session(session))
        #expect(session.hasExited)
        #expect(await fixture.service.router.route(request).error?.code == "unauthorized")
        fixture.service.capabilities.prune()
        #expect(fixture.service.capabilities.grantCount == 0)
    }

    @Test func theLaunchSecretOpensProjectsAndNothingElse() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let launch = fixture.environment(of: session)[AutomationEnvironment.cliToken] ?? ""
        #expect(!launch.isEmpty)

        func request(_ method: String, _ params: [String: KeroJSONValue] = [:]) -> KeroAutomationRequest {
            KeroAutomationRequest(version: 1, id: method, method: method, token: launch, terminalID: "", params: params)
        }
        for method in ["pane.list", "pane.run", "pane.read", "debug.state", "protocol.info"] {
            #expect(await fixture.service.router.route(request(method)).error?.code == "unauthorized")
        }

        var presented = 0
        fixture.service.presentWindow = { presented += 1 }
        let opened = await fixture.service.router.route(request("app.openProject", [
            "arguments": .array([.string("htop")]), "directory": .string("/usr"), "path": .string("/opt/bin:/usr/bin"),
        ]))
        #expect(opened.ok)
        #expect(presented == 1)
        let project = try #require(fixture.workspace.selectedProject)
        #expect(opened.result?["projects"]?.arrayValue?.first?["project_id"]?.stringValue == project.id.uuidString)
        #expect(project.sessions[0].launch == TerminalSessionLaunch(
            workingDirectory: "/usr", commandArguments: ["htop"], environmentPath: "/opt/bin:/usr/bin"
        ))
        // A pane capability does not open projects: that is the launch
        // secret's, as on macOS.
        #expect(await fixture.service.router.route(
            fixture.request("app.openProject", from: session, ["directory": .string("/")])
        ).error?.code == "method_not_found")
    }

    @Test func openingDirectoriesNamesAndPinsEach() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let launch = fixture.environment(of: session)[AutomationEnvironment.cliToken] ?? ""
        func open(_ params: [String: KeroJSONValue]) async -> KeroAutomationResponse {
            await fixture.service.router.route(KeroAutomationRequest(
                version: 1, id: "o", method: "app.openProject", token: launch, terminalID: "", params: params
            ))
        }
        let opened = await open(["directories": .array([.string("/usr"), .string("/tmp")])])
        #expect(opened.result?["projects"]?.arrayValue?.count == 2)
        #expect(fixture.workspace.projects.compactMap(\.customDirectory) == ["/usr", "/tmp"])

        #expect(await open(["directories": .array([.string("usr")])]).error?.code == "invalid_params")
        #expect(await open(["directories": .array([.string("/no/such/dir")])]).error?.code == "invalid_directory")
        #expect(await open(["arguments": .array([.string("x")]), "directory": .string("relative")])
            .error?.code == "invalid_params")
        let tooMany = KeroJSONValue.array(Array(repeating: .string("a"), count: 257))
        #expect(await open(["arguments": tooMany, "directory": .string("/")]).error?.code == "invalid_params")

        // The argv form checks its directory as the `directories` form
        // does: a shell would start in home, with the missing path recorded.
        let before = fixture.workspace.projects.count
        let file = fixture.temporary.root.appendingPathComponent("plain-file").path
        #expect(FileManager.default.createFile(atPath: file, contents: Data()))
        for directory in ["/no/such/dir", file] {
            let refused = await open(["arguments": .array([.string("htop")]), "directory": .string(directory)])
            #expect(refused.error?.code == "invalid_directory", "\(directory)")
        }
        #expect(await open(["directory": .string("/usr\0/x")]).error?.code == "invalid_params")
        #expect(fixture.workspace.projects.count == before)
    }

    /// After `stop()` nothing reaches the workspace: a request routed then
    /// is refused, and one already waiting inside the router — for a new
    /// pane's shell — is refused when it resumes, typing nothing.
    @Test func nothingActsAfterTheServiceStops() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        let router = fixture.service.router
        surface.foregroundPID = nil // the shell has not started yet
        let run = fixture.request("pane.run", from: session, ["argv": .array([.string("true")])])
        let waiting = Task { await router.route(run) }
        try await Task.sleep(for: .milliseconds(120))

        fixture.service.stop()
        surface.foregroundPID = surface.childPID
        let refused = await waiting.value
        #expect(refused.error?.code == "unavailable")
        #expect(surface.sentText.isEmpty)

        let launch = fixture.environment(of: session)[AutomationEnvironment.cliToken] ?? ""
        let before = fixture.workspace.projects.count
        let open = await router.route(KeroAutomationRequest(
            version: 1, id: "o", method: "app.openProject", token: launch, terminalID: "",
            params: ["directory": .string("/")]
        ))
        #expect(open.error?.code == "unavailable")
        #expect(fixture.workspace.projects.count == before)
    }

    // MARK: - Listing and targets

    @Test func panesAreListedOnlyInTheCallersProject() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let mine = fixture.workspace.newProject()
        let session = mine.sessions[0]
        mine.split(toward: .right)
        let other = fixture.workspace.newProject()

        let listed = await fixture.service.router.route(fixture.request("pane.list", from: session))
        let panes = try #require(listed.result?.arrayValue)
        #expect(panes.count == 2)
        #expect(panes.allSatisfy { $0["project_id"]?.stringValue == mine.id.uuidString })
        #expect(panes.filter { $0["is_caller"]?.boolValue == true }.count == 1)
        #expect(panes[0]["content"]?.stringValue == "terminal")
        #expect(panes[0]["agent"] == .null)

        // A pane in another project is not found, even by its real ID.
        let foreign = other.selectedTab!.focusedPaneID.uuidString
        let get = await fixture.service.router.route(fixture.request("pane.get", from: session, ["pane_id": .string(foreign)]))
        #expect(get.error?.code == "pane_not_found")
        let garbage = await fixture.service.router.route(fixture.request("pane.get", from: session, ["pane_id": .number(3)]))
        #expect(garbage.error?.code == "pane_not_found")

        let info = await fixture.service.router.route(fixture.request("protocol.info", from: session))
        #expect(info.result?["scope"]?.stringValue == "project")
        #expect(info.result?["current_terminal_id"]?.stringValue == session.id.uuidString)
    }

    // MARK: - Split

    @Test func splittingAddsATerminalBesideTheTargetWithoutTakingFocus() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let project = fixture.workspace.newProject()
        let session = project.sessions[0]
        let tab = try #require(project.selectedTab)
        let callerPane = tab.focusedPaneID
        // A second tab selected, so the split must not move selection back.
        let otherTab = project.newSession()
        let selectedBefore = project.selectedTabID

        let split = await fixture.service.router.route(fixture.request("pane.split", from: session, [
            "edge": .string("bottom"), "focus": .bool(false), "cwd": .string("/tmp"),
        ]))
        #expect(split.ok)
        #expect(project.tabs.count == 2)
        #expect(project.selectedTabID == selectedBefore)
        #expect(tab.focusedPaneID == callerPane)
        guard case .split(let node) = tab.layout else { Issue.record("not split"); return }
        #expect(node.axis == .vertical)
        let created = try #require(tab.sessions.first { $0.id != session.id })
        #expect(created.launch.workingDirectory == "/tmp")
        #expect(split.result?["terminal_id"]?.stringValue == created.id.uuidString)
        #expect(split.result?["is_focused"]?.boolValue == false)
        #expect(otherTab.hasExited == false)
        // The new terminal got its own capability.
        #expect(fixture.environment(of: created)[AutomationEnvironment.agentAutomationToken] != nil)
    }

    @Test func aFocusedSplitSelectsTheNewPane() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let first = fixture.workspace.newProject()
        let session = first.sessions[0]
        let second = fixture.workspace.newProject()
        #expect(fixture.workspace.selectedProjectID == second.id)

        let split = await fixture.service.router.route(fixture.request("pane.split", from: session, [
            "edge": .string("left"), "focus": .bool(true),
        ]))
        #expect(split.result?["is_focused"]?.boolValue == true)
        #expect(fixture.workspace.selectedProjectID == first.id)
        let tab = try #require(first.selectedTab)
        #expect(tab.focusedPane?.content.id.uuidString == split.result?["terminal_id"]?.stringValue)
        guard case .split(let node) = tab.layout, case .pane(let leading) = node.first else {
            Issue.record("not split on the left"); return
        }
        #expect(leading.id == tab.focusedPaneID)
    }

    @Test func splitRejectsBadParameters() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        func split(_ params: [String: KeroJSONValue]) async -> String? {
            await fixture.service.router.route(fixture.request("pane.split", from: session, params)).error?.code
        }
        #expect(await split([:]) == "invalid_params")
        #expect(await split(["edge": .string("diagonal")]) == "invalid_params")
        #expect(await split(["edge": .string("right"), "cwd": .string("/no/such")]) == "invalid_directory")
        #expect(await split(["edge": .string("right"), "cwd": .string("tmp")]) == "invalid_directory")
        #expect(await split(["edge": .string("right"), "pane_id": .string(UUID().uuidString)]) == "pane_not_found")
    }

    // MARK: - Run, send, read

    @Test func runQuotesEachArgumentForTheShell() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))

        let ran = await fixture.service.router.route(fixture.request("pane.run", from: session, [
            "argv": .array([.string("echo"), .string("it's $HOME"), .string("a b")]),
        ]))
        #expect(ran.ok)
        #expect(surface.sentText == ["'echo' 'it'\\''s $HOME' 'a b'\r"])

        for argv: KeroJSONValue in [
            .array([]), .array([.string("")]), .array([.string("echo"), .string("\u{1B}[31m")]),
            .array([.string("echo"), .number(1)]), .string("echo"),
        ] {
            let refused = await fixture.service.router.route(fixture.request("pane.run", from: session, ["argv": argv]))
            #expect(refused.error?.code == "invalid_params")
        }
        #expect(surface.sentText.count == 1)
    }

    @Test func runRefusesABusyShell() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        surface.foregroundPID = 4_000_001 // a job in front of the shell
        let busy = await fixture.service.router.route(fixture.request("pane.run", from: session, [
            "argv": .array([.string("true")]),
        ]))
        #expect(busy.error?.code == "shell_busy")
        #expect(surface.sentText.isEmpty)
    }

    @Test func sendIsRawInputWithAnOptionalReturn() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        let sent = await fixture.service.router.route(fixture.request("pane.send", from: session, [
            "text": .string("q\u{1B}"), "enter": .bool(true),
        ]))
        #expect(sent.ok)
        #expect(surface.sentText == ["q\u{1B}", "\r"])

        let large = String(repeating: "x", count: 262_145)
        let refused = await fixture.service.router.route(fixture.request("pane.send", from: session, ["text": .string(large)]))
        #expect(refused.error?.code == "invalid_params")
    }

    @Test func readReturnsTheNewestLinesAsPlainText() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        let surface = try #require(fixture.factory.surface(for: session))
        surface.scrollback = (1...30).map { "\u{1B}[1mline \($0)\u{1B}[0m" }.joined(separator: "\r\n") + "\r\n\r\n\r\n"

        let read = await fixture.service.router.route(fixture.request("pane.read", from: session, [
            "lines": .number(3), "columns": .number(6),
        ]))
        #expect(read.result?["text"]?.stringValue == "line 2\nline 2\nline 3")
        #expect(read.result?["truncated"]?.boolValue == false)
        #expect(read.result?["lines"]?.intValue == 3)
        #expect(read.result?["pane"]?["terminal_id"]?.stringValue == session.id.uuidString)

        // Out-of-range limits are clamped, as on macOS.
        let clamped = await fixture.service.router.route(fixture.request("pane.read", from: session, [
            "lines": .number(100_000), "columns": .number(-4),
        ]))
        #expect(clamped.result?["lines"]?.intValue == 500)
        #expect(clamped.result?["columns"]?.intValue == 1)

        // With no export the viewport is read instead.
        surface.scrollback = nil
        surface.visibleText = "prompt $\n\n"
        let viewport = await fixture.service.router.route(fixture.request("pane.read", from: session))
        #expect(viewport.result?["text"]?.stringValue == "prompt $")
    }

    // MARK: - Agents and the rest

    @Test func agentMethodsAnswerNotAvailable() async throws {
        let fixture = try ServiceFixture()
        defer { fixture.tearDown() }
        let session = fixture.workspace.newProject().sessions[0]
        for method in AutomationRouter.agentMethods.sorted() {
            let response = await fixture.service.router.route(fixture.request(method, from: session))
            #expect(response.error?.code == "not_available", "\(method)")
        }
        #expect(await fixture.service.router.route(fixture.request("pane.explode", from: session))
            .error?.code == "method_not_found")
        // debug.state is the driver's alone.
        #expect(await fixture.service.router.route(fixture.request("debug.state", from: session))
            .error?.code == "method_not_found")
    }

    @Test func theDriverSeesTheWholeWorkspace() async throws {
        let fixture = try ServiceFixture(armed: true)
        defer { fixture.tearDown() }
        let first = fixture.workspace.newProject(directory: "/usr")
        first.split(toward: .right)
        let second = fixture.workspace.newProject()
        let secret = try #require(fixture.service.capabilities.driverSecret)
        func request(_ method: String, _ params: [String: KeroJSONValue] = [:]) -> KeroAutomationRequest {
            KeroAutomationRequest(version: 1, id: method, method: method, token: secret, terminalID: "", params: params)
        }

        let listed = await fixture.service.router.route(request("pane.list"))
        #expect(listed.result?.arrayValue?.count == 3)
        let current = await fixture.service.router.route(request("pane.current"))
        #expect(current.result?["project_id"]?.stringValue == second.id.uuidString)
        #expect(current.result?["is_focused"]?.boolValue == true)
        #expect(current.result?["is_caller"]?.boolValue == false)

        let state = try #require(await fixture.service.router.route(request("debug.state")).result)
        #expect(state["selected_project_id"]?.stringValue == second.id.uuidString)
        let projects = try #require(state["projects"]?.arrayValue)
        #expect(projects.count == 2)
        #expect(projects[0]["custom_directory"]?.stringValue == "/usr")
        let tab = try #require(projects[0]["tabs"]?.arrayValue?.first)
        #expect(tab["layout"]?["split"]?["axis"]?.stringValue == "horizontal")
        let panes = try #require(tab["panes"]?.arrayValue)
        #expect(panes.count == 2)
        #expect(panes[0]["terminal"]?["launch"]?["directory"]?.stringValue == "/usr")
        #expect(state["focused"]?["project_id"]?.stringValue == second.id.uuidString)
    }
}
