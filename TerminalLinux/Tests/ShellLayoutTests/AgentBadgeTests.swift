//
//  AgentBadgeTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellInterfaces
import TerminalCore
import Testing
import WorkspaceModel

@testable import ShellLayout

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct PaneAgentBadgeTests {
    @Test func aTerminalsHeaderShowsItsAgentsBadge() throws {
        let (workspace, factory, project, tab) = makeWorkspace()
        _ = factory
        project.split(toward: .right)
        let source = AgentStatusSource()
        var badges: [UUID: AgentBadgeState] = [:]
        source.badge = { badges[$0] }
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace, agentStatus: source)
        let widget = owned(view.widget)
        defer { g_object_unref(widget) }
        layOut(view.widget, width: 800, height: 600)
        drainMainLoop()

        let sessions = tab.sessions
        let slots = tab.allPanes.compactMap { view.slots[$0.id] }
        #expect(slots.count == 2)
        #expect(slots.allSatisfy { $0.agentBadge.state == nil && gtk_widget_get_visible($0.agentBadge.widget) == 0 })

        badges[sessions[0].id] = AgentBadgeState(phase: .working)
        source.changed()
        drainMainLoop()
        let first = try #require(tab.allPanes.first.flatMap { view.slots[$0.id] })
        #expect(first.agentBadge.state?.phase == .working)
        #expect(gtk_widget_get_visible(first.agentBadge.widget) != 0)
        // In the header, beside the title, which shows only while split.
        #expect(gtk_widget_is_ancestor(first.agentBadge.widget, first.header) != 0)
        #expect(gtk_widget_get_visible(first.header) != 0)
        let second = try #require(tab.allPanes.last.flatMap { view.slots[$0.id] })
        #expect(second.agentBadge.state == nil)

        badges[sessions[0].id] = AgentBadgeState(phase: .done)
        source.changed()
        drainMainLoop()
        #expect(first.agentBadge.state?.phase == .done)
        badges = [:]
        source.changed()
        drainMainLoop()
        #expect(gtk_widget_get_visible(first.agentBadge.widget) == 0)
    }
}

/// A badge's phase is TerminalCore's `KeroAgentPhase` itself, not a copy
/// converted by name, which a phase the protocol gains would fall through —
/// taking its agent out of the roster with nothing said.
struct AgentBadgePhaseTests {
    @Test func everyPhaseOfTheProtocolIsDrawnAsItIs() {
        for phase in KeroAgentPhase.allCases {
            let state = AgentBadgeState(phase: phase, count: 2)
            #expect(state.phase == phase)
            #expect(!state.description.isEmpty && !AgentBadgeState(phase: phase).description.isEmpty)
        }
    }
}
