//
//  AgentMonitor+Reference.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`refreshAgentSessionReference`,
//  `refreshCodexSessionReference`, `adoptAgentSessionReference`) at c8401e4.
//

import Foundation
import TerminalCore
import WorkspaceModel

extension AgentMonitor {
    /// Keeps the pane's session reference naming the conversation its agent
    /// is in. Re-read every fourth tick (about 3 s) even once found, because
    /// `/clear` in Claude Code and `/new` in Codex start a new conversation
    /// in the same process, and a relaunch should resume the one on screen.
    func refreshSessionReference(
        _ session: TerminalSession, _ state: AgentSessionState, kind: KeroAgentKind, processID: Int32
    ) {
        guard KeroAgentResume.supportedKinds.contains(kind) else { return }
        let tick = state.observation.sessionReferenceTick
        state.observation.sessionReferenceTick += 1
        guard tick % 4 == 0 else { return }

        switch kind {
        case .claude:
            let registry = KeroAgentResume.claudeRegistryURL(
                pid: processID, homeURL: environment.homeURL, environment: environment.variables
            )
            // Missing until Claude Code registers its session. A read that
            // finds nothing keeps the last answer: the file can be
            // mid-rewrite. Bounded and regular files only (`readFile`).
            if let found = environment.readFile(registry, 64 * 1024).flatMap({
                KeroAgentResume.claudeReference(registryJSON: $0, pid: processID)
            }) {
                adopt(found, into: state)
            }
        case .codex:
            refreshCodexReference(session, state, processID: processID)
        default:
            return
        }
    }

    /// How many of a Codex agent's children have their descriptors read: the
    /// native binary under the npm launcher is its first, and the rest are
    /// the agent's own tools and servers, each up to 4096 descriptors.
    static let codexChildrenRead = 8

    /// `codex exec` and older TUIs hold their thread's lock and rollout
    /// themselves, in the recognized process or the native binary under its
    /// node launcher, which names the thread exactly. Those descriptors are
    /// read off the main actor — a `stat` and a `readlink` each, for every
    /// Codex pane every few seconds, would stall the window — one read per
    /// pane at a time, and the answer is applied only while the pane still
    /// has that agent process (PID and start). Matching by directory and
    /// start follows when they name nothing.
    private func refreshCodexReference(_ session: TerminalSession, _ state: AgentSessionState, processID: Int32) {
        guard state.observation.codexFilesRead == nil else { return }
        let agent = identity(of: processID)
        let read = UUID()
        state.observation.codexFilesRead = read
        let childPIDs = environment.childPIDs
        let openFilePaths = environment.openFilePaths
        let childrenRead = Self.codexChildrenRead
        Task { @MainActor [weak self, weak session, weak state] in
            let found = await Task.detached(priority: .utility) { () -> KeroAgentSessionReference? in
                // A loop, not `lazy.compactMap(…).first`, which runs the
                // read twice for the process that answers.
                for candidate in [processID] + childPIDs(processID).prefix(childrenRead) {
                    if let found = KeroAgentResume.codexReference(openFilePaths: openFilePaths(candidate)) {
                        return found
                    }
                }
                return nil
            }.value
            guard let self, let session, let state, self.states[session.id] === state,
                  state.observation.codexFilesRead == read else { return }
            state.observation.codexFilesRead = nil
            guard !session.hasExited, state.status?.kind == .codex, state.observation.agentProcess == agent,
                  !self.hasExited(agent)
            else { return }
            if let found {
                self.adopt(found, into: state)
            } else {
                self.matchCodexThread(session, state, processID: processID)
            }
        }
    }

    /// Current TUIs leave both files to a shared `codex app-server`, so the
    /// thread is matched by the agent's directory and start instead. Runs
    /// after the tick that asked, so every pane's agent has been recognized
    /// by then; see `hasOtherUnreferencedCodexAgent`.
    private func matchCodexThread(_ session: TerminalSession, _ state: AgentSessionState, processID: Int32) {
        let threads = liveCodexThreads()
        if let current = state.sessionReference {
            if threads.contains(where: { $0.id == current.sessionID }) {
                state.observation.sessionReferenceConfirmed = true
                return
            }
            if state.observation.sessionReferenceConfirmed {
                // The thread ended or `/new` replaced it.
                state.sessionReference = nil
                state.observation.sessionReferenceConfirmed = false
            }
            // A reference seeded by a restore is kept while its resumed
            // thread is not live yet; matching still runs, since a match is
            // a thread this process has used since it started.
        }
        guard let cwd = environment.workingDirectory(processID),
              let startedAt = environment.startDate(processID)
        else { return }
        // Two unmatched Codex agents in one directory cannot be told apart:
        // wait rather than hand each pane the other's conversation. Not the
        // oldest thread to the oldest agent: Codex makes a thread at the
        // first prompt, so when the later of two TUIs is prompted first
        // that hands each the other's, and keeps it, since a live reference
        // is never matched again.
        guard !hasOtherUnreferencedCodexAgent(cwd: cwd, excluding: session.id),
              let thread = KeroAgentResume.attributeCodexThread(
                  // Threads other front ends start in the same directory are
                  // not this pane's conversation.
                  threads: threads.filter { $0.originator == nil || $0.originator == "codex-tui" },
                  cwd: cwd, startedAt: startedAt, claimed: claimedConversationIDs(excluding: session.id)
              )
        else { return }
        state.sessionReference = KeroAgentResume.reference(for: thread)
        state.observation.sessionReferenceConfirmed = true
    }

    private func adopt(_ found: KeroAgentSessionReference, into state: AgentSessionState) {
        state.observation.sessionReferenceConfirmed = true
        guard found != state.sessionReference else { return }
        // A Codex lock seen without its rollout names the same conversation
        // with nothing for a restore to check; keep the fuller reference.
        if let current = state.sessionReference, current.sessionID == found.sessionID,
           current.transcriptPath != nil, found.transcriptPath == nil {
            return
        }
        state.sessionReference = found
    }
}
