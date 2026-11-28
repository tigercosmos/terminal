//
//  AgentSessionState.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`KeroAgentObservationState`,
//  `agentRosterLabel`, `agentIntegrationHelp`, `agentDisplayName`,
//  `agentResumeSnapshot`) and the agent fields of terminal/TerminalSession.swift
//  at c8401e4.
//

import Foundation
import TerminalCore
import WorkspaceModel

/// One terminal's agent, as the monitor keeps it beside the session: what
/// views and `agent.get` read, and the evidence the state machine decides
/// from. macOS keeps these as fields of `TerminalSession`; here they stay out
/// of the session model, keyed by its ID, so the model has no opinion about
/// agents and nothing but the monitor writes them.
///
/// Ownership: the monitor owns every state; views and the router read them
/// through it. Changing a published field tells the monitor, which publishes
/// once per change and keeps the session's saved agent up to date.
///
/// Threading: main actor.
public final class AgentSessionState {
    public let sessionID: UUID

    /// Nil while no agent is recognized in the pane.
    public internal(set) var status: AgentStatus? {
        didSet { if status != oldValue { changed() } }
    }
    /// The user's name for the agent in the sidebar; nil when automatic.
    public internal(set) var customLabel: String? {
        didSet { if customLabel != oldValue { changed() } }
    }
    /// The conversation the agent is in, which a relaunch resumes.
    public internal(set) var sessionReference: KeroAgentSessionReference? {
        didSet { if sessionReference != oldValue { changed() } }
    }
    /// Subagents its integration reported, in the order they started.
    public internal(set) var subagents: [KeroAgentSubagent] = [] {
        didSet { if subagents != oldValue { changed() } }
    }
    /// The SSH host of a remote agent, already made safe for one line.
    public internal(set) var remoteHost: String? {
        didSet { if remoteHost != oldValue { changed() } }
    }
    /// A remote agent's hook setup, as its probe reported it.
    public internal(set) var remoteIntegration: RemoteAgent.Integration? {
        didSet { if remoteIntegration != oldValue { changed() } }
    }

    /// Evidence that is not published, so unchanged polling never makes
    /// views render.
    var observation = AgentObservation()
    /// The conversation a restored snapshot named, while its resume is
    /// still to happen: saved again unchanged until then, so a quit before
    /// the shell comes up loses nothing.
    var pendingRestore: SessionSnapshot.ProjectSnapshot.AgentSnapshot? {
        didSet { if pendingRestore != oldValue { changed() } }
    }

    /// Set by the monitor.
    var onChange: (@MainActor (AgentSessionState) -> Void)?

    init(sessionID: UUID) {
        self.sessionID = sessionID
    }

    private func changed() {
        onChange?(self)
    }

    // MARK: - What views show

    /// The state beside the agent's name in the sidebar. Hook installation
    /// on a remote host is told apart from the agent's own activity.
    public var rosterLabel: String {
        if status?.phase == .unknown, let integration = remoteIntegration {
            switch integration.status {
            case "installing": return AgentText.settingUp
            case "failed": return AgentText.setupFailed
            case "ready": return integration.restart ? AgentText.restartAgent : AgentText.waitingForHooks
            default: break
            }
        }
        return status?.phase.rosterLabel ?? ""
    }

    /// The tooltip of that state, for a remote agent's hook setup.
    public var integrationHelp: String {
        switch remoteIntegration?.status {
        case "ready": AgentText.remoteHooksReady
        case "failed": AgentText.remoteHooksFailed
        default: ""
        }
    }

    /// The name the sidebar shows: the user's label, else the automation
    /// alias, else the kind's name, with the host of a remote agent.
    public var displayName: String {
        let name = KeroAgentRoster.displayName(
            customLabel: customLabel, alias: status?.alias, kindName: status?.kind.displayName ?? ""
        )
        return remoteHost.map { "\(name) · \($0)" } ?? name
    }

    /// What a saved pane needs to bring this agent's conversation back on
    /// relaunch; nil unless a resumable agent runs here.
    public var resumeSnapshot: SessionSnapshot.ProjectSnapshot.AgentSnapshot? {
        guard let status, let sessionReference else { return nil }
        return SessionSnapshot.ProjectSnapshot.AgentSnapshot(
            reference: sessionReference, alias: status.alias, customLabel: customLabel
        )
    }

    /// Subagents by type, in the order each type first started. Agents of
    /// one type are told apart by nothing the hooks report, so they share a
    /// line with a count.
    public var subagentGroups: [(type: String, count: Int)] {
        var groups: [(type: String, count: Int)] = []
        for subagent in subagents {
            if let index = groups.firstIndex(where: { $0.type == subagent.type }) {
                groups[index].count += 1
            } else {
                groups.append((subagent.type, 1))
            }
        }
        return groups
    }
}

/// A process told apart from any later one that reuses its PID: the PID and
/// when the kernel says it started. `start` is nil when it could not be
/// read: such a process is told apart by its PID alone, as on macOS.
struct AgentProcessIdentity: Equatable {
    let pid: Int32
    let start: UInt64?
}

/// The mutable evidence macOS keeps in `KeroAgentObservationState`.
struct AgentObservation {
    var declaredKind: KeroAgentKind?
    var alias: String?
    /// The pane's foreground job at the last tick. New on Linux, with the
    /// start time: macOS compares PIDs alone, so an agent that reuses its
    /// predecessor's PID between two ticks kept that one's conversation.
    var lastForeground: AgentProcessIdentity?
    /// The process `status.processID` names, as it was when recorded, so
    /// the monitor can tell that agent has exited whatever is in front now,
    /// and that a hook's report comes from it rather than from the agent
    /// it replaced. Nil while the status names no process.
    var agentProcess: AgentProcessIdentity?
    /// The read of a Codex agent's open files under way off the main actor,
    /// one per pane at a time; its answer is applied only while this is it.
    var codexFilesRead: UUID?
    var integrationPhase: KeroAgentPhase?
    var integrationReason: String?
    /// Native integrations publish semantic idle, not whether that idle ended
    /// a turn. Track active-turn evidence so launching an already-idle CLI
    /// in the background never looks like a newly finished task.
    var integrationTurnActive = false
    /// A Terminal-launched process is `created` until its first guarded
    /// prompt.
    var awaitingInitialPrompt = false
    /// Shell input is asynchronous. A freshly declared launch stays working
    /// briefly so the monitor cannot mistake the still-foreground shell for
    /// an agent that already exited before it consumed the command.
    var commandGraceDeadline: Date?
    /// Monitor ticks since the session reference was last read; reset when
    /// the foreground process changes, so a new agent is read at once.
    var sessionReferenceTick = 0
    /// Whether the session reference has been seen live rather than only
    /// seeded by a restore.
    var sessionReferenceConfirmed = false
    /// The idle an agent reported while its subagents ran, held back
    /// because they would wake it.
    var deferredIdleReason: String?
    var remoteDestination: RemoteShellDestination?
    var remoteForegroundPID: Int32?
    var remoteProbeID: UUID?
    var remotePolling = RemoteAgentPolling()
    var remoteAgent: RemoteAgent?
    var remoteLastIdentity: String?
    var remoteNotifications = RemoteAgentNotifications()
    var remotePresentation = RemoteAgentPresentation()
}
