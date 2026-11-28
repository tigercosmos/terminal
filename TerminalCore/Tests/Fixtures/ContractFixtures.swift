//
//  ContractFixtures.swift
//  TerminalCore
//

import Foundation
import TerminalCore

/// The product rules more than one frontend implements, written down as
/// data every frontend's tests replay: which item a restored window selects
/// (`SessionRestore/`), the agent lifecycle names (`Agent/`), and what the
/// automation socket answers (`Automation/`). A change to one frontend's
/// copy of a rule fails that frontend's replay; a change to the rule itself
/// is a change to these files, which every frontend's tests then hold it
/// to.
///
/// Test support only: no app links this module. Nonisolated, unlike the
/// app code, so a parameterized test can load its arguments.
public nonisolated enum ContractFixtures {
    /// The directory the fixture files are in. Found from this source
    /// file's own path rather than a resource bundle: every test run, from
    /// SwiftPM or Xcode, has the source tree, and a bundle's location is
    /// what differs between build systems.
    public static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    /// The contents of `path`, relative to `directory`.
    public static func data(_ path: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(path))
    }

    /// The JSON file at `path` decoded as `type`.
    public static func decode<Value: Decodable>(_ type: Value.Type, from path: String) throws -> Value {
        try JSONDecoder().decode(type, from: data(path))
    }
}

/// The agent lifecycle names: `Agent/phases.json`.
public nonisolated struct AgentPhaseFixture: Decodable, Sendable {
    /// Every state an agent can be in, in declaration order.
    public let phases: [String]
    /// The states a hook may report through `agent.report`.
    public let reportable: [String]
    /// Who can have set a state.
    public let authorities: [String]

    public static func load() throws -> AgentPhaseFixture {
        try ContractFixtures.decode(AgentPhaseFixture.self, from: "Agent/phases.json")
    }
}
