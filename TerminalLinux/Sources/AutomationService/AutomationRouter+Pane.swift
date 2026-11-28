//
//  AutomationRouter+Pane.swift
//  TerminalLinux
//
//  Ported from terminal/KeroAutomationRouter.swift (`splitPane`,
//  `runInPane`, `sendToPane`, `readPane` and the validators) and
//  terminal/Project.swift (`automationSplitTerminal`) at c8401e4.
//

import Foundation
import TerminalCore
import TerminalSurface
import WorkspaceModel

extension AutomationRouter {
    // MARK: - pane.split

    func splitPane(_ request: KeroAutomationRequest, context: CallerContext) -> KeroAutomationResponse {
        guard let target = targetPane(request, context: context) else { return paneNotFound(request) }
        guard target.pane.content.canSplit else {
            return failure(request, "pane_not_splittable", "Diff and comparison panes cannot be split.")
        }
        guard let edgeName = request.params["edge"]?.stringValue, let edge = Self.paneEdge(edgeName) else {
            return failure(request, "invalid_params", "edge must be one of left, right, top, or bottom.")
        }
        let focus = request.params["focus"]?.boolValue ?? false
        let directory = request.params["cwd"]?.stringValue
        if let directory {
            // Absolute only, unlike macOS, which resolves a relative path
            // against the app's own working directory — rarely what the
            // caller meant. The command resolves one against its own first.
            var isDirectory: ObjCBool = false
            guard directory.hasPrefix("/"), directory.utf8.count <= 4_096,
                  FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                return failure(request, "invalid_directory", "The requested working directory does not exist.")
            }
        }

