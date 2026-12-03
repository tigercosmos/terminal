//
//  AgentMonitor.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`AgentAutomationMonitor`,
//  the rollups) and terminal/TerminalManager.swift (`automationIsSessionFocused`,
//  `hasAgentAttention`, `focusNextAgentAttention`, `agentRoster`,
//  `focusAgent`) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore
import WorkspaceModel

/// The coding agents running in the workspace's panes: each pane's agent
/// state, the roster across projects, which needs attention, the hooks'
/// reports, resuming after a relaunch, and the notifications when an agent
/// in a pane the user is not looking at blocks or finishes.
///
/// How a state comes about is macOS's, transition for transition:
/// - a **declaration** (`agent.start`, a resume) makes the pane `working`
///   for a short grace, then `created` once the process is recognized,
///   until its first prompt;
/// - **process recognition** on every tick (0.75 s, `tick()`) gives a CLI
///   launched by hand an `idle` presence, and clears the state once the
///   agent has gone;
/// - **native integrations** (`report`) are the only source of `blocked`
///   and of a finished turn, which reads `done` until the pane is focused.
/// Terminal never infers lifecycle from what the terminal shows.
///
/// The timer is not GLib's: `start()` runs `tick()` from a main-actor task,
/// and a test calls `tick()` itself, with the clock and every process read
/// scripted through `environment`.
///
/// Ownership: the app owns the monitor for the life of the workspace; the
/// monitor holds the workspace strongly (the app owns both) and the
/// per-session states, which it drops when their session leaves the
/// workspace. Views observe `objectWillChange`, sent once per state change.
///
/// Threading: main actor.
public final class AgentMonitor: nonisolated ObservableObject {
    public let workspace: Workspace
    public var environment: AgentEnvironment
    /// Sent once per change of any session's agent state. Spelled out: with
    /// no `@Published` property, OpenCombine's synthesized publisher is a
    /// new one at every read, so a send would reach no one.
    public let objectWillChange = ObservableObjectPublisher()

    /// Whether the app's window is the active one. A completion in the
    /// focused pane of an inactive window is still unseen, as on macOS.
    public var isWindowActive: @MainActor () -> Bool = { true }
    /// Whether restored panes resume their agent ("Resume agent sessions
    /// after relaunch"). Read when a restored pane is first seen.
    public var resumesAgents: @MainActor () -> Bool = { true }
    /// Whether SSH panes are probed for a remote agent ("Show agents in SSH
    /// panes"). Read on every tick.
    public var discoversRemoteAgents: @MainActor () -> Bool = { true }
    /// Posts the notification that an agent blocked or finished. The
    /// default sends it through `workspace.alerts`, where the app's alert
    /// effects post it.
    public var notify: @MainActor (_ sessionID: UUID, _ message: String) -> Void
    /// Brings session `id` to the front: its project, tab and pane, and the
    /// window. The default selects it in the model; the app also focuses the
    /// surface and presents the window.
    public var reveal: @MainActor (_ sessionID: UUID) -> Void
    /// Every workspace whose panes are watched, in window order — the
    /// app's windows', so the roster, attention, conversation claims and a
    /// restore pass span them as macOS's one monitor does. The default is
    /// `workspace` alone.
    public var workspaces: @MainActor () -> [Workspace]
    /// The workspace of the window the user is in, whose focused pane is
    /// the one being looked at (`isFocused`, and where Ctrl+Shift+A starts
    /// from). The default is `workspace`.
    public var activeWorkspace: @MainActor () -> Workspace?

    /// Per-session states, by session ID.
    private(set) var states: [UUID: AgentSessionState] = [:]
    private var timer: Task<Void, Never>?
    /// Every live Codex thread on this machine, read at most once per
    /// `codexThreadsLifetime`, only while some Codex pane asks.
    private var codexThreads: (threads: [KeroCodexThread], readAt: Date)?
    static let codexThreadsLifetime: TimeInterval = 3

    /// Conversations already resumed in this restore pass, so two panes
    /// never resume the same one.
    ///
    /// The pass is the monitor's life: the Linux app restores once, at
    /// launch, into every saved window — which the pass spans, as macOS's
    /// does — and a shell the check rebuilds makes a new monitor. No window
    /// restores later in the same process: closing the last one quits.
    /// macOS starts a new pass when its last window closes
    /// (`beginAgentResumePass`), because a reopened window restores again in
    /// the same process; a Linux app that does that must empty this and
    /// `scheduledResumeCount` first, or the second restore finds every
    /// conversation already resumed.
    var resumedConversationIDs: Set<String> = []
    /// Resumes scheduled so far in this pass, which staggers them.
    var scheduledResumeCount = 0
    /// What became of each restored pane's conversation; see
    /// `resumeDecisions`.
    var resumeOutcomes: [UUID: AgentResumeDecision] = [:]

