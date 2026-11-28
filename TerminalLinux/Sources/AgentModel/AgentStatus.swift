//
//  AgentStatus.swift
//  TerminalLinux
//
//  Ported from terminal/AgentAutomation.swift (`KeroAgentPhase`'s
//  `rollupPriority` and `rosterLabel`, `KeroAgentStatus`, `KeroAgentRollup`,
//  `PaneTab.rollup`) at c8401e4.
//

import Foundation
import TerminalCore

// The lifecycle states and who set them are TerminalCore's `KeroAgentPhase`
// and `KeroAgentStateAuthority`, which macOS and the `terminal` command
// read too: their raw values are the automation protocol's (`agent.get` →
// `state`, `authority`). What a state means for the app's chrome is here.

extension KeroAgentPhase {
    /// Which state a tab or project shows when its panes disagree:
    /// blocked, then done, then working.
    var rollupPriority: Int {
        switch self {
        case .blocked: 6
        case .done: 5
        case .working: 4
        case .unknown: 3
        case .created: 2
        case .idle: 1
        }
    }

    /// Short state shown beside an agent's name in the sidebar's Agents
    /// section. `created` reads as "starting", the word the badges already
    /// use for it.
    public var rosterLabel: String {
        switch self {
        case .created: AgentText.rosterStarting
        case .working: AgentText.rosterWorking
        case .blocked: AgentText.rosterBlocked
        case .done: AgentText.rosterDone
        case .idle: AgentText.rosterIdle
        case .unknown: AgentText.rosterUnknown
        }
    }
}

/// What one pane's agent is doing, as views and `agent.get` read it — the
/// macOS `KeroAgentStatus`.
public struct AgentStatus: Equatable, Sendable {
    public let alias: String
    public let kind: KeroAgentKind
    public let phase: KeroAgentPhase
    public let authority: KeroAgentStateAuthority
    /// Why the state is what it is, in English, for `agent.get`. Never shown
    /// as markup: part of it can come from a hook (`agent.report`'s reason).
    public let reason: String
    public let updatedAt: Date
    public let processID: Int32?
    /// A completion stays unseen until the pane itself is focused. Reads
    /// through the automation API deliberately leave it alone.
    public let unseen: Bool

    public init(
        alias: String, kind: KeroAgentKind, phase: KeroAgentPhase, authority: KeroAgentStateAuthority,
        reason: String, updatedAt: Date, processID: Int32?, unseen: Bool
    ) {
        self.alias = alias
        self.kind = kind
        self.phase = phase
        self.authority = authority
        self.reason = reason
        self.updatedAt = updatedAt
        self.processID = processID
        self.unseen = unseen
    }
}

/// The state a tab or project badge shows for several panes: the most
/// pressing phase and how many panes are in it — the macOS `KeroAgentRollup`.
public struct AgentRollup: Equatable, Sendable {
    public let phase: KeroAgentPhase
    public let count: Int

    public init(phase: KeroAgentPhase, count: Int) {
        self.phase = phase
        self.count = count
    }

    /// The rollup of `statuses`; nil when none is worth chrome. Idle and
    /// unknown stay useful to automation clients but are not actionable
    /// enough to occupy a pane, tab or project badge.
    public static func of(_ statuses: [AgentStatus]) -> AgentRollup? {
        let visible = statuses.filter { $0.phase != .idle && $0.phase != .unknown }
        guard let phase = visible.map(\.phase).max(by: { $0.rollupPriority < $1.rollupPriority }) else {
            return nil
        }
        return AgentRollup(phase: phase, count: visible.filter { $0.phase == phase }.count)
    }
}
