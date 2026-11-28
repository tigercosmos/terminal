//
//  AgentMonitor+Transitions.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`declareAutomationAgent`,
//  `markAutomationAgentPrompted`, `reportAutomationAgent`,
//  `reportAutomationSubagents`, `isFromPaneAgent`, `replayDeferredIdle`,
//  `markAutomationAgentSeen`, `refreshAutomationAgentState`,
//  `clearAutomationAgentStatus`, `updateAutomationAgentStatus`,
//  `isAutomationAgentRunning`) at c8401e4.
//

import Foundation
import TerminalCore
import WorkspaceModel

extension AgentMonitor {
    // MARK: - Declarations and prompts

    /// Terminal is about to type `kind`'s command into `session`: a fresh
    /// launch, `working` until the process is recognized, then `created`
    /// until its first prompt.
    ///
    /// `grace` is how long the shell may take to turn the typed command into
    /// the agent process before the declaration lapses. The default covers a
    /// shell at its prompt; a restore types into shells still sourcing their
    /// rc files, many at once, and needs longer.
    public func declare(_ session: TerminalSession, alias: String, kind: KeroAgentKind, grace: TimeInterval = 5) {
        let state = ensureState(for: session)
        // The previous agent's status may not be cleared yet if no tick has
        // run since it exited: its label and conversation must not carry
        // over to this one.
        state.customLabel = nil
        state.sessionReference = nil
        state.subagents = []
        state.observation.sessionReferenceConfirmed = false
        state.observation.alias = alias
        state.observation.declaredKind = kind
        state.observation.integrationPhase = nil
        state.observation.integrationReason = nil
        state.observation.integrationTurnActive = false
        state.observation.deferredIdleReason = nil
        state.observation.awaitingInitialPrompt = true
        state.observation.commandGraceDeadline = environment.now().addingTimeInterval(grace)
        update(
            session, state, alias: alias, kind: kind, phase: .working, authority: .command,
            reason: "Terminal launched \(kind.displayName)", processID: nil, unseen: false
        )
    }

    /// A guarded prompt was typed into the agent: its turn is under way.
    public func markPrompted(_ session: TerminalSession) {
        guard let state = states[session.id], let status = state.status else { return }
        state.observation.integrationPhase = nil
        state.observation.integrationReason = nil
        state.observation.integrationTurnActive = true
        state.observation.awaitingInitialPrompt = false
        state.observation.commandGraceDeadline = nil
        update(
            session, state, alias: status.alias, kind: status.kind, phase: .working, authority: .command,
            reason: "Prompt submitted", processID: environment.foregroundPID(session), unseen: false
        )
    }

    /// Whether the agent of `kind` is the pane's foreground process now.
    public func isAgentRunning(_ session: TerminalSession, kind: KeroAgentKind) -> Bool {
        guard let foreground = environment.foregroundPID(session),
              foreground != environment.shellPID(session) else { return false }
        return environment.recognize(foreground) == kind
    }

    // MARK: - Reports from the agents' integrations

