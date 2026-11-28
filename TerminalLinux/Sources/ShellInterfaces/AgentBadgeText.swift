//
//  AgentBadgeText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources

/// The words of an agent badge and of an agent's row, under the macOS app's
/// English keys (terminal/AgentStatusBadge.swift, SidebarAgentsSection.swift),
/// so the same catalog entries translate both.
enum AgentBadgeText {
    static func description(phase: AgentBadgeState.Phase, count: Int) -> String {
        if count <= 1 {
            return switch phase {
            case .created: AppLocalization.string("Agent starting", comment: "Agent badge tooltip.")
            case .working: AppLocalization.string("Agent working", comment: "Agent badge tooltip.")
            case .blocked: AppLocalization.string("Agent needs attention", comment: "Agent badge tooltip.")
            case .done: AppLocalization.string("Agent finished", comment: "Agent badge tooltip.")
            case .idle: AppLocalization.string("Agent idle", comment: "Agent badge tooltip.")
            case .unknown: AppLocalization.string("Agent state unknown", comment: "Agent badge tooltip.")
            }
        }
        return switch phase {
        case .created: AppLocalization.string("\(count) agents starting", comment: "Agent badge tooltip.")
        case .working: AppLocalization.string("\(count) agents working", comment: "Agent badge tooltip.")
        case .blocked: AppLocalization.string("\(count) agents need attention", comment: "Agent badge tooltip.")
        case .done: AppLocalization.string("\(count) agents finished", comment: "Agent badge tooltip.")
        case .idle: AppLocalization.string("\(count) agents idle", comment: "Agent badge tooltip.")
        case .unknown: AppLocalization.string("\(count) agents in an unknown state", comment: "Agent badge tooltip.")
        }
    }

    static func rowLabel(name: String, state: String, project: String, tab: String, subagents: Int) -> String {
        guard subagents > 0 else {
            return AppLocalization.string(
                "\(name), \(state), in project \(project), tab \(tab)",
                comment: "Accessibility label for an agent row in the sidebar. Placeholders: agent name, agent state (such as “working”), project name, tab title."
            )
        }
        return AppLocalization.string(
            "\(name), \(state), in project \(project), tab \(tab), running \(subagents) subagents",
            comment: "Accessibility label for an agent row in the sidebar when the agent runs subagents. Placeholders: agent name, agent state (such as “working”), project name, tab title, how many subagents."
        )
    }
}
