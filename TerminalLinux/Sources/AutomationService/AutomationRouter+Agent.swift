//
//  AutomationRouter+Agent.swift
//  TerminalLinux
//
//  Ported from terminal/KeroAutomationRouter.swift (`agent.list`, `agent.get`,
//  `startAgent`, `promptAgent`, `reportAgent`, `reporterPIDs`,
//  `reportSubagents`, `targetAgent`, `ambiguousAlias`, `agentSnapshot`,
//  `isValidAlias`, `isSafePromptText`) at c8401e4.
//

import AgentModel
import Foundation
import TerminalCore
import TerminalSurface
import WorkspaceModel

extension AutomationRouter {
    /// Answers the `agent.*` methods, or nil for any other. Every request is
    /// already authenticated and scoped: `context` is the caller's project
    /// (the whole workspace for the driver), and a report can only ever
    /// describe the caller's own pane.
    func routeAgent(
        _ request: KeroAutomationRequest, context: CallerContext, agents: AgentMonitor
    ) async -> KeroAutomationResponse? {
        switch request.method {
        case "agent.list":
            let listed = context.scope.compactMap { pane -> KeroJSONValue? in
                guard let session = pane.session, agents.status(for: session.id) != nil else { return nil }
                return paneSnapshot(pane, context: context)
            }
            return success(request, .array(listed))

        case "agent.get":
            if let ambiguous = ambiguousAlias(request, context: context, agents: agents) { return ambiguous }
            guard let target = targetAgent(request, context: context, agents: agents) else {
                return agentNotFound(request)
            }
            return success(request, paneSnapshot(target, context: context))

        case "agent.start":
            return await startAgent(request, context: context, agents: agents)

        case "agent.prompt":
            return promptAgent(request, context: context, agents: agents)

        case "agent.report":
            return reportAgent(request, context: context, agents: agents)

        case "agent.subagents":
            return reportSubagents(request, context: context, agents: agents)

        default:
            return nil
        }
    }

    // MARK: - agent.start