    /// A lifecycle report from the pane's agent's own hook or plugin
    /// (`agent.report`). False — nothing changed — unless a recognized agent
    /// runs in the pane and, when the hook sent its process chain, the
    /// report is from that agent rather than one it started.
    ///
    /// Untrusted: any program in the pane can send one. It can only ever
    /// affect this pane, its reason is shown as plain text only, and the
    /// caller has bounded it.
    public func report(
        _ session: TerminalSession, phase reportedPhase: KeroAgentPhase, reason reportedReason: String?,
        reporter: [Int32]? = nil
    ) -> Bool {
        let state = ensureState(for: session)
        guard isFromPaneAgent(session, state, reporter) else { return false }
        let recognized = agentCandidates(session, state)
            .lazy
            .compactMap { processID -> (Int32, KeroAgentKind)? in
                self.environment.recognize(processID).map { (processID, $0) }
            }
            .first
        guard let (processID, detected) = recognized else { return false }
        // The first report of an agent that replaced the remembered one
        // since the last tick: what `refresh` would do, first.
        if let remembered = state.observation.agentProcess, isReplaced(remembered, by: identity(of: processID)) {
            clear(state, keepingPendingRestore: true)
        }

        // A main thread whose turn ended while its background subagents run
        // has not finished: they will wake it with their results.
        let waitsOnSubagents = (reportedPhase == .idle || reportedPhase == .done) && !state.subagents.isEmpty
        let phase: KeroAgentPhase = waitsOnSubagents ? .working : reportedPhase
        let reason = waitsOnSubagents ? "Waiting for subagents (\(state.subagents.count))" : reportedReason
        state.observation.deferredIdleReason = waitsOnSubagents
            ? (reportedReason ?? "Reported by native agent integration") : nil

        let kind = state.status?.kind ?? state.observation.declaredKind ?? detected
        guard kind == detected else { return false }
        let alias = state.status?.alias ?? state.observation.alias ?? kind.rawValue
        state.observation.alias = alias
        state.observation.declaredKind = kind
        let focused = isFocused(session.id)
        state.observation.integrationPhase = phase
        state.observation.integrationReason = reason
        state.observation.commandGraceDeadline = nil
        if phase == .working || phase == .blocked {
            state.observation.integrationTurnActive = true
            // A turn is under way, so a task was submitted, through
            // `terminal +agent prompt` or typed into the pane.
            state.observation.awaitingInitialPrompt = false
        }

        // A newly launched CLI commonly reports idle before any task: keep
        // the deliberate `created`, which is not a finished turn.
        if state.observation.awaitingInitialPrompt, phase == .idle {
            state.observation.integrationPhase = nil
            state.observation.integrationReason = nil
            update(
                session, state, alias: alias, kind: kind, phase: .created, authority: .process,
                reason: "Agent process created; no task has been submitted", processID: processID, unseen: false
            )
            return true
        }

        // An unseen completion stays one through later idle events (Claude
        // Code's minute-later idle notice among them): only focusing the
        // pane acknowledges it.
        let completedTurn = state.observation.integrationTurnActive
            || state.status?.phase == .working
            || state.status?.phase == .blocked
            || (state.status?.phase == .done && state.status?.unseen == true)
        let presented: KeroAgentPhase
        switch phase {
        case .idle, .done:
            presented = completedTurn && !focused ? .done : .idle
            state.observation.integrationTurnActive = false
        default:
            presented = phase
        }
        update(
            session, state, alias: alias, kind: kind, phase: presented, authority: .integration,
            reason: reason ?? "Reported by native agent integration", processID: processID,
            unseen: presented == .done
        )
        return true
    }

    /// A subagent change from the agent's integration (`agent.subagents`),
    /// refused like a report unless a recognized agent runs here: a stray
    /// hook must not give a plain shell a roster row.
    public func reportSubagents(
        _ session: TerminalSession, _ change: KeroAgentHook.Action, reporter: [Int32]? = nil
    ) -> Bool {
        guard let state = states[session.id], isFromPaneAgent(session, state, reporter),
              let status = state.status,
              agentCandidates(session, state).contains(where: { environment.recognize($0) == status.kind })
        else { return false }
        let updated = KeroAgentSubagent.applying(change, to: state.subagents)
        if updated != state.subagents { state.subagents = updated }
        if updated.isEmpty { replayDeferredIdle(session, state) }
        return true
    }

