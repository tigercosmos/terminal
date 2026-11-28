//
//  AutomationRouter.swift
//  TerminalLinux
//
//  Ported from terminal/KeroAutomationRouter.swift and the request checks of
//  terminal/TerminalCLIService.swift (`handleAgentAutomation`, `handle`) at
//  c8401e4.
//

import AgentModel
import Foundation
import TerminalCore
import WorkspaceModel

/// Answers automation requests against the workspace, on the main actor.
///
/// A terminal's capability resolves to that terminal and therefore to one
/// project: targets are searched only inside it, so no request can reach
/// another project by guessing a UUID — the macOS rule, unchanged. The
/// launch secret reaches only `app.openProject` and the `theme.*` methods
/// (`AutomationRouter+Theme.swift`); the driver
/// secret of an armed debug build reaches the whole workspace and
/// `debug.state`.
///
/// The method names, parameters, limits, error codes and result shapes are
/// the macOS router's, so scripts and agent skills written there work here.
/// What differs is listed at each method. The agent methods are answered by
/// the app's agent monitor (`agents`), and `not_available` without one.
///
/// Ownership: the service owns the router; the router holds the workspace
/// strongly (the app owns both for its whole run) and reads the model only
/// through its public API.
public final class AutomationRouter {
    /// The workspace a request that names no pane acts on — a project
    /// opened from the command line, the driver's own pane, `debug.state`:
    /// the front window's, as macOS acts on its key window
    /// (`keyWindowManager`). See `currentWorkspace`.
    public var workspace: Workspace { currentWorkspace() }
    /// The front window's workspace, set by the app; the default is the one
    /// the router was made with.
    public var currentWorkspace: @MainActor () -> Workspace
    /// Every window's workspace, where a terminal's capability is resolved
    /// and the driver's panes are found — macOS searches every window's
    /// manager. Set by the app; the default is the one the router was made
    /// with.
    public var workspaces: @MainActor () -> [Workspace]
    let capabilities: AutomationCapabilities

    /// Brings the window forward after a project opens from the command
    /// line — macOS `makeKeyAndOrderFront`. Set by the app.
    public var presentWindow: (@MainActor () -> Void)?
    /// The themes `terminal +themes --list` prints; nil answers
    /// `not_available`. Set by the app, which knows the appearance.
    public var themeCatalog: (@MainActor () -> AutomationThemeCatalog)?
    /// The `terminal +themes` preview; its `control` is set by the app.
    public let themePreviews = AutomationThemePreviews()
    /// The panes' agents, which the `agent.*` methods read and drive; nil
    /// answers them `not_available`. Set by the app, which owns it.
    public var agents: AgentMonitor?
    /// Takes turns for `pane.read`, whose cost grows with the terminal it
    /// reads, so polling can only use a share of the main loop. Variable
    /// only so a test can make the turn far off (`ContractReplayTests`).
    var readPacer = AutomationReadPacer()
    /// Set when the service stops, at quit: from then on nothing acts on the
    /// workspace, which is going away. A method that waits (for a new
    /// pane's shell) checks it again once it resumes, before it acts.
    var isStopped = false

    /// The methods macOS answers that need the agent state machine.
    static let agentMethods: Set<String> = [
        "agent.list", "agent.get", "agent.start", "agent.prompt", "agent.report", "agent.subagents",
    ]

    init(workspace: Workspace, capabilities: AutomationCapabilities) {
        currentWorkspace = { [workspace] in workspace }
        workspaces = { [workspace] in [workspace] }
        self.capabilities = capabilities
    }

    /// Where a pane is: its project, tab and the pane itself.
    struct PaneContext {
        let project: Project
        let tab: PaneTab
        let pane: Pane

        var session: TerminalSession? {
            guard case .session(let session) = pane.content else { return nil }
            return session
        }
    }

    /// Whose request this is, with the pane it defaults to and the panes it
    /// may name.
    struct CallerContext {
        let caller: AutomationCaller
        /// The invoking terminal's pane; for the driver, the focused pane,
        /// which may be none.
        let pane: PaneContext?
        /// Where `pane_id` is searched: the caller's project, or every
        /// project for the driver.
        let scope: [PaneContext]
    }

    // MARK: - Routing

