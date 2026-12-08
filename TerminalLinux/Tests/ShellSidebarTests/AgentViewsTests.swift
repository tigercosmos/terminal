//
//  AgentViewsTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellInterfaces
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellSidebar

/// The project rows' badges, the tabs' indicators and the Agents section,
/// over an `AgentStatusSource` the test scripts — the views never see the
/// agent model.
@MainActor
final class ScriptedAgents {
    let source = AgentStatusSource()
    var badges: [UUID: AgentBadgeState] = [:]
    var roster: [AgentRosterItem] = []
    var revealed: [UUID] = []
    var renamed: [(UUID, String?)] = []

    init() {
        source.badge = { [unowned self] in badges[$0] }
        source.rollup = { [unowned self] ids in
            ids.compactMap { badges[$0] }.max { rank($0.phase) < rank($1.phase) }
        }
        source.roster = { [unowned self] in roster }
        source.reveal = { [unowned self] in revealed.append($0) }
        source.rename = { [unowned self] in renamed.append(($0, $1)) }
    }

    private func rank(_ phase: AgentBadgeState.Phase) -> Int {
        [.idle, .created, .unknown, .working, .done, .blocked].firstIndex(of: phase) ?? 0
    }

    func item(
        _ session: TerminalSession, name: String, phase: AgentBadgeState.Phase, label: Bool = false,
        subagents: [AgentRosterItem.Subagent] = []
    ) -> AgentRosterItem {
        AgentRosterItem(
            sessionID: session.id, name: name, stateLabel: phase.rawValue, stateHelp: "", phase: phase,
            projectName: "proj", tabTitle: "tab", subagents: subagents, hasCustomLabel: label, editableName: name
        )
    }
}

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct AgentViewsTests {
    private func sidebar(_ workspace: Workspace, _ agents: ScriptedAgents)
        -> (ProjectSidebarView, UnsafeMutablePointer<GtkWidget>) {
        let sidebar = ProjectSidebarView(workspace: workspace, agentStatus: agents.source)
        sidebar.chooseDirectory = { _, _ in Issue.record("no dialog may be shown") }
        let window = host(sidebar.widget, width: 280, height: 700)
        settle(sidebar, window)
        return (sidebar, window)
    }

    private func settle(_ sidebar: ProjectSidebarView, _ window: UnsafeMutablePointer<GtkWidget>) {
        drainMainLoop()
        allocate(window, sidebar.widget, width: 280, height: 700)
        drainMainLoop()
    }

    private func tooltip(_ widget: UnsafeMutablePointer<GtkWidget>) -> String? {
        gtk_widget_get_tooltip_text(widget).map { String(cString: $0) }
    }

    private func text(_ label: UnsafeMutablePointer<GtkWidget>) -> String {
        String(cString: gtk_label_get_text(terminal_gtk_label(label)))
    }

    @Test func aProjectRowShowsItsTerminalsMostPressingState() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let project = workspace.projects[0]
        project.newSession()
        let agents = ScriptedAgents()
        let (view, window) = sidebar(workspace, agents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let row = try #require(view.row(for: project.id))
        #expect(gtk_widget_get_visible(row.agentBadge.widget) == 0)

        agents.badges[project.sessions[0].id] = AgentBadgeState(phase: .working)
        agents.badges[project.sessions[1].id] = AgentBadgeState(phase: .blocked)
        agents.source.changed()
        settle(view, window)
        #expect(gtk_widget_get_visible(row.agentBadge.widget) != 0)
        #expect(row.agentBadge.state?.phase == .blocked)
        #expect(tooltip(row.agentBadge.widget) == "Agent needs attention")
        #expect(gtk_widget_has_css_class(row.agentBadge.widget, "capsule") != 0)
        // The other project has none.
        #expect(view.row(for: workspace.projects[1].id)?.agentBadge.state == nil)

        agents.badges = [:]
        agents.source.changed()
        settle(view, window)
        #expect(gtk_widget_get_visible(row.agentBadge.widget) == 0)
    }

    @Test func theAgentsSectionListsTheRosterAsPlainText() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 2)
        let (a, b) = (workspace.projects[0].sessions[0], workspace.projects[1].sessions[0])
        let agents = ScriptedAgents()
        let (view, window) = sidebar(workspace, agents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        #expect(gtk_widget_get_visible(view.agents.widget) == 0)

        agents.roster = [
            agents.item(a, name: "<b>reviewer</b> &amp;", phase: .blocked),
            agents.item(b, name: "builder", phase: .working, subagents: [.init(type: "Explore", count: 2)]),
        ]
        agents.source.changed()
        settle(view, window)
        #expect(gtk_widget_get_visible(view.agents.widget) != 0)
        #expect(view.agents.rows.map(\.sessionID) == [a.id, b.id])
        let first = view.agents.rows[0]
        // Markup in a name is text, never interpreted.
        #expect(text(first.nameLabel) == "<b>reviewer</b> &amp;")
        #expect(gtk_label_get_use_markup(terminal_gtk_label(first.nameLabel)) == 0)
        #expect(text(first.locationLabel) == "proj › tab")
        #expect(text(first.stateLabel) == "blocked")
        #expect(first.badge.state?.phase == .blocked)
        let labels = descendantLabels(view.agents.rows[1].root)
        #expect(labels.contains("Explore"))

        // A state change updates the row in place.
        let root = first.root
        agents.roster[0] = agents.item(a, name: "<b>reviewer</b> &amp;", phase: .done)
        agents.source.changed()
        settle(view, window)
        #expect(view.agents.rows[0].root == root)
        #expect(view.agents.rows[0].badge.state?.phase == .done)

        // Activating a row reveals the agent.
        gtk_widget_activate(root)
        drainMainLoop()
        #expect(agents.revealed == [a.id])

        // The roster shrinks: the row goes; empty, the section hides.
        agents.roster.removeFirst()
        agents.source.changed()
        settle(view, window)
        #expect(view.agents.rows.map(\.sessionID) == [b.id])
        agents.roster = []
        agents.source.changed()
        settle(view, window)
        #expect(gtk_widget_get_visible(view.agents.widget) == 0)
    }

    @Test func renameAndTheMenuFollowMacOS() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let session = workspace.projects[0].sessions[0]
        let agents = ScriptedAgents()
        agents.roster = [agents.item(session, name: "claude", phase: .working)]
        let (view, window) = sidebar(workspace, agents)
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        let section = view.agents

        func labels(_ items: [MenuItem]) -> [String] {
            items.flatMap { item -> [String] in
                switch item {
                case .section(let inner, _): labels(inner)
                case .action(let label, _, _): [label]
                default: []
                }
            }
        }
        #expect(labels(section.contextMenuItems(for: session.id)) == ["Rename Agent…", "Reveal Pane"])
        agents.roster = [agents.item(session, name: "Mine", phase: .working, label: true)]
        agents.source.changed()
        settle(view, window)
        #expect(labels(section.contextMenuItems(for: session.id)) == ["Rename Agent…", "Use Agent Name", "Reveal Pane"])

        section.beginRename(session.id)
        let row = try #require(section.row(for: session.id))
        #expect(String(cString: gtk_editable_get_text(terminal_gtk_editable(row.renameEntry))) == "Mine")
        gtk_editable_set_text(terminal_gtk_editable(row.renameEntry), "  Reviewer ")
        emitActivate(row.renameEntry)
        drainMainLoop()
        #expect(agents.renamed.count == 1)
        #expect(agents.renamed.first?.0 == session.id)
        #expect(agents.renamed.first?.1 == "  Reviewer ")
        #expect(section.renamingSessionID == nil)

        // A field left as it began names nothing: the agent keeps its own.
        section.beginRename(session.id)
        emitActivate(row.renameEntry)
        drainMainLoop()
        #expect(agents.renamed.count == 1)
        #expect(section.renamingSessionID == nil)

        // Rename Agent… from the menu opens the field once the menu has
        // gone, whose closing would take the keyboard from it.
        let menu = section.prepareMenu(for: session.id)
        #expect(Widgets.activateAction(section.widget, "agents.rename"))
        #expect(section.renamingSessionID == nil, "not while the menu is closing")
        section.endMenu(menu)
        drainMainLoop()
        #expect(section.renamingSessionID == session.id)
        section.finishRename(session.id, to: nil)

        // Another menu opened before the field could: the request is dropped.
        section.prepareMenu(for: session.id)
        #expect(Widgets.activateAction(section.widget, "agents.rename"))
        let later = section.prepareMenu(for: session.id)
        drainMainLoop()
        #expect(section.renamingSessionID == nil)
        section.endMenu(later)

        // Collapsing hides the rows, not the heading.
        section.toggleCollapsed()
        #expect(gtk_revealer_get_reveal_child(terminal_gtk_revealer(section.revealer)) == 0)
        #expect(gtk_widget_get_visible(section.widget) != 0)
    }

    @Test func aTabsBadgeFollowsItsAgents() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let project = workspace.projects[0]
        project.newSession()
        let agents = ScriptedAgents()
        let contents = FakeContentFactory()
        let tabs = ProjectTabsView(workspace: workspace, agentStatus: agents.source, makeTabContent: contents.factory)
        let window = host(Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.tabBar, tabs.widget]))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        drainMainLoop()
        let first = project.tabs[0].id
        #expect(tabs.stripTab(first)?.agent == nil)

        agents.badges[project.tabs[0].sessions[0].id] = AgentBadgeState(phase: .working)
        agents.source.changed()
        drainMainLoop()
        #expect(tabs.stripTab(first)?.agent?.phase == .working)
        #expect(tabs.stripTab(first)?.tooltip?.hasSuffix("\nAgent working") == true)

        agents.badges[project.tabs[0].sessions[0].id] = AgentBadgeState(phase: .blocked)
        agents.source.changed()
        drainMainLoop()
        #expect(tabs.stripTab(first)?.agent?.phase == .blocked)
        // The other tab has none.
        #expect(tabs.stripTab(project.tabs[1].id)?.agent == nil)

        agents.badges = [:]
        agents.source.changed()
        drainMainLoop()
        #expect(tabs.stripTab(first)?.agent == nil)
    }

    @Test func aBadgeSaysItsStateInWordsShapeAndColour() {
        let badge = AgentBadge()
        let widget = g_object_ref_sink(badge.widget)
        defer { g_object_unref(widget) }
        #expect(gtk_widget_get_visible(badge.widget) == 0)
        for (phase, words) in [
            (AgentBadgeState.Phase.created, "Agent starting"), (.working, "Agent working"),
            (.blocked, "Agent needs attention"), (.done, "Agent finished"),
        ] {
            badge.apply(AgentBadgeState(phase: phase))
            #expect(tooltip(badge.widget) == words)
            #expect(gtk_widget_has_css_class(badge.widget, phase.rawValue) != 0)
            #expect((gtk_widget_has_css_class(badge.widget, "capsule") != 0) == (phase == .blocked || phase == .done))
        }
        badge.apply(AgentBadgeState(phase: .working, count: 3))
        #expect(tooltip(badge.widget) == "3 agents working")
        #expect(descendantLabels(badge.widget).contains("3"))
        // Working turns: a spinner, which GTK stills when animations are off.
        var hasSpinner = false
        var child = gtk_widget_get_first_child(badge.widget)
        while let current = child {
            if terminal_object_is_a(UnsafeMutableRawPointer(current), gtk_spinner_get_type()) != 0 { hasSpinner = true }
            child = gtk_widget_get_next_sibling(current)
        }
        #expect(hasSpinner)
        badge.apply(nil)
        #expect(gtk_widget_get_visible(badge.widget) == 0)
    }

    private func descendantLabels(_ root: UnsafeMutablePointer<GtkWidget>) -> [String] {
        var found: [String] = []
        func visit(_ widget: UnsafeMutablePointer<GtkWidget>) {
            if terminal_object_is_a(UnsafeMutableRawPointer(widget), gtk_label_get_type()) != 0 {
                found.append(text(widget))
            }
            var child = gtk_widget_get_first_child(widget)
            while let current = child {
                visit(current)
                child = gtk_widget_get_next_sibling(current)
            }
        }
        visit(root)
        return found
    }
}

/// Emits `activate` on `widget`, what Return in an entry ends in.
/// `g_signal_emit_by_name` is variadic.
@MainActor
private func emitActivate(_ widget: UnsafeMutablePointer<GtkWidget>) {
    var instance = GValue()
    g_value_init(&instance, terminal_object_type(widget))
    g_value_set_object(&instance, widget)
    g_signal_emitv(&instance, g_signal_lookup("activate", terminal_object_type(widget)), 0, nil)
    g_value_unset(&instance)
}
