//
//  ShellCheck+Agents.swift
//  TerminalLinux
//

import AgentModel
import CGtk
import CheckSupport
import Foundation
import ShellInterfaces
import ShellSettings
import TerminalApp
import WorkspaceModel

/// The agents end to end: a stand-in for Claude Code — a bash script named
/// `claude`, which recognition takes for the CLI from its argv — reports
/// what Claude Code's hooks would, through the same `terminal +agent
/// _integration claude …` command, from inside its pane. The badges, the
/// Agents section, the notification recorder, Ctrl+Shift+A with real keys
/// and the resume after a relaunch are checked against what it reported.
///
/// Its agent files — Claude Code's registry and transcript — are written
/// under the check's own home, which the shell's `AgentLocations` point at;
/// nothing reaches the user's `~/.claude`.
extension ShellCheck {
    /// The check's effects with the agents' folders under its own home and
    /// no variable of the user's moving them, no integration files — so
    /// nothing could be installed anywhere even if the setting were on — and
    /// no remote probe, whose helper would run in the home of the loopback
    /// ssh server the remote steps use, which is the user's own.
    func isolatingAgents(_ effects: AppEffects) -> AppEffects {
        var effects = effects
        effects.agentLocations = AgentLocations(
            home: URL(fileURLWithPath: "\(root)/home", isDirectory: true), variables: [:],
            integrationsDirectory: nil, skillDirectory: nil,
            codexMarketplace: URL(fileURLWithPath: "\(root)/data/terminal/codex-marketplace", isDirectory: true),
            probesRemoteHosts: false
        )
        return effects
    }

    static let fakeConversation = "5e1f0c2a-7b3d-4e8f-9a60-b1c2d3e4f5a6"

    /// What the stand-in reports, in Claude Code's hook order: a prompt
    /// submitted, a permission prompt, the end of its turn. Each waits for a
    /// line on its input, which the check types into its pane.
    static let fakeAgentScript = """
    #!/bin/bash
    # The shell check's stand-in for Claude Code. Recognized by its argv —
    # bash running a script named `claude` — and reporting through the
    # `terminal` command its hooks run, with the hook's JSON on stdin.
    sid="$1"; home="$2"
    mkdir -p "$home/.claude/sessions"
    printf '{"pid":%d,"sessionId":"%s"}' "$$" "$sid" > "$home/.claude/sessions/$$.json"
    terminal +agent _integration claude UserPromptSubmit </dev/null
    echo FAKE-AGENT-WORKING
    read -r _
    printf '%s' '{"notification_type":"permission_prompt"}' | terminal +agent _integration claude Notification
    echo FAKE-AGENT-BLOCKED
    read -r _
    printf '%s' '{}' | terminal +agent _integration claude Stop
    echo FAKE-AGENT-DONE
    read -r _
    """