    public init(workspace: Workspace, environment: AgentEnvironment) {
        self.workspace = workspace
        self.environment = environment
        notify = { [weak workspace] sessionID, message in
            workspace?.alerts.send(.notification(sessionID: sessionID, title: "", body: message))
        }
        reveal = { [weak workspace] sessionID in workspace?.revealSession(id: sessionID) }
        workspaces = { [workspace] in [workspace] }
        activeWorkspace = { [workspace] in workspace }
    }

    /// Every watched project, window by window.
    private var watchedProjects: [Project] { workspaces().flatMap(\.projects) }

    // MARK: - Reading

    /// The agent state of session `id`, nil until one is recognized.
    public func status(for sessionID: UUID) -> AgentStatus? {
        states[sessionID]?.status
    }

    /// Everything the monitor keeps about session `id`'s agent, while it
    /// keeps anything.
    public func state(for sessionID: UUID) -> AgentSessionState? {
        states[sessionID]
    }

    /// The badge of one pane: its agent when blocked, done, working or
    /// starting.
    public func rollup(forSession id: UUID) -> AgentRollup? {
        AgentRollup.of(status(for: id).map { [$0] } ?? [])
    }

    /// The badge of a tab or a project: the most pressing state among the
    /// given terminals, and how many are in it.
    public func rollup(forSessions ids: [UUID]) -> AgentRollup? {
        AgentRollup.of(ids.compactMap(status(for:)))
    }

    public func rollup(for tab: PaneTab) -> AgentRollup? { rollup(forSessions: tab.sessions.map(\.id)) }
    public func rollup(for project: Project) -> AgentRollup? { rollup(forSessions: project.sessions.map(\.id)) }

    /// Whether `id` is the pane the user is looking at: the focused pane of
    /// the selected project's tab, in the active window — what a completion
    /// needs to count as seen.
    public func isFocused(_ sessionID: UUID) -> Bool {
        isWindowActive() && activeWorkspace()?.focusedSession?.id == sessionID
    }

    // MARK: - The roster and attention

    /// One row of the sidebar's Agents section.
    public struct RosterEntry: Identifiable {
        /// The session's ID: a pane holds one agent at a time, and the ID
        /// survives phase changes, so a row never re-identifies.
        public let id: UUID
        public let session: TerminalSession
        public let project: Project
        public let tab: PaneTab
        public let state: AgentSessionState
    }

    /// Every terminal with an agent, in project order, then tab order, then
    /// split order. Deliberately not sorted by state, so rows never jump
    /// under the pointer; the badges make blocked and done stand out.
    public var roster: [RosterEntry] {
        watchedProjects.flatMap { project in
            project.tabs.flatMap { tab in
                tab.sessions.compactMap { session -> RosterEntry? in
                    guard let state = states[session.id], state.status != nil else { return nil }
                    return RosterEntry(id: session.id, session: session, project: project, tab: tab, state: state)
                }
            }
        }
    }

    /// Whether any agent is blocked or has an unseen completion.
    public var hasAttention: Bool {
        watchedProjects.contains { project in
            project.sessions.contains {
                let phase = status(for: $0.id)?.phase
                return phase == .blocked || phase == .done
            }
        }
    }

    /// The agent Ctrl+Shift+A goes to next: blocked agents first, then
    /// unseen completions, each in project, tab and split order; after the
    /// focused one when it is among them, else the first. Nil when none
    /// needs attention.
    public func nextAttention() -> TerminalSession? {
        let ordered = watchedProjects.flatMap { $0.tabs.flatMap(\.sessions) }
        let attention = ordered.filter { status(for: $0.id)?.phase == .blocked }
            + ordered.filter { status(for: $0.id)?.phase == .done }
        guard !attention.isEmpty else { return nil }
        if let current = activeWorkspace()?.focusedSession,
           let index = attention.firstIndex(where: { $0.id == current.id }) {
            return attention[(index + 1) % attention.count]
        }
        return attention[0]
    }

    /// Ctrl+Shift+A: reveals the next agent needing attention and, as an
    /// explicit focus, acknowledges its completion. Automation reads never
    /// come here.
    public func focusNextAttention() {
        guard let next = nextAttention() else { return }
        focusAgent(next)
    }

    /// Reveals `session`'s pane and marks a finished agent seen — a click
    /// on its row in the Agents section, which is an explicit focus.
    public func focusAgent(_ session: TerminalSession) {
        reveal(session.id)
        markSeen(session)
    }

