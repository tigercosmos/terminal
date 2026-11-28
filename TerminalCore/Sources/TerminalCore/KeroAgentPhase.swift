//
//  KeroAgentPhase.swift
//  TerminalCore
//

import Foundation

/// An agent's lifecycle state. The raw values are the automation protocol's:
/// `agent.get` and every pane snapshot write one as the agent's `state`,
/// `agent.report` reads one, and `terminal +agent wait --state` matches
/// against them — so a script or agent skill written against one frontend
/// reads every other unchanged. Renaming a case or its raw value is a
/// protocol change; `Tests/Fixtures/Agent/phases.json` spells the names,
/// and the tests of every frontend that loads it fail when one moves.
///
/// What each state means for chrome, notifications and prompts — the
/// rollup order, the sidebar label, which states take a guarded prompt —
/// stays with each frontend's agent model.
public nonisolated enum KeroAgentPhase: String, Codable, CaseIterable, Sendable {
    /// Declared or launched; the agent has not reported a turn yet.
    case created
    case working
    /// Waiting on the user: a permission prompt, a question, an error.
    case blocked
    /// Finished a turn the user has not seen.
    case done
    case idle
    /// Running, but nothing says what it is doing.
    case unknown
}

/// Who last set an agent's state, as `agent.get` writes it (`authority`).
/// The raw values are protocol, as `KeroAgentPhase`'s are.
public nonisolated enum KeroAgentStateAuthority: String, Codable, CaseIterable, Sendable {
    /// A native agent hook or plugin reported a complete lifecycle event.
    case integration
    /// Terminal recognized the foreground executable.
    case process
    /// Terminal just launched or prompted the agent and is awaiting a
    /// lifecycle event.
    case command
}