    /// Whether a hook's report is about this pane's agent. Every process in
    /// the pane inherits its automation variables, so an agent the pane's
    /// agent runs — `codex exec` or `claude -p` from its shell tool —
    /// reports here too, and its Stop would end the outer agent's turn. A
    /// hook that sends no chain (OpenCode, Pi, Grok Build) is taken as is.
    ///
    /// The chain is the agent the hook ran under and its same-kind launchers
    /// (`KeroAgentHook.reportingAgentPIDs`), so it holds the pane's agent
    /// for a hook of that agent's own. New on Linux: the remembered agent
    /// counts only while it still runs, so a hook of an agent that has
    /// exited, delivered late, never speaks for the one that replaced it.
    ///
    /// The chain carries PIDs only, while an agent is its PID and its start.
    /// So a reporter with the remembered agent's PID is that agent only if
    /// the PID's start, read as the report arrives, is still the remembered
    /// one: otherwise the agent exited and another process took its PID —
    /// typically the next agent in the pane — and the report, sent before
    /// it, is the old agent's. What this cannot close without the hook
    /// sending each reporter's start: a report delayed past the tick that
    /// already recorded the successor (its start is then the remembered
    /// one), and one reaching a pane that remembers no agent (the shell came
    /// to the front between the two). It costs the successor its reports
    /// until a tick records it, at most one tick.
    private func isFromPaneAgent(_ session: TerminalSession, _ state: AgentSessionState, _ reporter: [Int32]?) -> Bool {
        guard let reporter else { return true }
        let own = agentCandidates(session, state)
        return reporter.contains { own.contains($0) && !isReusedAgentPID($0, state) }
    }

    /// Whether `pid` is the remembered agent's PID now held by another
    /// process: the start read now is not the one recorded with it. A start
    /// never recorded leaves the PID alone to tell, as macOS does.
    private func isReusedAgentPID(_ pid: Int32, _ state: AgentSessionState) -> Bool {
        guard let agent = state.observation.agentProcess, agent.pid == pid, let start = agent.start else { return false }
        return environment.processStart(pid) != start
    }

    /// The processes the pane's agent may be: the one the status names
    /// while it still runs, then the foreground job.
    private func agentCandidates(_ session: TerminalSession, _ state: AgentSessionState) -> [Int32] {
        [liveAgentProcess(state), environment.foregroundPID(session)].compactMap { $0 }
    }

    /// The process the status names, while it is still that process — not
    /// exited, and its PID not taken by another since.
    func liveAgentProcess(_ state: AgentSessionState) -> Int32? {
        guard let agent = state.observation.agentProcess, !hasExited(agent) else { return nil }
        return agent.pid
    }

    func identity(of pid: Int32) -> AgentProcessIdentity {
        AgentProcessIdentity(pid: pid, start: environment.processStart(pid))
    }

    /// Whether `process` has gone: exited, or its PID taken by another
    /// since. One whose start was never read is taken as still there, as
    /// macOS takes every remembered PID.
    func hasExited(_ process: AgentProcessIdentity) -> Bool {
        guard let start = process.start else { return false }
        return environment.processStart(process.pid) != start
    }

    /// Whether `front` is another process than `remembered`: another PID,
    /// or the same one started again. A start that could not be read is
    /// not taken as a new process.
    func isReplaced(_ remembered: AgentProcessIdentity, by front: AgentProcessIdentity) -> Bool {
        remembered.pid != front.pid || (remembered.start != nil && front.start != nil && remembered.start != front.start)
    }

    /// The last subagent stopped after its agent's turn had ended. The
    /// agent usually wakes for its result at once, so the held-back idle
    /// waits a moment: replayed straight away it would flash "done" and post
    /// a notification between the two.
    private func replayDeferredIdle(_ session: TerminalSession, _ state: AgentSessionState) {
        guard let reason = state.observation.deferredIdleReason else { return }
        environment.after(.milliseconds(1_500)) { [weak self, weak session, weak state] in
            guard let self, let session, let state, self.states[session.id] === state,
                  state.subagents.isEmpty, state.observation.deferredIdleReason == reason
            else { return }
            _ = self.report(session, phase: .idle, reason: reason)
        }
    }

    // MARK: - Seen

    /// The user looked at the pane: a completion is acknowledged. Reads
    /// through the automation API never come here.
    public func markSeen(_ session: TerminalSession) {
        guard let state = states[session.id], let status = state.status,
              status.phase == .done || status.unseen else { return }
        if let destination = state.observation.remoteDestination, let agent = state.observation.remoteAgent {
            presentRemoteAgent(session, state, agent, on: destination, isFocused: true)
            return
        }
        // An agent running a pager or an editor in front of itself is still
        // there (new on Linux, as in `refresh`).
        guard isAgentRunning(session, kind: status.kind) || liveAgentProcess(state) != nil else {
            clear(state)
            return
        }
        state.observation.integrationPhase = .idle
        state.observation.integrationReason = "Completion viewed"
        state.observation.integrationTurnActive = false
        update(
            session, state, alias: status.alias, kind: status.kind, phase: .idle, authority: status.authority,
            reason: "Completion viewed", processID: status.processID, unseen: false
        )
    }