    /// - Parameter peer: the process on the socket's other end, which a
    ///   theme preview belongs to; nil for a request routed in process.
    public func route(_ request: KeroAutomationRequest, peer: AutomationProcessIdentity? = nil) async -> KeroAutomationResponse {
        guard !isStopped else { return stopped(request) }
        guard request.version == 1 else {
            return failure(request, "unsupported_version", "Terminal supports automation protocol version 1.")
        }
        guard let caller = capabilities.caller(token: request.token, terminalID: request.terminalID) else {
            return failure(request, "unauthorized", "The terminal automation capability is invalid or expired.")
        }

        switch caller {
        case .launcher:
            switch request.method {
            case "app.openProject": return openProject(request)
            case "theme.list": return listThemes(request)
            case "theme.preview": return previewTheme(request, peer: peer)
            case "theme.save": return saveTheme(request, peer: peer)
            case "theme.cancel": return cancelThemePreview(request, peer: peer)
            default:
                return failure(
                    request, "unauthorized", "The Terminal launch token does not authorize \(request.method)."
                )
            }
        case .terminal, .driver:
            break
        }

        guard let context = callerContext(caller) else {
            return failure(request, "caller_closed", "The terminal that owned this capability is no longer open.")
        }
        let isDriver = if case .driver = caller { true } else { false }

        switch request.method {
        case "protocol.info":
            return success(request, .object([
                "version": .number(1),
                "scope": .string(isDriver ? "workspace" : "project"),
                "current_terminal_id": context.pane?.session.map { .string($0.id.uuidString) } ?? .null,
                "reads_mark_seen": .bool(false),
                "split_focus_default": .bool(false),
            ]))

        case "pane.current":
            guard let pane = context.pane else { return noFocusedPane(request) }
            return success(request, paneSnapshot(pane, context: context))

        case "pane.list":
            return success(request, .array(context.scope.map { paneSnapshot($0, context: context) }))

        case "pane.get":
            guard let target = targetPane(request, context: context) else { return paneNotFound(request) }
            return success(request, paneSnapshot(target, context: context))

        case "pane.split":
            return splitPane(request, context: context)

        case "pane.run":
            return await runInPane(request, context: context)

        case "pane.send":
            return await sendToPane(request, context: context)

        case "pane.read":
            return await readPane(request, context: context)

        case "app.openProject" where isDriver:
            return openProject(request)

        case "theme.list" where isDriver:
            return listThemes(request)

        case "theme.preview" where isDriver:
            return previewTheme(request, peer: peer)

        case "theme.save" where isDriver:
            return saveTheme(request, peer: peer)

        case "theme.cancel" where isDriver:
            return cancelThemePreview(request, peer: peer)

        case "debug.state" where isDriver:
            return success(request, debugState())

        case let method where Self.agentMethods.contains(method):
            guard let agents, let response = await routeAgent(request, context: context, agents: agents) else {
                return failure(
                    request, "not_available", "\(method) needs Terminal's agent integration, which is not running."
                )
            }
            return response

        default:
            return failure(request, "method_not_found", "Unknown automation method \(request.method).")
        }
    }

    private func callerContext(_ caller: AutomationCaller) -> CallerContext? {
        switch caller {
        case .terminal(let session):
            guard let pane = context(forSession: session.id) else { return nil }
            return CallerContext(caller: caller, pane: pane, scope: contexts(in: pane.project))
        case .driver:
            let focused = workspace.selectedProject.flatMap { project in
                project.selectedTab.flatMap { tab in
                    tab.focusedPane.map { PaneContext(project: project, tab: tab, pane: $0) }
                }
            }
            let projects = workspaces().flatMap(\.projects)
            return CallerContext(caller: caller, pane: focused, scope: projects.flatMap(contexts(in:)))
        case .launcher:
            return nil
        }
    }

    // MARK: - Finding panes

    /// The pane `pane_id` names within the caller's scope, else the caller's
    /// own pane. A `pane_id` that is not a UUID names nothing.
    func targetPane(_ request: KeroAutomationRequest, context: CallerContext) -> PaneContext? {
        guard let value = request.params["pane_id"] else { return context.pane }
        guard let string = value.stringValue, let id = UUID(uuidString: string) else { return nil }
        return context.scope.first { $0.pane.id == id }
    }

    func context(forSession id: UUID) -> PaneContext? {
        for project in workspaces().flatMap(\.projects) {
            for tab in project.tabs {
                for pane in tab.allPanes {
                    guard case .session(let session) = pane.content, session.id == id else { continue }
                    return PaneContext(project: project, tab: tab, pane: pane)
                }
            }
        }
        return nil
    }

    func contexts(in project: Project) -> [PaneContext] {
        project.tabs.flatMap { tab in tab.allPanes.map { PaneContext(project: project, tab: tab, pane: $0) } }
    }

    // MARK: - Snapshots

