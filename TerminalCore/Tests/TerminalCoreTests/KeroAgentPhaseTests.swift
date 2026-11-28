//
//  KeroAgentPhaseTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore
import TerminalCoreFixtures

/// The agent lifecycle names are protocol: `Tests/Fixtures/Agent/phases.json`
/// spells them, and the type every frontend uses has to keep spelling them
/// the same.
struct KeroAgentPhaseTests {
    @Test func everyPhaseIsNamedAsTheFixtureNamesIt() throws {
        let fixture = try AgentPhaseFixture.load()
        #expect(KeroAgentPhase.allCases.map(\.rawValue) == fixture.phases)
        #expect(KeroAgentStateAuthority.allCases.map(\.rawValue) == fixture.authorities)
    }

    /// The JSON form, which is what `agent.get` writes and a client reads:
    /// each name as a bare string, both ways.
    @Test func eachPhaseTravelsAsItsName() throws {
        let fixture = try AgentPhaseFixture.load()
        for name in fixture.phases {
            let phase = try #require(KeroAgentPhase(rawValue: name), "\(name)")
            #expect(String(decoding: try JSONEncoder().encode([phase]), as: UTF8.self) == "[\"\(name)\"]")
            #expect(try JSONDecoder().decode([KeroAgentPhase].self, from: Data("[\"\(name)\"]".utf8)) == [phase])
        }
        for name in fixture.authorities {
            let authority = try #require(KeroAgentStateAuthority(rawValue: name), "\(name)")
            #expect(String(decoding: try JSONEncoder().encode([authority]), as: UTF8.self) == "[\"\(name)\"]")
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode([KeroAgentPhase].self, from: Data("[\"thinking\"]".utf8))
        }
    }

    /// A hook may report every state but `created`, which only Terminal
    /// sets when it declares an agent.
    @Test func everyStateButCreatedIsReportable() throws {
        let fixture = try AgentPhaseFixture.load()
        #expect(fixture.reportable == KeroAgentPhase.allCases.filter { $0 != .created }.map(\.rawValue))
    }

    /// The states the bundled hooks report reach `agent.report` as names
    /// it accepts: every event either hook maps, in every shape it reads.
    @Test func everyStateAHookReportsIsReportable() throws {
        let reportable = Set(try AgentPhaseFixture.load().reportable)
        let inputs: [KeroJSONValue?] = [
            nil,
            .object(["notification_type": .string("permission_prompt")]),
            .object(["notification_type": .string("idle_prompt")]),
            .object(["background_tasks": .array([])]),
            .object(["background_tasks": .array([.object(["type": .string("subagent"), "id": .string("a")])])]),
            .object(["agent_id": .string("a"), "agent_type": .string("Explore")]),
        ]
        let events = [
            "UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "PermissionRequest", "Notification",
            "Interrupt", "Stop", "StopFailure", "SubagentStart", "SubagentStop",
        ]
        var reported = Set<String>()
        for agent in [KeroAgentHook.Agent.claude, .codex] {
            for event in events {
                for input in inputs {
                    for case let .report(state, _) in KeroAgentHook.actions(agent: agent, event: event, input: input) {
                        reported.insert(state)
                    }
                }
            }
        }
        #expect(reported == ["working", "blocked", "idle"])
        #expect(reported.isSubset(of: reportable))
    }
}
