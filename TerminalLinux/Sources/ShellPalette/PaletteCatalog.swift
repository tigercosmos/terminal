//
//  PaletteCatalog.swift
//  TerminalLinux
//
//  `paletteCommands(manager:openSettings:)`, `sessionCommands` and
//  `sessionDirectory` of terminal/CommandPaletteView.swift at c8401e4.
//

import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

/// What the palette lists before ranking: the commands and the sessions,
/// read from the workspace each time the palette filters.
enum PaletteCatalog {
    /// The commands the palette offers, in the macOS palette's order. Each
    /// is the command table's entry — its title, its key, its enabled state —
    /// so the palette can never disagree with the menu or the shortcut.
    ///
    /// Left out, as on macOS: Copy and Paste, the find bars' keys, the
    /// editor's find keys, the numbered tab and project keys (the projects
    /// appear by name instead), the tab switcher, Quit, and the palette
    /// itself. Find… and Next Agent Needing Attention are Linux additions,
    /// placed beside their neighbours in the menus.
    static let commandOrder: [CommandID] = [
        .newSession, .newBrowserTab, .newBrowserPane, .clearTerminal, .find,
        .splitRight, .splitLeft, .splitDown, .splitUp,
        .focusPane(.left), .focusPane(.right), .focusPane(.up), .focusPane(.down),
        .focusPreviousPane, .focusNextPane, .togglePaneZoom, .equalizePanes,
        .resizePane(.up), .resizePane(.down), .resizePane(.left), .resizePane(.right),
        .newProject, .closePane, .save,
        .toggleLeftSidebar, .toggleRightSidebar, .toggleFilesPanel, .toggleGitPanel, .toggleComparePanel,
        .toggleInfoPanel, .toggleFPSCounter,
        .nextTab, .previousTab, .nextProject, .previousProject, .nextAgentNeedingAttention,
        .zoomIn, .zoomOut, .zoomReset,
    ]

    /// The panel each panel command shows.
    private static let panels: [CommandID: RightPanel] = [
        .toggleFilesPanel: .files, .toggleGitPanel: .git, .toggleComparePanel: .compare, .toggleInfoPanel: .info,
    ]

    /// Whether this build has the command's feature at all. A command
    /// without one is omitted rather than greyed out: it would be disabled
    /// forever, which says nothing about the state the user is in. That is
    /// a hook nobody installed, or a panel the app does not have.
    static func isOffered(_ command: Command, in workspace: Workspace) -> Bool {
        if case .hook = command.action, !workspace.hasHook(for: command.id) { return false }
        if let panel = panels[command.id], !workspace.availablePanels.contains(panel) { return false }
        if command.id == .toggleRightSidebar, workspace.availablePanels.isEmpty { return false }
        return true
    }

    /// The command rows, then Close Project, Switch to Project for every
    /// other project, and Settings…, as macOS ends its list. A command that
    /// cannot run now is listed disabled (greyed out, not selectable).
    static func commands(for workspace: Workspace) -> [PaletteEntry] {
        var entries: [PaletteEntry] = commandOrder.compactMap { id in
            guard let command = Command.named(id), isOffered(command, in: workspace) else { return nil }
            return entry(for: command, in: workspace)
        }

        if let project = workspace.selectedProject {
            entries.append(PaletteEntry(
                id: "close-project", section: .command, title: PaletteText.closeProject(project.shownName),
                iconName: "window-close-symbolic"
            ) { [weak workspace, weak project] in
                guard let workspace, let project else { return }
                workspace.close(project)
            })
        }
        for (index, project) in workspace.projects.enumerated() where project.id != workspace.selectedProjectID {
            // The key the numbered command has, for the first nine, as macOS
            // shows ⌘1–⌘9 here.
            let shortcut = index < 9
                ? Command.named(.selectProject(index + 1))?.accelerators.first.flatMap(ActionTable.label(forAccel:))
                : nil
            entries.append(PaletteEntry(
                id: "switch-project-\(project.id)", section: .command, title: PaletteText.switchToProject(project.shownName),
                shortcut: shortcut, iconName: "folder-symbolic"
            ) { [weak workspace, weak project] in
                // By identity, not index: the list may have changed since.
                guard let workspace, let project else { return }
                workspace.select(projectID: project.id)
            })
        }
        if let settings = Command.named(.settings), isOffered(settings, in: workspace) {
            entries.append(entry(for: settings, in: workspace))
        }
        return entries
    }