    /// One pane as `+pane` prints it: the macOS keys, `agent` among them —
    /// null without an agent in the pane, or without an agent monitor.
    func paneSnapshot(_ target: PaneContext, context: CallerContext) -> KeroJSONValue {
        // Names, titles and directories are whatever a shell or a program
        // in it reported — a title can be 64 KiB — so each is bounded, and
        // a list of every pane in a project stays well inside what a client
        // accepts.
        var object: [String: KeroJSONValue] = [
            "project_id": .string(target.project.id.uuidString),
            "project_name": Self.bounded(target.project.name),
            "tab_id": .string(target.tab.id.uuidString),
            "pane_id": .string(target.pane.id.uuidString),
            "content": .string(Self.contentKind(target.pane.content)),
            "title": Self.bounded(target.pane.content.title),
            "is_caller": .bool(target.pane.id == context.pane?.pane.id && Self.isTerminal(context.caller)),
            "is_focused": .bool(isFocused(target)),
        ]
        if let session = target.session {
            object["terminal_id"] = .string(session.id.uuidString)
            object["cwd"] = Self.bounded(session.currentDirectoryPath, maxBytes: Self.maximumPathBytes)
            object["shell_available"] = .bool(session.isShellAvailableForAutomation)
            object["exited"] = .bool(session.hasExited)
            object["agent"] = agentSnapshot(for: session)
        }
        return .object(object)
    }

    /// The workspace of the window `project` is in; the current one when
    /// none holds it.
    func workspace(holding project: Project) -> Workspace {
        workspaces().first { $0.projects.contains { $0 === project } } ?? workspace
    }

    /// Focused in its own window, as macOS asks each window's manager.
    func isFocused(_ target: PaneContext) -> Bool {
        workspace(holding: target.project).selectedProjectID == target.project.id
            && target.project.selectedTabID == target.tab.id
            && target.tab.focusedPaneID == target.pane.id
    }

    static func contentKind(_ content: PaneContent) -> String {
        switch content {
        case .session: "terminal"
        case .file: "file"
        case .browser: "browser"
        case .diff: "diff"
        case .compare: "compare"
        }
    }

    private static func isTerminal(_ caller: AutomationCaller) -> Bool {
        if case .terminal = caller { return true }
        return false
    }

    // MARK: - Bounds

    /// The most one title, name or other label in a response may hold.
    static let maximumLabelBytes = 1_024
    /// The most one path in a response may hold: Linux's `PATH_MAX`.
    static let maximumPathBytes = 4_096

    /// Untrusted text for a response, as a JSON string of at most `maxBytes`
    /// UTF-8 bytes, cut between scalars (TerminalCore's `UntrustedText`).
    nonisolated static func bounded(_ value: String, maxBytes: Int = maximumLabelBytes) -> KeroJSONValue {
        .string(UntrustedText.prefix(value, maxBytes: maxBytes))
    }

    /// Untrusted text that the app keeps and shows as one line of plain
    /// text — a hook's subagent type, its ids, its reason: cut to `maxBytes`,
    /// then TerminalCore's `UntrustedText.plainLine` — every control
    /// character a space, so a line break cannot add a line to a sidebar row
    /// and words stay apart; every bidirectional control dropped, so the
    /// text cannot reorder what is drawn after it. The plain form never
    /// lengthens the text, so the bound taken first still holds.
    nonisolated static func label(_ value: String, maxBytes: Int) -> String {
        UntrustedText.plainLine(UntrustedText.prefix(value, maxBytes: maxBytes))
    }

    // MARK: - Replies

    func success(_ request: KeroAutomationRequest, _ result: KeroJSONValue) -> KeroAutomationResponse {
        .success(id: request.id, result: result)
    }

    func failure(_ request: KeroAutomationRequest, _ code: String, _ message: String) -> KeroAutomationResponse {
        .failure(id: request.id, code: code, message: message)
    }

    func paneNotFound(_ request: KeroAutomationRequest) -> KeroAutomationResponse {
        failure(request, "pane_not_found", "No matching pane exists in this project.")
    }

    /// The driver asked for the focused pane while no pane is focused — no
    /// project open, or one with no tabs. A terminal caller always has one.
    func noFocusedPane(_ request: KeroAutomationRequest) -> KeroAutomationResponse {
        failure(request, "pane_not_found", "No pane is focused.")
    }

    /// The answer to anything after `isStopped`: the app is quitting.
    func stopped(_ request: KeroAutomationRequest) -> KeroAutomationResponse {
        failure(request, "unavailable", "Terminal is quitting.")
    }
}