    func agents() async throws {
        let shell = try await relaunch()
        let agentsMonitor = try unwrap(shell.agents?.monitor, "the agent monitor")
        if workspace.projects.isEmpty { workspace.newProject() }
        try await until("a project") { [self] in workspace.selectedSession != nil }
        let other = try unwrap(workspace.selectedProject, "the first project")
        other.rename(to: "notes")
        let project = workspace.newProject()
        project.rename(to: "agent-work")
        let agentSession = try unwrap(project.sessions.first, "the agent's terminal")
        project.split(toward: .right)
        let neighbour = try unwrap(project.selectedSession, "the split's terminal")
        expect(neighbour !== agentSession, "the split's new pane is focused, not the agent's")
        try await untilPrompt(agentSession, "the agent pane's prompt")
        try await untilPrompt(neighbour, "the neighbour's prompt")

        let bin = "\(root)/agentbin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: "\(bin)/claude", contents: Data(Self.fakeAgentScript.utf8), attributes: [.posixPermissions: 0o755]
        )
        // The transcript a relaunch checks for before resuming.
        let transcripts = "\(root)/home/.claude/projects/-check"
        try FileManager.default.createDirectory(atPath: transcripts, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(transcripts)/\(Self.fakeConversation).jsonl", contents: Data("{}\n".utf8))

        // Working: the prompt was submitted.
        try await run(
            "\(bin)/claude \(Self.fakeConversation) \(root)/home", in: agentSession, expecting: "FAKE-AGENT-WORKING",
            timeout: 10
        )
        try await until("the agent to be working", timeout: 5) {
            agentsMonitor.status(for: agentSession.id)?.phase == .working
        }
        let status = agentsMonitor.status(for: agentSession.id)
        expect(status?.authority == .integration && status?.alias == "claude",
               "the hook's report makes the pane's agent working (\(String(describing: status?.reason)))")
        try await untilBadges("the pane, tab and project badges to show working", project) { [self] in
            badgeTooltips(in: window.tabs.widget).contains("Agent working")
                // The project's row and the Agents section's.
                && badgeTooltips(in: window.sidebar.widget).filter({ $0 == "Agent working" }).count >= 2
                && tabIndicator(of: project, tab: 0) == "emblem-synchronizing-symbolic"
        }
        expect(true, "the pane header, the tab and the project row show the working badge")
        try await until("the Agents section's row") { [self] in
            widgetLabels(in: window.sidebar.agentsWidget).contains { $0.hasPrefix("agent-work › ") }
        }
        expect(widgetLabels(in: window.sidebar.agentsWidget).contains("working"), "the Agents section lists it, working")
        try await shoot("agents-working")

        // Blocked, in a pane the user is not looking at: a notification.
        let before = recorder.notifications.count
        surface(agentSession)?.sendText("\n")
        try await until("the agent to be blocked") { agentsMonitor.status(for: agentSession.id)?.phase == .blocked }
        try await until("the notification") { [self] in recorder.notifications.count > before }
        let posted = recorder.notifications.last
        expect(posted?.body == "claude needs attention" && posted?.sessionID == agentSession.id,
               "blocking in an unfocused pane posts “\(posted?.body ?? "")”")
        try await untilBadges("the blocked badges", project) { [self] in
            badgeTooltips(in: window.tabs.widget).contains("Agent needs attention")
                // The project's row and the Agents section's.
                && badgeTooltips(in: window.sidebar.widget).filter({ $0 == "Agent needs attention" }).count >= 2
                && tabIndicator(of: project, tab: 0) == "dialog-warning-symbolic"
                && tabNeedsAttention(of: project, tab: 0)
        }
        expect(true, "the badges turn to the blocked capsule, and the tab asks for attention")
        try await shoot("agents-blocked")

        // Ctrl+Shift+A, from another project, with real keys.
        workspace.select(projectID: other.id)
        try await until("the other project") { [self] in workspace.selectedProject === other }
        try await until("Next Agent Needing Attention to be enabled") { [self] in
            isActionEnabled("next-agent-attention")
        }
        input?.tap(UInt(Character("a").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("Ctrl+Shift+A to reveal the agent") { [self] in workspace.focusedSession === agentSession }
        expect(true, "Ctrl+Shift+A goes to the blocked agent in another project")
        expect(agentsMonitor.status(for: agentSession.id)?.phase == .blocked, "and a blocked agent stays blocked")

        // Done, unseen: the user looks away first.
        workspace.revealSession(id: neighbour.id)
        try await until("the neighbour focused") { [self] in workspace.focusedSession === neighbour }
        let beforeDone = recorder.notifications.count
        surface(agentSession)?.sendText("\n")
        try await until("the agent to be done") { agentsMonitor.status(for: agentSession.id)?.phase == .done }
        try await until("the finished notification") { [self] in recorder.notifications.count > beforeDone }
        expect(recorder.notifications.last?.body == "claude finished", "its turn ending unseen posts “claude finished”")
        try await untilBadges("the done badges", project) { [self] in
            badgeTooltips(in: window.sidebar.widget).contains("Agent finished")
                && tabIndicator(of: project, tab: 0) == "object-select-symbolic"
        }
        expect(true, "the badges show it finished")
        try await shoot("agents-done")
        try await until("the key to be enabled again") { [self] in isActionEnabled("next-agent-attention") }
        input?.tap(UInt(Character("a").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("the completion to be seen", timeout: 5) {
            agentsMonitor.status(for: agentSession.id)?.phase == .idle
        }
        expect(workspace.focusedSession === agentSession, "Ctrl+Shift+A acknowledges the completion it goes to")
        try await until("the key to be disabled with nothing needing attention") { [self] in
            !isActionEnabled("next-agent-attention")
        }
        expect(true, "and with nothing left needing attention the key goes back to the terminal")
        try await until("the conversation to be saved with the pane") {
            agentSession.restoredAgent?.reference.sessionID == Self.fakeConversation
        }
        expect(true, "the pane keeps the agent's conversation from its registry, for a relaunch")

        // Quit and relaunch: the conversation resumes in its pane, once.
        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        activate("quit")
        try await until("the quit") { quitHappened }
        let relaunched = try await relaunch()
        let monitor = try unwrap(relaunched.agents?.monitor, "the relaunched monitor")
        let line = "'claude' '--resume' '\(Self.fakeConversation)'"
        try await until("the resume command", timeout: 15) {
            monitor.resumeDecisions.values.contains(.resumed(commandLine: line))
        }
        let resumed = try unwrap(workspace.projects.flatMap(\.sessions).first {
            monitor.resumeDecisions[$0.id] == .resumed(commandLine: line)
        }, "the resumed pane")
        try await until("the command on its screen", timeout: 10) { [self] in text(resumed).contains("--resume") }
        // Ticks and a refocus later, it was still typed only once.
        workspace.revealSession(id: resumed.id)
        await settle(2.5)
        let typed = text(resumed).components(separatedBy: "--resume").count - 1
        expect(typed == 1, "after the relaunch the pane runs the agent's resume command once (\(typed))")
        expect(monitor.resumeDecisions.values.filter { if case .resumed = $0 { true } else { false } }.count == 1,
               "and in that pane only")
    }

    /// `until`, saying what the badges showed when it times out.
    func untilBadges(_ what: String, _ project: Project, _ condition: @escaping () -> Bool) async throws {
        do {
            try await until(what, condition)
        } catch {
            throw CheckFailure(
                "\(error): panes \(badgeTooltips(in: window.tabs.widget)), sidebar \(badgeTooltips(in: window.sidebar.widget)), "
                    + "tab \(tabIndicator(of: project, tab: 0) ?? "none") attention \(tabNeedsAttention(of: project, tab: 0))"
            )
        }
    }

    /// The tooltips of the visible agent badges under `root`.
    func badgeTooltips(in root: UnsafeMutablePointer<GtkWidget>) -> [String] {
        var found: [String] = []
        func visit(_ widget: UnsafeMutablePointer<GtkWidget>) {
            if gtk_widget_has_css_class(widget, AgentBadge.badgeClass) != 0, gtk_widget_get_visible(widget) != 0,
               let tooltip = gtk_widget_get_tooltip_text(widget) {
                found.append(String(cString: tooltip))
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

    /// The tab's indicator icon, by name, through the tab view the strip
    /// shows — the selected project's.
    func tabIndicator(of project: Project, tab index: Int) -> String? {
        guard workspace.selectedProject === project, let page = tabPage(index),
              let icon = adw_tab_page_get_indicator_icon(page),
              terminal_object_is_a(UnsafeMutableRawPointer(icon), g_themed_icon_get_type()) != 0,
              let names = g_themed_icon_get_names(icon), let first = names[0]
        else { return nil }
        // The name it was made with; GIO adds fallbacks after it.
        return String(cString: first)
    }

    func tabNeedsAttention(of project: Project, tab index: Int) -> Bool {
        guard workspace.selectedProject === project, let page = tabPage(index) else { return false }
        return adw_tab_page_get_needs_attention(page) != 0
    }

    private func tabPage(_ index: Int) -> OpaquePointer? {
        guard let view = adw_tab_bar_get_view(OpaquePointer(window.tabs.tabBar)),
              Int32(index) < adw_tab_view_get_n_pages(view)
        else { return nil }
        return adw_tab_view_get_nth_page(view, Int32(index))
    }
}
