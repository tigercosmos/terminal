//
//  PhaseFixtureTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalCoreFixtures
import Testing

@testable import AgentModel

/// The agent model's phases are TerminalCore's, whose names
/// `Agent/phases.json` spells: each one the fixture names reads in the
/// sidebar and takes its place in a badge's rollup.
struct PhaseFixtureTests {
    @Test func everyPhaseTheProtocolNamesHasALabelAndARank() throws {
        let names = try AgentPhaseFixture.load().phases
        let phases = try names.map { try #require(KeroAgentPhase(rawValue: $0), "\($0)") }
        #expect(phases == KeroAgentPhase.allCases)
        for phase in phases {
            #expect(!phase.rosterLabel.isEmpty, "\(phase)")
        }
        // Blocked, then done, then working, as the badges rank them; each
        // rank once.
        let ranked = phases.sorted { $0.rollupPriority > $1.rollupPriority }.map(\.rawValue)
        #expect(ranked == ["blocked", "done", "working", "unknown", "created", "idle"])
    }

    @Test func aRollupShowsTheMostPressingVisibleState() throws {
        func status(_ name: String) throws -> AgentStatus {
            AgentStatus(
                alias: name, kind: .claude, phase: try #require(KeroAgentPhase(rawValue: name)),
                authority: .integration, reason: "", updatedAt: Date(), processID: nil, unseen: false
            )
        }
        let all = try AgentPhaseFixture.load().phases.map(status)
        #expect(AgentRollup.of(all) == AgentRollup(phase: .blocked, count: 1))
        #expect(AgentRollup.of(try ["idle", "unknown"].map(status)) == nil)
    }
}