    private static func entry(for command: Command, in workspace: Workspace) -> PaletteEntry {
        // The one title that follows state, as macOS's entry does.
        let title = command.id == .toggleFPSCounter && workspace.isFPSCounterVisible
            ? PaletteText.hideFPSCounter : PaletteText.title(of: command)
        return PaletteEntry(
            id: command.name, section: .command, title: title,
            shortcut: command.accelerators.first.flatMap(ActionTable.label(forAccel:)),
            iconName: iconName(for: command.id), isEnabled: command.isEnabled(in: workspace)
        ) { [weak workspace] in
            guard let workspace else { return }
            command.run(in: workspace)
        }
    }

    /// Every terminal in every project, as a jump to it. The directory is
    /// the subtitle, and the project's name joins the searchable text, so
    /// typing a repository or folder name finds its sessions.
    static func sessions(for workspace: Workspace, home: String = AppPaths.home()) -> [PaletteEntry] {
        workspace.projects.flatMap { project in
            project.sessions.map { session in
                let directory = displayDirectory(session.workingDirectory, home: home)
                // Matched against the real words, a program's title among
                // them — no more of each than a label reads, so a title of
                // megabytes is not scored at every key — but shown as every
                // label shows that title.
                let search = [ShownTitle.bounded(session.title), ShownTitle.bounded(project.name), directory]
                    .compactMap { $0 }.joined(separator: " ")
                let sessionID = session.id
                return PaletteEntry(
                    id: "session-\(sessionID)", section: .session, title: session.shownTitle, subtitle: directory,
                    iconName: "utilities-terminal-symbolic", searchText: search
                ) { [weak workspace] in
                    workspace?.revealSession(id: sessionID)
                }
            }
        }
    }

    /// The session's directory with the home directory abbreviated to `~`,
    /// or nil before the shell has reported one.
    static func displayDirectory(_ directory: String?, home: String) -> String? {
        guard let directory else { return nil }
        let path = URL(string: directory).flatMap { $0.isFileURL ? $0.path : nil } ?? directory
        guard !path.isEmpty else { return nil }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + String(path.dropFirst(home.count)) }
        return path
    }

    /// A symbolic icon from the Adwaita set for each command, in place of
    /// the SF Symbols macOS shows.
    static func iconName(for id: CommandID) -> String {
        switch id {
        case .newSession: "tab-new-symbolic"
        case .newBrowserTab, .newBrowserPane: "web-browser-symbolic"
        case .clearTerminal: "edit-clear-all-symbolic"
        case .find: "edit-find-symbolic"
        case .splitRight, .splitLeft, .splitDown, .splitUp, .equalizePanes: "view-dual-symbolic"
        case .focusPane(.left), .focusPreviousPane, .resizePane(.left), .previousTab: "go-previous-symbolic"
        case .focusPane(.right), .focusNextPane, .resizePane(.right), .nextTab: "go-next-symbolic"
        case .focusPane(.up), .resizePane(.up): "go-up-symbolic"
        case .focusPane(.down), .resizePane(.down): "go-down-symbolic"
        case .togglePaneZoom: "view-fullscreen-symbolic"
        case .newProject: "folder-new-symbolic"
        case .closePane: "window-close-symbolic"
        case .save: "document-save-symbolic"
        case .toggleLeftSidebar: "sidebar-show-symbolic"
        case .toggleRightSidebar: "sidebar-show-right-symbolic"
        case .toggleFilesPanel: "folder-symbolic"
        case .toggleGitPanel: "emblem-shared-symbolic"
        case .toggleComparePanel: "object-flip-horizontal-symbolic"
        case .toggleInfoPanel: "dialog-information-symbolic"
        case .toggleFPSCounter: "power-profile-performance-symbolic"
        case .nextProject: "go-bottom-symbolic"
        case .previousProject: "go-top-symbolic"
        case .nextAgentNeedingAttention: "emblem-important-symbolic"
        case .zoomIn: "zoom-in-symbolic"
        case .zoomOut: "zoom-out-symbolic"
        case .zoomReset: "zoom-original-symbolic"
        case .settings: "emblem-system-symbolic"
        default: "system-run-symbolic"
        }
    }
}