        guard let created = target.project.automationSplitTerminal(
            beside: target.pane.id, toward: edge, directory: directory, focus: focus
        ) else {
            return failure(request, "pane_not_splittable", "The target pane could not be split.")
        }
        if focus { workspace(holding: target.project).revealSession(id: created.session.id) }
        let pane = PaneContext(project: target.project, tab: created.tab, pane: created.pane)
        return success(request, paneSnapshot(pane, context: context))
    }

    // MARK: - pane.run, pane.send

    func runInPane(_ request: KeroAutomationRequest, context: CallerContext) async -> KeroAutomationResponse {
        guard let target = targetPane(request, context: context), let session = target.session else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        // `pane.split` answers before the new pane's shell exists, and the
        // documented sequence is split, then run or start in it.
        await session.waitForAutomationShellLaunch()
        guard !isStopped else { return stopped(request) }
        guard session.isShellAvailableForAutomation else {
            return failure(
                request, "shell_busy", "The target terminal does not have an available foreground shell."
            )
        }
        guard let argv = Self.stringArray(request.params["argv"]),
              !argv.isEmpty, argv.count <= 256, !argv[0].isEmpty,
              // Quoted for the shell, but the line editor reads control
              // characters before any quoting matters.
              argv.allSatisfy({ $0.utf8.count <= 16_384 && ShellText.isSafeToType($0) })
        else {
            return failure(
                request, "invalid_params",
                "argv must contain 1 to 256 control-free arguments with a non-empty executable."
            )
        }
        session.sendCommand(argv.map(ShellText.quoted).joined(separator: " ") + "\r")
        return success(request, paneSnapshot(target, context: context))
    }

    func sendToPane(_ request: KeroAutomationRequest, context: CallerContext) async -> KeroAutomationResponse {
        guard let target = targetPane(request, context: context), let session = target.session else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        // Input to a surface that has not started its shell goes nowhere.
        await session.waitForAutomationShellLaunch()
        guard !isStopped else { return stopped(request) }
        guard let text = request.params["text"]?.stringValue, text.utf8.count <= 262_144 else {
            return failure(request, "invalid_params", "text is required and is limited to 256 KiB.")
        }
        session.sendCommand(text)
        if request.params["enter"]?.boolValue == true { session.sendCommand("\r") }
        return success(request, paneSnapshot(target, context: context))
    }

    // MARK: - pane.read

    /// `require_idle_agent` (what `terminal +agent read` sends) refuses a
    /// short read of a full-screen agent that is still at work, as macOS
    /// does: its transcript is on an alternate screen with no scrollback,
    /// and only a settled agent's is worth reading. macOS then pages back
    /// through that screen with wheel events; the Linux surface cannot send
    /// them yet, so a settled agent's read is its screen and scrollback.
    ///
    /// Paced (`AutomationReadPacer`): a read waits for its turn, without
    /// holding the main loop, and one that would wait too long is answered
    /// `busy`. The app may have begun quitting while it waited; a pane that
    /// closed meanwhile has no surface and reads as empty.
    func readPane(_ request: KeroAutomationRequest, context: CallerContext) async -> KeroAutomationResponse {
        guard await readPacer.begin() else {
            return failure(request, "busy", "Terminal is answering other reads; try again.")
        }
        let started = ContinuousClock.now
        defer { readPacer.end(cost: ContinuousClock.now - started) }
        guard !isStopped else { return stopped(request) }
        guard let target = targetPane(request, context: context), let session = target.session else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        let lines = min(max(request.params["lines"]?.intValue ?? 80, 1), 500)
        let columns = min(max(request.params["columns"]?.intValue ?? 400, 1), 2_000)
        let text = session.automationReadText(maxLines: lines, maxColumns: columns)
        if request.params["require_idle_agent"]?.boolValue == true, let agents,
           let status = agents.status(for: session.id), status.phase != .idle, status.phase != .done,
           agents.isAgentRunning(session, kind: status.kind), session.surface?.hasPrimaryScrollback != true,
           text.split(separator: "\n", omittingEmptySubsequences: false).count < lines {
            return failure(
                request, "agent_not_idle",
                "Alternate-screen transcript history is available only after the agent settles. Wait for idle or done, then read again."
            )
        }
        let bounded = KeroAutomationSocketServer.newestLines(
            of: text, fittingIn: KeroAutomationSocketServer.maximumReadBytes
        )
        return success(request, .object([
            "pane": paneSnapshot(target, context: context),
            "text": .string(bounded.text),
            "truncated": .bool(bounded.truncated),
            "lines": .number(Double(lines)),
            "columns": .number(Double(columns)),
        ]))
    }

    // MARK: - app.openProject, theme.list

    /// A project for the `terminal` command — macOS `openProject`, which
    /// arrives there as a signed notification. Two shapes:
    /// - `arguments`, `directory`, `path`: one project whose terminal runs
    ///   the argv (the login shell when empty) in the caller's directory with
    ///   the caller's `PATH` — `Workspace.newProject(cliLaunch:)`;
    /// - `directories`: one named, pinned project per directory, as
    ///   `terminal-linux DIR` opens them. New on Linux; the command sends it
    ///   only for arguments that could never have run as a command.
    ///
    /// The limits are macOS's: at most 256 arguments of 16 KiB each.
    func openProject(_ request: KeroAutomationRequest) -> KeroAutomationResponse {
        let projects: [Project]
        if let value = request.params["directories"] {
            guard let directories = Self.stringArray(value), !directories.isEmpty, directories.count <= 64,
                  directories.allSatisfy({ $0.hasPrefix("/") && $0.utf8.count <= 4_096 && !$0.contains("\0") })
            else {
                return failure(request, "invalid_params", "directories must hold 1 to 64 absolute paths.")
            }
            let existing = Workspace.directories(fromArguments: directories, currentDirectory: "/")
            guard existing.count == directories.count else {
                return failure(request, "invalid_directory", "The requested working directory does not exist.")
            }
            projects = workspace.openDirectories(existing)
        } else {
            guard let arguments = Self.stringArray(request.params["arguments"] ?? .array([])),
                  arguments.count <= 256,
                  arguments.allSatisfy({ $0.utf8.count <= 16_384 && !$0.contains("\0") }),
                  let directory = request.params["directory"]?.stringValue,
                  directory.hasPrefix("/"), directory.utf8.count <= 4_096, !directory.contains("\0")
            else {
                return failure(
                    request, "invalid_params",
                    "openProject needs an absolute directory and at most 256 arguments of 16 KiB each."
                )
            }
            // Checked as the `directories` form checks: a shell asked to
            // start somewhere that is not there starts in home instead,
            // while the launch would still record the missing path. macOS
            // does not check; a deleted working directory is refused here.
            guard !Workspace.directories(fromArguments: [directory], currentDirectory: "/").isEmpty else {
                return failure(request, "invalid_directory", "The requested working directory does not exist.")
            }
            let path = request.params["path"]?.stringValue.flatMap { $0.utf8.count <= 65_536 ? $0 : nil }
            projects = [workspace.newProject(
                cliLaunch: CLIProjectLaunch(arguments: arguments, directory: directory, path: path)
            )]
        }
        presentWindow?()
        return success(request, .object([
            "projects": .array(projects.map { project in
                .object([
                    "project_id": .string(project.id.uuidString),
                    "project_name": Self.bounded(project.name),
                    "terminal_id": project.sessions.first.map { .string($0.id.uuidString) } ?? .null,
                ])
            }),
        ]))
    }

    func listThemes(_ request: KeroAutomationRequest) -> KeroAutomationResponse {
        guard let themeCatalog else {
            return failure(request, "not_available", "This Terminal build does not list its themes yet.")
        }
        return success(request, themeCatalog().jsonValue)
    }

    // MARK: - Validation

    static func paneEdge(_ value: String) -> PaneDropEdge? {
        switch value {
        case "left": .left
        case "right": .right
        case "top", "up": .top
        case "bottom", "down": .bottom
        default: nil
        }
    }

    static func stringArray(_ value: KeroJSONValue?) -> [String]? {
        guard let values = value?.arrayValue else { return nil }
        let strings = values.compactMap(\.stringValue)
        return strings.count == values.count ? strings : nil
    }
}