    private func startAgent(
        _ request: KeroAutomationRequest, context: CallerContext, agents: AgentMonitor
    ) async -> KeroAutomationResponse {
        guard let target = targetPane(request, context: context), let session = target.session else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        await session.waitForAutomationShellLaunch()
        // The app may have begun quitting while this waited.
        guard !isStopped else { return stopped(request) }
        guard session.isShellAvailableForAutomation else {
            return failure(request, "shell_busy", "Agents can start only in an existing terminal with an available shell.")
        }
        guard agents.status(for: session.id) == nil else {
            return failure(request, "agent_already_declared", "This terminal already has an active or pending agent.")
        }
        guard let alias = request.params["alias"]?.stringValue, AgentMonitor.isValidAlias(alias) else {
            return failure(
                request, "invalid_alias", "alias must be 1 to 64 ASCII letters, numbers, dots, underscores, or hyphens."
            )
        }
        guard let kindName = request.params["kind"]?.stringValue, let kind = KeroAgentKind(rawValue: kindName) else {
            return failure(
                request, "invalid_agent_kind",
                "Supported kinds: \(KeroAgentKind.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        let duplicate = target.project.sessions.contains {
            $0.id != session.id && agents.status(for: $0.id)?.alias == alias
        }
        guard !duplicate else {
            return failure(request, "alias_in_use", "Another agent in this project already uses alias \(alias).")
        }
        // Absent is no arguments; anything else must be a list of strings —
        // a string or a list holding a number is refused rather than read
        // as none, which would start the agent without what was asked for.
        var extra: [String] = []
        if let value = request.params["argv"] {
            guard let strings = Self.stringArray(value) else {
                return failure(request, "invalid_params", "argv must be an array of strings.")
            }
            extra = strings
        }
        guard extra.count <= 128, extra.allSatisfy({ $0.utf8.count <= 16_384 && ShellText.isSafeToType($0) }) else {
            return failure(
                request, "invalid_params",
                "Agent arguments exceed the protocol limits or contain terminal control characters."
            )
        }

        agents.declare(session, alias: alias, kind: kind)
        let command = ([kind.executable] + extra).map(ShellText.quoted).joined(separator: " ")
        session.sendCommand(command + "\r")
        if request.params["focus"]?.boolValue == true { workspace(holding: target.project).revealSession(id: session.id) }
        return success(request, paneSnapshot(target, context: context))
    }

    // MARK: - agent.prompt

    private func promptAgent(
        _ request: KeroAutomationRequest, context: CallerContext, agents: AgentMonitor
    ) -> KeroAutomationResponse {
        if let ambiguous = ambiguousAlias(request, context: context, agents: agents) { return ambiguous }
        guard let target = targetAgent(request, context: context, agents: agents), let session = target.session,
              let status = agents.status(for: session.id)
        else { return agentNotFound(request) }
        guard [.created, .working, .idle, .done].contains(status.phase) else {
            return failure(
                request, "agent_not_ready",
                "\(status.alias) is \(status.phase.rawValue); guarded prompts require created, working, idle, or done. Use +pane send for explicit raw input."
            )
        }
        guard agents.isAgentRunning(session, kind: status.kind) else {
            return failure(
                request, "agent_not_running",
                "\(status.alias) has exited; start it again before sending a guarded prompt."
            )
        }
        guard let prompt = request.params["text"]?.stringValue, !prompt.isEmpty, prompt.utf8.count <= 262_144,
              Self.isSafePromptText(prompt)
        else {
            return failure(
                request, "invalid_prompt",
                "Prompt text must be non-empty, contain no terminal control characters, and fit within 256 KiB."
            )
        }
        let normalized = prompt.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.contains("\n") {
            // A paste, not markers typed by hand: typed input turns each
            // newline into a Return, which would submit the prompt one line
            // at a time.
            agents.environment.sendPaste(session, normalized)
        } else {
            session.sendCommand(normalized)
        }
        session.sendCommand("\r")
        agents.markPrompted(session)
        return success(request, paneSnapshot(target, context: context))
    }

    // MARK: - agent.report, agent.subagents

    /// A hook's lifecycle report (`terminal +agent _integration`). Untrusted:
    /// any program in the pane can send one, so it names no pane — it is
    /// always about the caller's own — its state must be one of the names,
    /// and its reason is bounded and only ever shown as plain text.
    private func reportAgent(
        _ request: KeroAutomationRequest, context: CallerContext, agents: AgentMonitor
    ) -> KeroAutomationResponse {
        guard let caller = callerPane(context), let session = caller.session else {
            return failure(request, "terminal_required", "The caller is not a terminal pane.")
        }
        guard let name = request.params["state"]?.stringValue, let phase = KeroAgentPhase(rawValue: name),
              phase != .created
        else {
            return failure(request, "invalid_params", "state must be working, blocked, done, idle, or unknown.")
        }
        let reported = request.params["reason"]?.stringValue
        guard reported?.utf8.count ?? 0 <= 4_096 else {
            return failure(request, "invalid_params", "reason is limited to 4 KiB.")
        }
        let reason = reported.map { Self.label($0, maxBytes: 4_096) }
        guard agents.report(session, phase: phase, reason: reason, reporter: Self.reporterPIDs(request)) else {
            return failure(
                request, "agent_not_recognized", "Declare or start an agent in this terminal before reporting its state."
            )
        }
        return success(request, paneSnapshot(caller, context: context))
    }

    /// Subagent changes from Claude Code's and Codex's hooks. Like
    /// `agent.report`, it only ever describes the caller's own pane.
    private func reportSubagents(
        _ request: KeroAutomationRequest, context: CallerContext, agents: AgentMonitor
    ) -> KeroAutomationResponse {
        guard let caller = callerPane(context), let session = caller.session else {
            return failure(request, "terminal_required", "The caller is not a terminal pane.")
        }
        // Every string here is a hook's and ends up in the sidebar: each is
        // made one line of plain text and bounded in bytes (`label`), ids
        // the same way on every path so a stop still matches its start.
        let params = request.params
        let id = params["id"]?.stringValue.flatMap { $0.utf8.count <= 256 ? Self.label($0, maxBytes: 256) : nil }
        let change: KeroAgentHook.Action
        switch params["change"]?.stringValue {
        case "start":
            // 80 bytes: macOS's 80 characters for the ASCII names agents
            // use ("Explore", "general-purpose"), counted so no grapheme of
            // combining marks can stretch it.
            guard let id, let type = params["type"]?.stringValue.map({ Self.label($0, maxBytes: 80) }),
                  !type.trimmingCharacters(in: .whitespaces).isEmpty
            else {
                return failure(request, "invalid_params", "start requires id and type.")
            }
            change = .subagentStarted(id: id, type: type)
        case "stop":
            guard let id else { return failure(request, "invalid_params", "stop requires id.") }
            change = .subagentStopped(id: id)
        case "remaining":
            guard let count = params["count"]?.intValue, count >= 0 else {
                return failure(request, "invalid_params", "remaining requires count.")
            }
            let ids = (params["ids"]?.arrayValue ?? []).prefix(64).compactMap(\.stringValue)
                .filter { $0.utf8.count <= 256 }.map { Self.label($0, maxBytes: 256) }
            change = .subagentsRemaining(ids: ids, count: count)
        default:
            return failure(request, "invalid_params", "change must be start, stop, or remaining.")
        }
        guard agents.reportSubagents(session, change, reporter: Self.reporterPIDs(request)) else {
            return failure(
                request, "agent_not_recognized",
                "Declare or start an agent in this terminal before reporting its subagents."
            )
        }
        return success(request, paneSnapshot(caller, context: context))
    }

    /// The pane a report is about: the invoking terminal's — never one the
    /// request names. The driver has no pane of its own, so it may report
    /// for none.
    private func callerPane(_ context: CallerContext) -> PaneContext? {
        guard case .terminal = context.caller else { return nil }
        return context.pane
    }

    /// The agent process chain a Claude Code or Codex hook sends; nil from
    /// hooks that send none. Bounded like every other list here.
    static func reporterPIDs(_ request: KeroAutomationRequest) -> [Int32]? {
        guard let values = request.params["reporter_pids"]?.arrayValue else { return nil }
        return values.prefix(32).compactMap { $0.intValue }
            .filter { $0 > 0 && $0 <= Int(Int32.max) }
            .map { Int32($0) }
    }

    // MARK: - Targets

    private func targetAgent(
        _ request: KeroAutomationRequest, context: CallerContext, agents: AgentMonitor
    ) -> PaneContext? {
        func hasAgent(_ pane: PaneContext) -> Bool {
            pane.session.map { agents.status(for: $0.id) != nil } ?? false
        }
        if request.params["pane_id"] != nil {
            guard let pane = targetPane(request, context: context), hasAgent(pane) else { return nil }
            return pane
        }
        if let alias = request.params["alias"]?.stringValue {
            return context.scope.first { pane in pane.session.flatMap { agents.status(for: $0.id)?.alias } == alias }
        }
        guard let pane = context.pane, hasAgent(pane) else { return nil }
        return pane
    }

    /// An alias names one agent only when one agent has it: `agent.start`
    /// refuses a duplicate, but an agent launched by hand takes its kind as
    /// its alias, so two hand-started Codex sessions are both `codex`.
    private func ambiguousAlias(
        _ request: KeroAutomationRequest, context: CallerContext, agents: AgentMonitor
    ) -> KeroAutomationResponse? {
        guard request.params["pane_id"] == nil, let alias = request.params["alias"]?.stringValue else { return nil }
        let matches = context.scope.filter { pane in pane.session.flatMap { agents.status(for: $0.id)?.alias } == alias }
        guard matches.count > 1 else { return nil }
        return failure(
            request, "ambiguous_alias",
            "\(matches.count) agents in this project are named \(alias). Name one with --pane; terminal +agent list shows their pane IDs."
        )
    }

    private func agentNotFound(_ request: KeroAutomationRequest) -> KeroAutomationResponse {
        failure(request, "agent_not_found", "No matching agent exists in this project.")
    }

    // MARK: - Snapshots

    /// `pane.*`'s `agent` field: the macOS keys and spellings.
    func agentSnapshot(for session: TerminalSession) -> KeroJSONValue {
        guard let agents, let state = agents.state(for: session.id), let status = state.status else { return .null }
        // Bounded like the pane's own fields: a reason, a host and a remote
        // agent's subagents come from programs, some on another machine.
        return .object([
            "alias": Self.bounded(status.alias),
            "kind": .string(status.kind.rawValue),
            "state": .string(status.phase.rawValue),
            "authority": .string(status.authority.rawValue),
            "reason": Self.bounded(status.reason, maxBytes: 4_096),
            "updated_at": .string(ISO8601DateFormatter().string(from: status.updatedAt)),
            "process_id": status.processID.map { .number(Double($0)) } ?? .null,
            "remote_host": state.remoteHost.map { Self.bounded($0) } ?? .null,
            "integration_status": state.remoteIntegration.map { Self.bounded($0.status) } ?? .null,
            "integration_restart_required": .bool(state.remoteIntegration?.restart ?? false),
            "unseen": .bool(status.unseen),
            "subagents": .array(state.subagents.prefix(32).map {
                .object(["id": Self.bounded($0.id, maxBytes: 256), "type": Self.bounded($0.type, maxBytes: 80)])
            }),
        ])
    }

    // MARK: - Validation

    /// Control characters out, but newlines and tabs in: a prompt may have
    /// several lines.
    static func isSafePromptText(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x20 && !(0x7F...0x9F).contains(scalar.value))
                || scalar.value == 0x0A || scalar.value == 0x0D || scalar.value == 0x09
        }
    }
}