    // MARK: - Process recognition

    /// One tick for one terminal.
    func refresh(_ session: TerminalSession, state: AgentSessionState, isFocused: Bool) {
        if isFocused { markSeen(session) }

        // The setting first: with remote discovery off, an ssh pane is not
        // even resolved to its destination.
        if discoversRemoteAgents(), let destination = environment.remoteDestination(session),
           let foreground = environment.foregroundPID(session) {
            refreshRemoteAgent(session, state, on: destination, foreground: foreground, isFocused: isFocused)
            return
        }
        if state.observation.remoteDestination != nil {
            state.observation.remoteDestination = nil
            state.observation.remoteProbeID = nil
            state.observation.remoteAgent = nil
            clear(state)
        }

        let foreground = environment.foregroundPID(session)
        let shell = environment.shellPID(session)
        // A job other than the shell is in front: the agent, or something
        // the shell or the agent runs. macOS calls this `processIsAgent`.
        let jobInFront = foreground != nil && foreground != shell
        let kind = jobInFront ? foreground.flatMap(environment.recognize) : nil
        if kind != nil { state.observation.commandGraceDeadline = nil }
        // The start time only for a job: the shell is the pane's for its life.
        let front = foreground.map { jobInFront ? identity(of: $0) : AgentProcessIdentity(pid: $0, start: nil) }

        if front != state.observation.lastForeground {
            state.observation.lastForeground = front
            state.observation.sessionReferenceTick = 0
            if !jobInFront {
                state.observation.integrationPhase = nil
                state.observation.integrationReason = nil
            }
        }

        // A different agent process than the one the status is about — a
        // relaunch the status never cleared for, even under the same PID —
        // is a new agent: nothing of the old one's lifecycle, alias, label
        // or conversation is its. macOS keeps the phase and the alias here,
        // so a Codex that replaced a blocked Claude showed blocked under
        // Claude's name. An agent's own pager in front of it is not a new
        // agent: only a recognized agent replaces one.
        if kind != nil, let front, let remembered = state.observation.agentProcess, isReplaced(remembered, by: front) {
            clear(state, keepingPendingRestore: true)
        }

        guard let kind else {
            guard let previous = state.status else {
                // A restored pane whose resume never started an agent —
                // the shell busy, a check that failed later — has nothing
                // left to save once its grace is over.
                return
            }
            if !jobInFront {
                if previous.phase == .working, previous.authority == .command,
                   let deadline = state.observation.commandGraceDeadline, environment.now() < deadline {
                    return
                }
                clear(state)
            } else if let agent = state.observation.agentProcess, hasExited(agent) {
                // The agent has exited and a job the user started since —
                // `vim`, `make` — is in front: macOS keeps the old badge
                // for that job's life. One the agent itself runs (`git log
                // | less`) leaves the agent running, and keeps it.
                clear(state)
            }
            return
        }

        if let foreground { refreshSessionReference(session, state, kind: kind, processID: foreground) }

        let alias = state.observation.alias ?? state.status?.alias ?? kind.rawValue
        state.observation.alias = alias
        let declaredKind = state.observation.declaredKind
        state.observation.declaredKind = kind

        // A CLI launched by hand has no declaration. Recognition records an
        // idle presence; terminal text never changes lifecycle state.
        if state.status == nil, state.observation.integrationPhase == nil {
            update(
                session, state, alias: alias, kind: kind, phase: .idle, authority: .process,
                reason: "Directly launched \(kind.displayName) detected", processID: foreground, unseen: false
            )
        }

        if let phase = state.observation.integrationPhase, phase != .working, phase != .blocked {
            // Presentation is decided when the native event arrives. Keep it
            // until a new event or a focus acknowledges the completion;
            // otherwise leaving an idle pane would turn it back into `done`.
            let current = state.status.flatMap { status in
                status.authority == .integration && (status.phase == .idle || status.phase == .done) ? status : nil
            }
            let normalized = current?.phase ?? ((phase == .idle || phase == .done) ? .idle : phase)
            update(
                session, state, alias: alias, kind: kind, phase: normalized, authority: .integration,
                reason: state.observation.integrationReason ?? "Reported by native agent integration",
                processID: foreground, unseen: current?.unseen ?? (normalized == .done)
            )
            return
        }

        if state.observation.awaitingInitialPrompt, declaredKind == kind {
            update(
                session, state, alias: alias, kind: kind, phase: .created, authority: .process,
                reason: "Agent process created; no task has been submitted", processID: foreground, unseen: false
            )
            return
        }

        if let phase = state.observation.integrationPhase {
            update(
                session, state, alias: alias, kind: kind, phase: phase, authority: .integration,
                reason: state.observation.integrationReason ?? "Reported by native agent integration",
                processID: foreground, unseen: false
            )
            return
        }

        if let current = state.status, current.phase == .working, current.authority == .command {
            update(
                session, state, alias: alias, kind: kind, phase: .working, authority: .command,
                reason: current.reason, processID: foreground, unseen: false
            )
            return
        }

        update(
            session, state, alias: alias, kind: kind, phase: .idle, authority: .process,
            reason: "Directly launched \(kind.displayName) detected", processID: foreground, unseen: false
        )
    }