/// The theme catalog `terminal +themes --list` reads — the shape macOS
/// writes to its `themes.json`, so the command decodes it the same way.
public nonisolated struct AutomationThemeCatalog: Equatable, Sendable {
    public struct Theme: Equatable, Sendable {
        public var name: String
        public var isDark: Bool
        /// The swatch's colours: the catalog's hex, `rrggbb` as macOS writes
        /// it, or empty where they are not known.
        public var background: String
        public var foreground: String

        public init(name: String, isDark: Bool, background: String = "", foreground: String = "") {
            self.name = name
            self.isDark = isDark
            self.background = background
            self.foreground = foreground
        }
    }

    public var isDark: Bool
    public var selectedDark: String
    public var selectedLight: String
    public var themes: [Theme]

    /// The settings' catalog: every theme name Settings offers, dark first.
    public init(
        isDark: Bool, selectedDark: String, selectedLight: String,
        themes: [Theme] = ThemeNames.dark.map { Theme(name: $0, isDark: true) }
            + ThemeNames.light.map { Theme(name: $0, isDark: false) }
    ) {
        self.isDark = isDark
        self.selectedDark = selectedDark
        self.selectedLight = selectedLight
        self.themes = themes
    }

    var jsonValue: KeroJSONValue {
        .object([
            "version": .number(1),
            "appearance": .string(isDark ? "dark" : "light"),
            "selectedDark": .string(selectedDark),
            "selectedLight": .string(selectedLight),
            "themes": .array(themes.map {
                .object([
                    "name": .string($0.name),
                    "appearance": .string($0.isDark ? "dark" : "light"),
                    "background": .string($0.background),
                    "foreground": .string($0.foreground),
                ])
            }),
        ])
    }
}
