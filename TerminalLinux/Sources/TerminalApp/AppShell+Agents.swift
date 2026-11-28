//
//  AppShell+Agents.swift
//  TerminalLinux
//
//  The agent wiring of terminal/TerminalManager.swift (the attention
//  command, the roster, `automationIsSessionFocused`), terminal/AppSettings.swift
//  (`setAIEnabled`, `reconcileAIEnabled`) and the views' use of
//  terminal/AgentAutomation.swift at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import AgentModel
import CGtk
import Foundation
import ShellInterfaces
import ShellSettings
import TerminalCore
import TerminalResources
import WorkspaceModel

/// Where the agent feature reads and writes outside the app: the home the
/// agents' own folders are under (`~/.claude`, `~/.codex`, …), the variables
/// that move them, the app's integration files and skill, and Terminal's
/// own folder for Codex's marketplace. An effect on the user's files, so it
/// travels with `AppEffects`: the shell check points it at its own
/// temporary home.
package struct AgentLocations {
    var home: URL
    var variables: [String: String]
    var integrationsDirectory: URL?
    var skillDirectory: URL?
    /// `<data home>/terminal/codex-marketplace` when nil — macOS keeps it
    /// in Application Support.
    var codexMarketplace: URL?
    /// Whether SSH panes may be probed for a remote agent at all (on top of
    /// "Show agents in SSH panes"). The probe runs a helper on the far end
    /// that tidies, and can install hooks into, that host's home; the shell
    /// check turns it off, since its ssh panes reach a loopback server
    /// whose home is the user's own.
    var probesRemoteHosts = true

    /// The memberwise initializer, which is otherwise internal: how a check
    /// in another module points the agents at a home of its own.
    package init(
        home: URL, variables: [String: String], integrationsDirectory: URL?, skillDirectory: URL?,
        codexMarketplace: URL? = nil, probesRemoteHosts: Bool = true
    ) {
        self.home = home
        self.variables = variables
        self.integrationsDirectory = integrationsDirectory
        self.skillDirectory = skillDirectory
        self.codexMarketplace = codexMarketplace
        self.probesRemoteHosts = probesRemoteHosts
    }

    /// The user's own home and environment, and the resources the app was
    /// installed or built with (`AppResources`).
    package static var user: AgentLocations {
        AgentLocations(
            home: AppPaths.homeURL(),
            variables: ProcessInfo.processInfo.environment,
            integrationsDirectory: AppResources.agentIntegrationsDirectory,
            skillDirectory: AppResources.skillFile?.deletingLastPathComponent()
        )
    }
}

