//
//  TerminalSurfaceFactory.swift
//  TerminalLinux
//

import AlacrittyHost
import CTerminalAlacritty
import CGtk
import Foundation
import GtkInterop
import PaneGlyphs
import ShellInterfaces
import TerminalCore
import TerminalPane
import WorkspaceModel

/// Makes the workspace's terminals (`TerminalSurface`) and keeps what they
/// share: the appearance, following the system's light and dark as
/// libadwaita does, and the link effects. Also the Find, find-bar, Copy and
/// Paste commands' hooks, which act on the focused terminal.
///
/// Ownership: the app owns the factory and assigns it to
/// `Workspace.surfaceFactory`, which holds it weakly. The factory holds its
/// live surfaces weakly — the sessions own them — to reach each one when the
/// appearance changes.
///
/// Threading: main actor.
public final class TerminalSurfaceFactory: PaneSurfaceFactory {
    /// Applied to every live terminal on change, and to every new one.
    public var appearance: TerminalAppearance {
        didSet { applyAppearance() }
    }

    /// Where links leave the app. Read when a surface is made; a check sets
    /// recorders before making any.
    public var effects: TerminalSurfaceEffects

    /// Whether a restored session's scrollback is replayed above its new
    /// shell: `AppSettings.restoreTerminalHistory`, which the settings piece
    /// keeps here. Read as each terminal is made.
    public var replaysHistory = false

    /// The CLI service's variables for each session about to start: on
    /// macOS `TerminalCLIService.terminalEnvironment(for:)`. The app sets it
    /// when it starts its automation service; empty without one, as in
    /// tests.
    public var cliEnvironment: @MainActor (TerminalSession) -> [String: String] = { _ in [:] }

    /// Opens a file the terminal's context menu offers — a path printed in
    /// the terminal, opened with the link modifier held — in a tab of its own
    /// ("New File Tab") or beside that terminal ("New File Pane", `toSide`),
    /// as macOS's `openFile` and `openFileToSide`. `file` is on the machine
    /// the menu found the path on as it opened — this one, or the host the
    /// terminal was ssh'd into then — never decided again as it is chosen.
    /// `session` is the terminal the menu was opened on. Nil, the default,
    /// leaves those items out of the menu: there is no editor to open them
    /// in. Read when a surface is made.
    public var openFile: TerminalSurface.OpenFile?

    /// Replaces the launch options built from the two above, when set: a
    /// check names its own shell and private directory through it.
    public var launchOptions: (@MainActor (TerminalSession) -> TerminalLaunchOptions)?

    /// Replaces the launch outright when set: a check runs a quiet shell
    /// through it. Nil, the pane runs the session's own launch plan
    /// (`TerminalSession.prepareLaunch`): its directory, command, `PATH`,
    /// `TERMINAL_SESSION_ID`, PID file and history replay.
    public var makeLaunch: (@MainActor (TerminalSession) -> TerminalPaneLaunch)?

    /// Starts the shell of a terminal that is not on screen — a restored
    /// session in a tab not shown — which the pane on its own starts only on
    /// its first layout. Called once, shortly after the surface is made, for
    /// a terminal whose drawing area is not mapped by then. Nil leaves such a
    /// terminal to start when first shown.
    ///
    /// Nil until `TerminalPane` can start without an allocation; see
    /// `TerminalPane.startShell(grid:)` in the sessions report. The app then
    /// sets `{ $0.startShell() }`.
    public var startUnshown: (@MainActor (TerminalPane) -> Void)?

    /// Whether the system — or the app's own theme setting, which libadwaita
    /// folds into the same answer — wants dark.
    public private(set) var isDark: Bool

    private var surfaces: [WeakSurface] = []
    private var styleManager: OpaquePointer?

    public init(appearance: TerminalAppearance = TerminalAppearance(), effects: TerminalSurfaceEffects = .desktop) {
        self.appearance = appearance
        self.effects = effects
        let styleManager = adw_style_manager_get_default()
        self.styleManager = styleManager
        isDark = styleManager.map { adw_style_manager_get_dark($0) != 0 } ?? true
        if let styleManager {
            // Never disconnected: the style manager and the factory both
            // live as long as the app, and the handler holds the factory
            // weakly.
            GObjectSignal.onNotify(UnsafeMutableRawPointer(styleManager), property: "dark") { [weak self] in
                guard let self else { return }
                isDark = adw_style_manager_get_dark(styleManager) != 0
                applyAppearance()
            }
        }
    }

    /// Every terminal made here that has not closed yet.
    public var liveSurfaces: [TerminalSurface] {
        surfaces.compactMap(\.surface)
    }

    /// What the pane runs for `session`.
    func launch(for session: TerminalSession) -> TerminalPaneLaunch {
        if let makeLaunch { return makeLaunch(session) }
        let options = launchOptions?(session) ?? TerminalLaunchOptions(
            replaysHistory: replaysHistory, cliEnvironment: cliEnvironment(session),
            restoredBannerLabel: SessionText.restoredBannerLabel
        )
        return Self.paneLaunch(for: session.prepareLaunch(options))
    }