    // MARK: - Writing the state

    /// The agent has gone: nothing of it is kept. A restore still to happen
    /// is kept when another agent merely replaced this one.
    func clear(_ state: AgentSessionState, keepingPendingRestore: Bool = false) {
        state.status = nil
        state.remoteHost = nil
        state.remoteIntegration = nil
        state.customLabel = nil
        state.sessionReference = nil
        state.subagents = []
        if !keepingPendingRestore { state.pendingRestore = nil }
        state.observation.agentProcess = nil
        state.observation.codexFilesRead = nil
        state.observation.sessionReferenceConfirmed = false
        state.observation.alias = nil
        state.observation.declaredKind = nil
        state.observation.integrationPhase = nil
        state.observation.integrationReason = nil
        state.observation.integrationTurnActive = false
        state.observation.awaitingInitialPrompt = false
        state.observation.commandGraceDeadline = nil
        state.observation.deferredIdleReason = nil
    }

    /// Sets the status unless it is the same, and posts the notification
    /// for a change into blocked or done in a pane the user is not looking
    /// at.
    func update(
        _ session: TerminalSession, _ state: AgentSessionState, alias: String, kind: KeroAgentKind,
        phase: KeroAgentPhase, authority: KeroAgentStateAuthority, reason: String, processID: Int32?, unseen: Bool,
        notify shouldNotify: Bool = true
    ) {
        // Before the check for an unchanged status: a PID that names a new
        // process leaves the status as it was. Re-read when the last read
        // found nothing, so a failed read is not kept as the agent's start.
        if let processID {
            let known = state.observation.agentProcess
            if known?.pid != processID || known?.start == nil { state.observation.agentProcess = identity(of: processID) }
        } else {
            state.observation.agentProcess = nil
        }
        if let current = state.status, current.alias == alias, current.kind == kind, current.phase == phase,
           current.authority == authority, current.reason == reason, current.processID == processID,
           current.unseen == unseen {
            return
        }
        let previousPhase = state.status?.phase
        state.status = AgentStatus(
            alias: alias, kind: kind, phase: phase, authority: authority, reason: reason,
            updatedAt: environment.now(), processID: processID, unseen: unseen
        )
        guard shouldNotify, phase != previousPhase, phase == .blocked || phase == .done,
              !isFocused(session.id) else { return }
        notify(session.id, phase == .blocked ? AgentText.needsAttention(alias) : AgentText.finished(alias))
    }
}