/// The agent feature joined to the shell: the monitor and the installers
/// from `AgentModel`, and what the pieces that show agents read — each
/// window's `AgentStatusSource` — and the commands and settings that drive
/// them.
///
/// One monitor for every window, as macOS keeps one
/// (`AgentAutomationMonitor.shared`): it watches every window's workspace,
/// and the pane the user is looking at is the front window's focused one —
/// so conversation claims and the launch's resume pass span the windows.
///
/// - Badges and the Agents section read their window's `agentStatus`,
///   filled in here from the monitor, which tells it of every change: badges
///   by session, and a roster of that window's agents, as macOS's is per
///   window.
/// - Ctrl+Shift+A (`next-agent-attention`) reveals the next blocked agent,
///   then the next unseen completion, across every window in window order —
///   raising the window it is in; enabled only while one needs attention,
///   so otherwise the key reaches the terminal. macOS cycles within the key
///   window; one jump that reaches every window is what a user of several
///   windows needs.
/// - A notification when an agent in a pane the user is not looking at
///   blocks or finishes goes through its own window's `workspace.alerts`,
///   so it posts by the same effects as a bell's, and clicking it reveals
///   the pane in that window.
/// - `terminal +agent …` reaches the monitor through the automation router.
/// - "Resume agent sessions after relaunch" and "Show agents in SSH panes"
///   are read by the monitor as it decides; "Let coding agents coordinate
///   panes" runs the installers, from the settings window.
///
/// Ownership: the shell owns this; it owns the monitor and the installers.
/// Every closure handed out holds the shell and these weakly. Threading:
/// main actor.
package final class AppAgents {
    package let monitor: AgentMonitor
    let integrations: AgentIntegrations
    private var subscriptions: [AnyCancellable] = []
    private var actionsRefreshPending = false

    /// Each window's source, for the change it is told of.
    private var sources: [WeakSource] = []

    /// - Parameter workspace: the first window's, which the monitor is
    ///   made with; it watches every window's (`AppShell.windows`).
    init(shell: AppShell, workspace: Workspace, locations: AgentLocations) {
        let settings = shell.settings
        monitor = AgentMonitor(
            workspace: workspace,
            environment: .live(homeURL: locations.home, variables: locations.variables)
        )
        integrations = AgentIntegrations(locations: AgentIntegrations.Locations(
            homeURL: locations.home, variables: locations.variables,
            integrationsDirectory: locations.integrationsDirectory, skillDirectory: locations.skillDirectory,
            codexMarketplace: locations.codexMarketplace ?? shell.paths.dataHome
                .appendingPathComponent(AppPaths.directoryName, isDirectory: true)
                .appendingPathComponent("codex-marketplace", isDirectory: true)
        ))

        // Asked as each decision is made, of the one window registry:
        // the monitor keeps no window of its own.
        monitor.workspaces = { [weak shell] in shell?.registry.open.map(\.workspace) ?? [] }
        monitor.activeWorkspace = { [weak shell] in shell?.frontWindow?.workspace }
        // A completion in the focused pane of a window that is not the
        // active one is still unseen, as on macOS.
        monitor.isWindowActive = { [weak shell] in
            guard let shell, !shell.isQuitting, let front = shell.frontWindow else { return false }
            return gtk_window_is_active(front.window.window) != 0
        }
        monitor.resumesAgents = { [weak settings] in settings?.resumeAgentsOnRestore ?? false }
        let probes = locations.probesRemoteHosts
        monitor.discoversRemoteAgents = { [weak settings] in probes && settings?.remoteAgentDiscovery ?? false }
        // The pane, its tab and project, the keyboard in its terminal, and
        // its window to the front.
        monitor.reveal = { [weak shell] id in shell?.reveal(sessionID: id) }
        // Through the alerts of the window the agent is in.
        monitor.notify = { [weak shell] id, message in
            let workspace = shell?.window(holding: id)?.workspace ?? shell?.frontWindow?.workspace
            workspace?.alerts.send(.notification(sessionID: id, title: "", body: message))
        }
        shell.automation?.agents = monitor

        subscriptions.append(monitor.objectWillChange.sink { [weak self, weak shell] _ in
            self?.sources.forEach { $0.source?.changed() }
            // Whether Ctrl+Shift+A acts changes with the agents, not the
            // workspace: after the change, once per burst.
            guard let self, !self.actionsRefreshPending else { return }
            self.actionsRefreshPending = true
            DispatchQueue.main.async { [weak self, weak shell] in
                self?.actionsRefreshPending = false
                guard let shell, !shell.isQuitting else { return }
                shell.actions?.refresh()
            }
        })

        let integrations = integrations
        SettingsWindow.agentIntegrations = AgentIntegrationsControl(
            setEnabled: { [weak integrations, weak settings] enabled in
                guard let integrations, let settings else { return nil }
                do {
                    try integrations.setEnabled(enabled)
                    settings.recordAIEnabled(enabled)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            problem: { [weak integrations] in integrations?.codexProblem }
        )
        subscriptions.append(integrations.$codexProblem.dropFirst().sink { _ in
            // After the change: `@Published` sends before it stores.
            DispatchQueue.main.async { SettingsWindow.agentIntegrationsChanged() }
        })
        // Repairs the links of a user who has the setting on, and finishes a
        // Codex removal that failed when it was turned off. Nothing for
        // anyone else.
        integrations.reconcile(enabled: settings.aiEnabled)
        monitor.start()
    }

    /// A window opened: its Ctrl+Shift+A, and its views' source.
    func attach(_ window: AppWindow) {
        window.workspace.setHook(
            { [weak monitor] _ in monitor?.focusNextAttention() },
            isEnabled: { [weak monitor] _ in monitor?.hasAttention ?? false },
            for: .nextAgentNeedingAttention
        )
        Self.connect(window.agentStatus, to: monitor, within: window.workspace)
        sources.removeAll { $0.source == nil }
        sources.append(WeakSource(window.agentStatus))
    }

    /// At quit, before the terminals end.
    func stop() {
        monitor.stop()
        subscriptions.removeAll()
    }

    /// Fills a views' source in from `monitor`: every agent's, or with
    /// `workspace` that window's roster alone. Weak: the source must keep
    /// neither the monitor nor the workspace alive, and a shell rebuilt by
    /// the check replaces these.
    static func connect(_ source: AgentStatusSource, to monitor: AgentMonitor, within workspace: Workspace? = nil) {
        source.badge = { [weak monitor] id in badge(monitor?.rollup(forSession: id)) }
        source.rollup = { [weak monitor] ids in badge(monitor?.rollup(forSessions: ids)) }
        source.roster = { [weak monitor, weak workspace] in
            guard let monitor else { return [] }
            let entries = monitor.roster
            guard let workspace else { return entries.compactMap(rosterItem) }
            return entries.filter { entry in workspace.projects.contains { $0 === entry.project } }.compactMap(rosterItem)
        }
        source.reveal = { [weak monitor] id in
            guard let monitor, let entry = monitor.roster.first(where: { $0.id == id }) else { return }
            monitor.focusAgent(entry.session)
        }
        source.rename = { [weak monitor] id, label in monitor?.rename(sessionID: id, to: label) }
        source.changed()
    }

    /// The monitor's phase as it is: the badge draws TerminalCore's phase
    /// itself, so there is no conversion that could fail.
    static func badge(_ rollup: AgentRollup?) -> AgentBadgeState? {
        rollup.map { AgentBadgeState(phase: $0.phase, count: $0.count) }
    }

    /// An agent's row; nil only for a terminal with no agent state at all.
    static func rosterItem(_ entry: AgentMonitor.RosterEntry) -> AgentRosterItem? {
        guard let status = entry.state.status else { return nil }
        // The row's words as shown, never raw: the user, the agent's hooks
        // and the program in the pane pick them. The rename field keeps the
        // real name (`editableName`).
        return AgentRosterItem(
            sessionID: entry.id, name: ShownTitle.prose(entry.state.displayName), stateLabel: entry.state.rosterLabel,
            stateHelp: entry.state.integrationHelp, phase: status.phase, projectName: entry.project.shownName,
            tabTitle: entry.tab.shownTitle ?? entry.session.shownTitle,
            subagents: entry.state.subagentGroups.map { AgentRosterItem.Subagent(type: $0.type, count: $0.count) },
            hasCustomLabel: entry.state.customLabel != nil,
            editableName: KeroAgentRoster.displayName(
                customLabel: entry.state.customLabel, alias: status.alias, kindName: status.kind.displayName
            )
        )
    }
}

private final class WeakSource {
    weak var source: AgentStatusSource?

    init(_ source: AgentStatusSource) {
        self.source = source
    }
}
