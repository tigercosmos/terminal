//
//  AutomationRouter+Debug.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import WorkspaceModel

extension AutomationRouter {
    /// `debug.state`: the whole workspace as JSON, for end-to-end checks to
    /// assert on — the Linux counterpart of macOS's debug-only
    /// `automation.queryState`, and reachable only with the driver secret of
    /// an armed debug build, since it crosses every project.
    ///
    /// With more than one window it is the front window's, as macOS's
    /// describes its key window, and says which window that is:
    ///
    ///     { "pid", "window_index", "window_count",
    ///       "selected_project_id", "focused": {project_id, tab_id, pane_id, terminal_id} | null,
    ///       "left_sidebar_visible", "right_panel_visible", "right_panel",
    ///       "projects": [{ "id", "name", "custom_name", "custom_directory", "selected", "selected_tab_id",
    ///                      "tabs": [{ "id", "title", "custom_name", "selected", "zoomed", "focused_pane_id",
    ///                                 "layout": <tree>, "panes": [<pane>] }] }] }
    ///
    /// A layout tree is `{"pane": "<pane id>"}` or `{"split": {"id", "axis",
    /// "fraction", "first", "second"}}`. Titles, directories and commands are
    /// whatever the shells reported — data, encoded as JSON strings, each
    /// bounded as the pane methods bound theirs (`bounded`).
    func debugState() -> KeroJSONValue {
        let focused: KeroJSONValue = workspace.selectedProject.flatMap { project in
            project.selectedTab.flatMap { tab in
                tab.focusedPane.map { pane in
                    var object: [String: KeroJSONValue] = [
                        "project_id": .string(project.id.uuidString),
                        "tab_id": .string(tab.id.uuidString),
                        "pane_id": .string(pane.id.uuidString),
                        "terminal_id": .null,
                    ]
                    if case .session(let session) = pane.content {
                        object["terminal_id"] = .string(session.id.uuidString)
                    }
                    return KeroJSONValue.object(object)
                }
            }
        } ?? .null
        return .object([
            "pid": .number(Double(ProcessInfo.processInfo.processIdentifier)),
            "window_index": .number(Double(workspaces().firstIndex { $0 === workspace } ?? 0)),
            "window_count": .number(Double(workspaces().count)),
            "selected_project_id": workspace.selectedProjectID.map { .string($0.uuidString) } ?? .null,
            "focused": focused,
            "left_sidebar_visible": .bool(workspace.isLeftSidebarVisible),
            "right_panel_visible": .bool(workspace.isRightPanelVisible),
            "right_panel": .string(String(describing: workspace.rightPanel)),
            "projects": .array(workspace.projects.map(projectState)),
        ])
    }

    private func projectState(_ project: Project) -> KeroJSONValue {
        .object([
            "id": .string(project.id.uuidString),
            "name": Self.bounded(project.name),
            "custom_name": project.customName.map { Self.bounded($0) } ?? .null,
            "custom_directory": project.customDirectory.map { Self.bounded($0, maxBytes: Self.maximumPathBytes) } ?? .null,
            "selected": .bool(workspace.selectedProjectID == project.id),
            "selected_tab_id": project.selectedTabID.map { .string($0.uuidString) } ?? .null,
            "tabs": .array(project.tabs.map { tabState($0, in: project) }),
        ])
    }

    private func tabState(_ tab: PaneTab, in project: Project) -> KeroJSONValue {
        .object([
            "id": .string(tab.id.uuidString),
            "title": tab.displayTitle.map { Self.bounded($0) } ?? .null,
            "custom_name": tab.customName.map { Self.bounded($0) } ?? .null,
            "selected": .bool(project.selectedTabID == tab.id),
            "zoomed": .bool(tab.isZoomed),
            "focused_pane_id": .string(tab.focusedPaneID.uuidString),
            "layout": Self.layoutState(tab.layout),
            "panes": .array(tab.allPanes.map(paneState)),
        ])
    }

    static func layoutState(_ node: PaneNode) -> KeroJSONValue {
        switch node {
        case .pane(let pane):
            return .object(["pane": .string(pane.id.uuidString)])
        case .split(let split):
            return .object(["split": .object([
                "id": .string(split.id.uuidString),
                "axis": .string(split.axis.rawValue),
                "fraction": .number(Double(split.fraction)),
                "first": layoutState(split.first),
                "second": layoutState(split.second),
            ])])
        }
    }

    private func paneState(_ pane: Pane) -> KeroJSONValue {
        var object: [String: KeroJSONValue] = [
            "pane_id": .string(pane.id.uuidString),
            "content": .string(Self.contentKind(pane.content)),
            "title": Self.bounded(pane.content.title),
            "has_surface": .bool(pane.content.surface != nil),
        ]
        switch pane.content {
        case .session(let session):
            object["terminal"] = Self.sessionState(session)
        case .file(let file):
            object["file"] = .object([
                "path": Self.bounded(file.path, maxBytes: Self.maximumPathBytes),
                "remote_host": file.remoteHost.map { Self.bounded($0) } ?? .null,
                "dirty": .bool(file.isDirty),
            ])
        case .browser(let browser):
            object["browser"] = .object([
                "url": Self.bounded(browser.urlString, maxBytes: Self.maximumPathBytes),
                "loading": .bool(browser.isLoading),
            ])
        case .diff(let compare), .compare(let compare):
            object["compare"] = .object([
                "repository": Self.bounded(compare.repositoryPath, maxBytes: Self.maximumPathBytes),
                "path": Self.bounded(compare.path, maxBytes: Self.maximumPathBytes),
                "dirty": .bool(compare.isDirty),
            ])
        }
        return .object(object)
    }

    private static func sessionState(_ session: TerminalSession) -> KeroJSONValue {
        let phase = switch session.commandLifecycle.phase {
        case .idle: "idle"
        case .prompt: "prompt"
        case .input: "input"
        case .executing: "executing"
        }
        // A key at a time: Swift 6.2 cannot type-check this as one literal
        // in reasonable time.
        func path(_ text: String?) -> KeroJSONValue {
            text.map { bounded($0, maxBytes: maximumPathBytes) } ?? .null
        }
        func number<Value: BinaryInteger>(_ value: Value?) -> KeroJSONValue {
            value.map { .number(Double($0)) } ?? .null
        }
        let command: KeroJSONValue = session.launch.commandArguments.map {
            .array($0.prefix(256).map { bounded($0, maxBytes: maximumPathBytes) })
        } ?? .null
        var state: [String: KeroJSONValue] = [:]
        state["id"] = .string(session.id.uuidString)
        state["title"] = bounded(session.title)
        state["cwd"] = bounded(session.currentDirectoryPath, maxBytes: maximumPathBytes)
        state["reported_directory"] = path(session.workingDirectory)
        state["remote_host"] = session.remoteHost.map { bounded($0) } ?? .null
        state["pid"] = number(session.shellPID)
        state["foreground_pid"] = number(session.surface?.foregroundPID)
        state["shell_available"] = .bool(session.isShellAvailableForAutomation)
        state["exited"] = .bool(session.hasExited)
        state["launch_failure"] = path(session.launchFailure)
        state["command_phase"] = .string(phase)
        state["last_exit_code"] = number(session.commandLifecycle.lastExitCode)
        state["launch"] = .object(["directory": path(session.launch.workingDirectory), "command": command])
        return .object(state)
    }
}