    /// The pane's launch for a session's plan: its fields copied across one
    /// for one, as `TerminalLaunchPlan` documents.
    public static func paneLaunch(for plan: TerminalLaunchPlan) -> TerminalPaneLaunch {
        TerminalPaneLaunch(
            workingDirectory: plan.workingDirectory, command: plan.command,
            pathOverride: plan.pathOverride, environment: plan.environment
        )
    }

    /// The pane's launch for `launch` alone, with `environment` added and
    /// nothing else: no PID file, no history, no session ID.
    public static func paneLaunch(
        for launch: TerminalSessionLaunch, environment: [String: String] = [:]
    ) -> TerminalPaneLaunch {
        TerminalPaneLaunch(
            workingDirectory: launch.workingDirectory, command: launch.commandArguments,
            pathOverride: launch.environmentPath, environment: environment
        )
    }

    // MARK: - PaneSurfaceFactory

    public func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? {
        let surface = TerminalSurface(
            session: session, launch: launch(for: session), appearance: appearance, dark: isDark,
            effects: effects, openFile: openFile
        )
        surface.onClose = { [weak self] closed in
            self?.surfaces.removeAll { $0.surface == nil || $0.surface === closed }
        }
        surfaces.removeAll { $0.surface == nil }
        surfaces.append(WeakSurface(surface))
        // The session adopts the surface, and creates its find state, only
        // after this returns.
        DispatchQueue.main.async { [weak surface] in surface?.bindFind() }
        // After the layout has had its turn: whatever it is going to show
        // is mapped by the time an idle of this priority runs —
        // `G_PRIORITY_LOW`, after pending input, model renders, layout and
        // drawing, all of which run at higher priorities.
        GLibIdle.once(priority: G_PRIORITY_LOW) { [weak self, weak surface] in
            guard let self, let surface, let startUnshown, !surface.isClosed, surface.pane.session == nil,
                  gtk_widget_get_mapped(surface.pane.drawingArea) == 0
            else { return }
            startUnshown(surface.pane)
        }
        return surface
    }

    private func applyAppearance() {
        for surface in liveSurfaces { surface.apply(appearance, dark: isDark) }
    }

    // MARK: - Commands

    /// Sets the workspace's hooks for the commands that act on the focused
    /// terminal: Find, the find bar's Next, Previous and Close (for the
    /// palette; the bar's own keys are installed on its field), Copy and
    /// Paste. Call once, after the workspace exists.
    ///
    /// Find is shared with the editor: its hook should try
    /// `performFind(in:)` first and fall back to the editor's find when that
    /// returns false.
    public func installCommandHooks(on workspace: Workspace) {
        workspace.setHook({ _ = TerminalSurfaceFactory.performFind(in: $0) }, for: .find)
        // Next and Previous open a closed bar on the last needle, so they
        // update it at once too.
        workspace.setHook({ Self.changeFocusedFind(in: $0) { $0.navigate(forward: true) } }, for: .findBarNext)
        workspace.setHook({ Self.changeFocusedFind(in: $0) { $0.navigate(forward: false) } }, for: .findBarPrevious)
        workspace.setHook({ Self.changeFocusedFind(in: $0) { $0.dismiss() } }, for: .findBarClose)
        workspace.setHook({ Self.focusedSurface(in: $0)?.clipboard.copy() }, for: .copy)
        workspace.setHook({ Self.focusedSurface(in: $0)?.clipboard.paste() }, for: .paste)
    }

    /// Opens the focused terminal's find bar, seeded with the selection when
    /// there is one — which on Linux also stands in for macOS's Use
    /// Selection for Find. False when no terminal is focused.
    @discardableResult
    public static func performFind(in workspace: Workspace) -> Bool {
        guard let session = workspace.focusedSession, let surface = session.surface as? TerminalSurface,
              session.find != nil
        else { return false }
        surface.bindFind()
        // The field takes the keyboard before this returns: see
        // `TerminalFindBar.update`.
        surface.findBar.perform { find in
            if surface.hasSelection {
                find.searchSelection()
            } else {
                find.present()
            }
        }
        return true
    }

    private static func focusedSurface(in workspace: Workspace) -> TerminalSurface? {
        workspace.focusedSession?.surface as? TerminalSurface
    }

    /// Runs `change` on the focused terminal's find state, with its bar
    /// brought in step at once (`TerminalFindBar.perform`).
    private static func changeFocusedFind(in workspace: Workspace, _ change: (TerminalFind) -> Void) {
        guard let session = workspace.focusedSession, let find = session.find else { return }
        guard let surface = session.surface as? TerminalSurface else { return change(find) }
        surface.bindFind()
        surface.findBar.perform(change)
    }
}

private final class WeakSurface {
    weak var surface: TerminalSurface?

    init(_ surface: TerminalSurface) {
        self.surface = surface
    }
}
