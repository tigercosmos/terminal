//
//  AgentMonitor+Remote.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`refreshRemoteAgent`,
//  `presentRemoteAgent`, `markRemoteAgentUnavailable`) at c8401e4.
//

import Foundation
import TerminalCore
import WorkspaceModel

extension AgentMonitor {
    /// One bounded enquiry per SSH pane, off the main actor, while "Show
    /// agents in SSH panes" is on. The destination and the foreground PID
    /// guard the reply: a slow answer from a host the pane has left must
    /// never create an agent in the local shell the user returned to.
    func refreshRemoteAgent(
        _ session: TerminalSession, _ state: AgentSessionState, on destination: RemoteShellDestination,
        foreground: Int32, isFocused: Bool
    ) {
        if state.observation.remoteDestination != destination || state.observation.remoteForegroundPID != foreground {
            clear(state)
            state.observation.remoteDestination = destination
            state.observation.remoteForegroundPID = foreground
            state.observation.remoteProbeID = nil
            state.observation.remotePolling = RemoteAgentPolling()
            state.observation.remoteAgent = nil
            state.observation.remoteLastIdentity = nil
            state.observation.remoteNotifications = RemoteAgentNotifications()
            state.observation.remotePresentation = RemoteAgentPresentation()
        }
        if let agent = state.observation.remoteAgent {
            presentRemoteAgent(session, state, agent, on: destination, isFocused: isFocused)
        }
        let now = environment.now()
        guard state.observation.remoteProbeID == nil, state.observation.remotePolling.isDue(at: now) else { return }
        let timeout = state.observation.remotePolling.timeout
        let probeID = UUID()
        state.observation.remoteProbeID = probeID
        let probe = environment.probeRemote
        // Read on the worker with the probe: on Linux the connection is a
        // walk of the ssh process's descriptors and of the TCP tables, per
        // pane, every few seconds. The answer is applied only while the
        // pane's foreground is still this ssh (`remoteProbeFinished`).
        let resolve = environment.sshConnection
        Task { @MainActor [weak self, weak session, weak state] in
            let result = await Task.detached(priority: .utility) { () -> Result<RemoteAgent?, RemoteAgent.ProbeFailure> in
                // A multiplexed client may have no TCP socket of its own.
                // Without enough evidence to identify its channel, never
                // borrow another's.
                guard let connection = resolve(foreground) else { return .failure(.unsupported) }
                return probe(connection, timeout, destination)
            }.value
            guard let self, let session, let state, !session.hasExited, self.states[session.id] === state,
                  state.observation.remoteProbeID == probeID else { return }
            self.remoteProbeFinished(session, state, result, destination: destination, foreground: foreground)
        }
    }

    /// The probe's answer, applied if the pane is still where it was.
    func remoteProbeFinished(
        _ session: TerminalSession, _ state: AgentSessionState,
        _ result: Result<RemoteAgent?, RemoteAgent.ProbeFailure>,
        destination: RemoteShellDestination, foreground: Int32
    ) {
        state.observation.remoteProbeID = nil
        guard environment.foregroundPID(session) == foreground,
              environment.remoteDestination(session) == destination else { return }
        let now = environment.now()
        switch result {
        case .success(let agent):
            state.observation.remotePolling.succeeded(at: now)
            if state.observation.remoteLastIdentity != agent?.identity { clear(state) }
            state.observation.remoteLastIdentity = agent?.identity
            state.observation.remoteAgent = agent
            guard let agent else { return clear(state) }
            presentRemoteAgent(session, state, agent, on: destination, isFocused: isFocused(session.id))
        case .failure(let reason):
            state.observation.remotePolling.failed(reason, at: now)
            // One interrupted channel can be a panel closing the shared
            // master. Keep the previous answer until a second failure.
            if state.observation.remotePolling.isUnavailable {
                state.observation.remoteAgent = nil
                markRemoteAgentUnavailable(session, state)
            }
        }
    }

    func presentRemoteAgent(
        _ session: TerminalSession, _ state: AgentSessionState, _ agent: RemoteAgent,
        on destination: RemoteShellDestination, isFocused: Bool
    ) {
        let phase = KeroAgentPhase(
            rawValue: state.observation.remotePresentation.phase(for: agent, isFocused: isFocused)
        ) ?? .unknown
        // The host is the user's own text, but it reaches a sidebar row:
        // one line, control characters out.
        let host = RemoteFileService.sanitized(destination.host, maxLines: 1)
        if state.remoteHost != host { state.remoteHost = host }
        if state.remoteIntegration != agent.integration { state.remoteIntegration = agent.integration }
        // Bounded like a local hook's: a remote host can report anything.
        let subagents = (agent.state?.subagents ?? []).prefix(32).map {
            KeroAgentSubagent(id: String($0.id.prefix(256)), type: String($0.type.prefix(80)))
        }
        if state.subagents != subagents { state.subagents = subagents }
        let eventVersion = (phase == .done ? agent.state?.turn : agent.state?.revision) ?? 0
        let event = "\(agent.identity):\(phase.rawValue):\(eventVersion)"
        let notify = (phase == .done || phase == .blocked)
            && state.observation.remoteNotifications.shouldNotify(event: event, at: environment.now())
        update(
            session, state, alias: agent.kind.rawValue, kind: agent.kind, phase: phase,
            authority: agent.state == nil ? .process : .integration,
            reason: agent.state == nil
                ? "Remote agent detected; lifecycle hooks unavailable" : "Remote lifecycle hook",
            processID: nil, unseen: phase == .done, notify: notify
        )
    }

    private func markRemoteAgentUnavailable(_ session: TerminalSession, _ state: AgentSessionState) {
        guard let previous = state.status else { return }
        state.remoteIntegration = nil
        state.subagents = []
        update(
            session, state, alias: previous.alias, kind: previous.kind, phase: .unknown, authority: .process,
            reason: "Remote agent status unavailable", processID: nil, unseen: false
        )
    }
}