    /// The user's name for the agent in session `id`; nil or blank goes back
    /// to the automatic name. Only surrounding whitespace is touched: a
    /// label is the user's own text, never a terminal payload.
    public func rename(sessionID: UUID, to label: String?) {
        guard let state = states[sessionID], state.status != nil else { return }
        state.customLabel = label.flatMap(KeroAgentRoster.normalizedLabel)
    }

    // MARK: - The timer

    /// Ticks every `interval` until `stop()`. Idempotent.
    public func start(interval: Duration = .milliseconds(750)) {
        guard timer == nil else { return }
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    /// Stops the timer, at quit. Idempotent.
    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// One pass over every live terminal, in workspace order: process
    /// recognition, the session reference, remote probes, and the resume of
    /// a pane restored with an agent. States of terminals that left the
    /// workspace are dropped. A Codex pane's open files and a remote probe
    /// are read off the main actor, and land after the pass.
    public func tick() {
        let sessions = watchedProjects.flatMap(\.sessions)
        let live = Set(sessions.map(\.id))
        for id in states.keys where !live.contains(id) { states[id] = nil }
        for session in sessions where !session.hasExited {
            refresh(session, state: ensureState(for: session), isFocused: isFocused(session.id))
        }
    }

    // MARK: - States

    /// The state of `session`, made on first sight. A session first seen
    /// with a restored agent is a restored pane, and gets its resume
    /// decision now — exactly once, since a state is made once.
    @discardableResult
    func ensureState(for session: TerminalSession) -> AgentSessionState {
        if let state = states[session.id] { return state }
        let state = AgentSessionState(sessionID: session.id)
        state.onChange = { [weak self, weak session] state in
            guard let self, let session else { return }
            self.stateChanged(state, session: session)
        }
        states[session.id] = state
        if let restored = session.restoredAgent {
            considerResume(session, state: state, snapshot: restored)
        }
        return state
    }

    /// A published field changed: views hear of it, and the session saves
    /// the agent a relaunch should resume.
    private func stateChanged(_ state: AgentSessionState, session: TerminalSession) {
        objectWillChange.send()
        let saved = state.resumeSnapshot ?? state.pendingRestore
        if session.restoredAgent != saved { session.restoredAgent = saved }
    }

    func session(withID id: UUID) -> TerminalSession? {
        watchedProjects.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    // MARK: - Codex threads

    /// Every live Codex thread, shared by all panes and read at most once
    /// per three seconds.
    func liveCodexThreads() -> [KeroCodexThread] {
        let now = environment.now()
        if let codexThreads, now.timeIntervalSince(codexThreads.readAt) < Self.codexThreadsLifetime,
           now >= codexThreads.readAt {
            return codexThreads.threads
        }
        let home = KeroAgentResume.codexHomeURL(homeURL: environment.homeURL, environment: environment.variables)
        let threads = KeroAgentResume.codexLiveThreads(
            codexHome: home, known: codexThreads?.threads ?? []
        )
        codexThreads = (threads, now)
        return threads
    }

    /// Whether another live pane runs a Codex agent in `cwd` that holds no
    /// session reference yet.
    ///
    /// The other pane's agent is recognized here when its status does not
    /// name one: a Codex started since the last tick has no status yet, and
    /// a pane that ignored it would take the thread of a TUI started just
    /// before its own — whichever pane came first in the workspace won.
    func hasOtherUnreferencedCodexAgent(cwd: String, excluding sessionID: UUID) -> Bool {
        let directory = URL(fileURLWithPath: cwd).standardizedFileURL.path
        return watchedProjects.flatMap(\.sessions).contains { other in
            guard other.id != sessionID, !other.hasExited, states[other.id]?.sessionReference == nil,
                  let processID = codexProcess(in: other),
                  let otherDirectory = environment.workingDirectory(processID)
            else { return false }
            return URL(fileURLWithPath: otherDirectory).standardizedFileURL.path == directory
        }
    }

    /// The Codex process of `session`: the one its status names, else a
    /// Codex in front of its shell.
    private func codexProcess(in session: TerminalSession) -> Int32? {
        if let status = states[session.id]?.status, status.kind == .codex, let processID = status.processID {
            return processID
        }
        guard let foreground = environment.foregroundPID(session), foreground != environment.shellPID(session),
              environment.recognize(foreground) == .codex
        else { return nil }
        return foreground
    }

    /// Conversation IDs every other live pane already holds, so one
    /// conversation is never attributed to two panes.
    func claimedConversationIDs(excluding sessionID: UUID) -> Set<String> {
        Set(watchedProjects.flatMap(\.sessions).compactMap { other -> String? in
            guard other.id != sessionID, !other.hasExited else { return nil }
            return states[other.id]?.sessionReference?.sessionID
        })
    }
}
