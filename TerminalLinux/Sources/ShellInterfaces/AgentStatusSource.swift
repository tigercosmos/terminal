//
//  AgentStatusSource.swift
//  TerminalLinux
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// What one agent badge shows: the most pressing state of the terminals it
/// stands for, and how many are in it — macOS `KeroAgentRollup`, as the
/// views see it. The pieces showing badges never import the agent model;
/// the app turns its states into these.
public struct AgentBadgeState: Equatable, Sendable {
    /// The agent states a badge draws: TerminalCore's, the protocol's own,
    /// not a copy of them. A copy converted by name could miss a phase the
    /// protocol gains, and an agent in it would drop out of the roster with
    /// nothing said; with the shared type, every place that draws one —
    /// the glyph, the words (`AgentBadgeText`), the sidebar's indicator —
    /// switches over it, and a new phase is a compile error there until it
    /// is drawn.
    public typealias Phase = KeroAgentPhase

    public let phase: Phase
    public let count: Int

    public init(phase: Phase, count: Int = 1) {
        self.phase = phase
        self.count = max(count, 1)
    }

    /// Blocked and done want the user: the only two that post a
    /// notification, and the only two drawn as a filled capsule.
    public var wantsAttention: Bool { phase == .blocked || phase == .done }

    /// The tooltip and what a screen reader says — macOS's wording.
    public var description: String {
        AgentBadgeText.description(phase: phase, count: count)
    }
}

/// One row of the sidebar's Agents section, already in words.
public struct AgentRosterItem: Equatable, Sendable {
    /// The terminal the agent runs in, which revealing it selects.
    public let sessionID: UUID
    /// The user's label, else the alias, else the kind's name — plain text,
    /// never markup.
    public let name: String
    /// "working", "blocked", … or a remote agent's hook state.
    public let stateLabel: String
    /// A remote agent's hook setup, explained; empty for most.
    public let stateHelp: String
    public let phase: AgentBadgeState.Phase
    public let projectName: String
    public let tabTitle: String
    /// Subagents by type, with how many of each.
    public let subagents: [Subagent]
    /// Whether the name is the user's own, which Use Agent Name undoes.
    public let hasCustomLabel: Bool
    /// The name the rename field starts with: the shown name without a
    /// remote agent's host.
    public let editableName: String

    public struct Subagent: Equatable, Sendable {
        public let type: String
        public let count: Int

        public init(type: String, count: Int) {
            self.type = type
            self.count = count
        }
    }

    public init(
        sessionID: UUID, name: String, stateLabel: String, stateHelp: String, phase: AgentBadgeState.Phase,
        projectName: String, tabTitle: String, subagents: [Subagent], hasCustomLabel: Bool, editableName: String
    ) {
        self.sessionID = sessionID
        self.name = name
        self.stateLabel = stateLabel
        self.stateHelp = stateHelp
        self.phase = phase
        self.projectName = projectName
        self.tabTitle = tabTitle
        self.subagents = subagents
        self.hasCustomLabel = hasCustomLabel
        self.editableName = editableName
    }

    /// "project › tab", the row's second line.
    public var location: String { "\(projectName) › \(tabTitle)" }

    /// What a screen reader says for the row — macOS's wording.
    public var accessibilityLabel: String {
        AgentBadgeText.rowLabel(
            name: name, state: stateLabel, project: projectName, tab: tabTitle,
            subagents: subagents.reduce(0) { $0 + $1.count }
        )
    }
}

/// Where the pane header, the tabs, the project rows and the Agents section
/// read agent state from, keyed by terminal session ID, and what they ask of
/// the agents. The app fills the closures in from its agent monitor and
/// calls `changed()` whenever the monitor's states change; views observe
/// `objectWillChange` (`observe(owner:)`), which coalesces a burst of
/// changes into one render.
///
/// Each app window makes one and hands it to the views it builds; a test
/// does the same. A view built without one gets an empty source of its own
/// and shows no agent state.
///
/// Ownership: the window owns its source; the closures hold the app's
/// objects weakly. Threading: main actor.
public final class AgentStatusSource: nonisolated ObservableObject {
    /// Spelled out: with no `@Published` property, OpenCombine's synthesized
    /// publisher is a new one at every read, so a send would reach no one.
    public let objectWillChange = ObservableObjectPublisher()

    /// The badge of one terminal; nil when it has no agent worth chrome
    /// (none, idle or unknown).
    public var badge: @MainActor (_ sessionID: UUID) -> AgentBadgeState? = { _ in nil }
    /// The badge of several terminals — a tab's, a project's.
    public var rollup: @MainActor (_ sessionIDs: [UUID]) -> AgentBadgeState? = { _ in nil }
    /// Every agent, in project, tab and split order.
    public var roster: @MainActor () -> [AgentRosterItem] = { [] }
    /// Reveals the agent's pane and acknowledges its completion — a click on
    /// its row.
    public var reveal: @MainActor (_ sessionID: UUID) -> Void = { _ in }
    /// Sets (or with nil clears) the user's name for an agent.
    public var rename: @MainActor (_ sessionID: UUID, _ label: String?) -> Void = { _, _ in }

    public init() {}

    /// The states changed: every view showing them renders again, once.
    public func changed() {
        objectWillChange.send()
    }
}
