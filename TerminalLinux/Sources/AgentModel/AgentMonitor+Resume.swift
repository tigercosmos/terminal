//
//  AgentMonitor+Resume.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`resumeAgentAfterRestore`,
//  `agentTranscriptExists`) at c8401e4.
//

import Foundation
import TerminalCore
import WorkspaceModel

/// What became of a restored pane's agent conversation, for the app's
/// checks and the tests. Every outcome but `resumed` leaves the pane a plain
/// shell.
public enum AgentResumeDecision: Equatable, Sendable {
    /// Waiting for its turn and for the shell.
    case scheduled
    /// "Resume agent sessions after relaunch" is off.
    case settingOff
    /// The agent's transcript is gone, or was never written: the agent
    /// would print an error where the user expected their conversation.
    case transcriptMissing
    /// Another pane resumed the same conversation first; two panes in one
    /// conversation would both append to its transcript and drift apart.
    case alreadyResumed
    /// The shell never came up, was busy, or already had an agent: the
    /// command would have reached the wrong program.
    case shellUnavailable
    /// The agent's own resume command was typed into the shell.
    case resumed(commandLine: String)
}

extension AgentMonitor {
    /// The decision for each restored pane seen so far, by session ID.
    public var resumeDecisions: [UUID: AgentResumeDecision] { resumeOutcomes }

    /// A restored pane held `snapshot`'s conversation: brings it back by
    /// typing the agent's resume command into the fresh shell once it is
    /// ready, staggered 150 ms per pane. Called once per session, when the
    /// monitor first sees it.
    func considerResume(
        _ session: TerminalSession, state: AgentSessionState,
        snapshot: SessionSnapshot.ProjectSnapshot.AgentSnapshot
    ) {
        // The setting gates only this step: the reference was saved either
        // way, so turning it on later still finds one to resume.
        guard resumesAgents() else { return decide(session, state, .settingOff) }
        guard transcriptExists(snapshot.reference) else { return decide(session, state, .transcriptMissing) }
        guard resumedConversationIDs.insert(snapshot.reference.sessionID).inserted else {
            return decide(session, state, .alreadyResumed)
        }
        state.pendingRestore = snapshot
        resumeOutcomes[session.id] = .scheduled
        let delay = 150 * scheduledResumeCount
        scheduledResumeCount += 1
        environment.after(.milliseconds(delay)) { [weak self, weak session] in
            guard let self, let session else { return }
            self.attemptResume(session, snapshot: snapshot, deadline: self.environment.now().addingTimeInterval(3))
        }
    }

    /// Waits for the shell's launch — and only that, bounded at 3 s as on
    /// macOS — then types the command if the shell is free.
    private func attemptResume(
        _ session: TerminalSession, snapshot: SessionSnapshot.ProjectSnapshot.AgentSnapshot, deadline: Date
    ) {
        guard let state = states[session.id] else { return }
        let launched = environment.shellPID(session) != nil && environment.foregroundPID(session) != nil
        if !session.hasExited, !launched, environment.now() < deadline {
            environment.after(.milliseconds(50)) { [weak self, weak session] in
                guard let self, let session else { return }
                self.attemptResume(session, snapshot: snapshot, deadline: deadline)
            }
            return
        }
        // Typed into a shell that never came up, or into a job already
        // running, the command would reach the wrong program — the rule
        // `terminal +agent start` follows.
        guard !session.hasExited, environment.isShellAvailable(session), state.status == nil else {
            return decide(session, state, .shellUnavailable)
        }
        let reference = snapshot.reference
        // Every restored shell starts at once, so the one this lands in may
        // take well over the usual grace to reach the agent; lapsing early
        // would re-detect it as hand-launched and lose the alias and the
        // conversation seeded below.
        declare(session, alias: Self.restoredAlias(snapshot), kind: reference.kind, grace: 60)
        state.customLabel = snapshot.customLabel.flatMap(KeroAgentRoster.normalizedLabel)
        // Seeded so a save before the agent's own files are first read still
        // carries the conversation; that read replaces it.
        state.sessionReference = reference
        state.pendingRestore = nil
        let line = KeroAgentResume.resumeShellLine(reference)
        environment.sendText(session, line + "\r")
        resumeOutcomes[session.id] = .resumed(commandLine: line)
    }

    private func decide(_ session: TerminalSession, _ state: AgentSessionState, _ decision: AgentResumeDecision) {
        resumeOutcomes[session.id] = decision
        // Nothing to bring back any more: the next save drops it, as macOS
        // saves only a running agent's conversation.
        state.pendingRestore = nil
        if session.restoredAgent != nil, state.resumeSnapshot == nil { session.restoredAgent = nil }
    }

    /// The saved alias when it is one `agent.start` would accept, else the
    /// kind's name. The snapshot file is the app's own, but a hand-edited or
    /// damaged one must not put arbitrary text in a notification.
    static func restoredAlias(_ snapshot: SessionSnapshot.ProjectSnapshot.AgentSnapshot) -> String {
        isValidAlias(snapshot.alias) ? snapshot.alias : snapshot.reference.kind.rawValue
    }

    /// 1 to 64 ASCII letters, digits, dots, underscores or hyphens — the
    /// macOS router's rule for `agent.start`.
    public static func isValidAlias(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    /// Whether the conversation's transcript is still on disk.
    func transcriptExists(_ reference: KeroAgentSessionReference) -> Bool {
        let files = FileManager.default
        switch reference.kind {
        case .claude:
            // Claude Code files each transcript under a directory named for
            // where the session started; looking one level down for the ID
            // avoids reproducing that naming, which the agent owns.
            let projects = KeroAgentResume.claudeProjectsURL(
                homeURL: environment.homeURL, environment: environment.variables
            )
            let name = reference.sessionID + ".jsonl"
            let directories = (try? files.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
            return directories.contains { files.fileExists(atPath: $0.appendingPathComponent(name).path) }
        case .codex:
            // The rollout path comes from the files Codex held open; without
            // one there is no telling the conversation was ever written.
            guard let path = reference.transcriptPath else { return false }
            return files.fileExists(atPath: path)
        default:
            return false
        }
    }
}
