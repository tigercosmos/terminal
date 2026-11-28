//
//  SessionsCheck.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellSessions
import TerminalPane
import WorkspaceModel

/// What left through the effects instead of reaching the desktop.
final class EffectRecorder {
    var openedURLs: [URL] = []
    var confirmedURLs: [URL] = []
    /// The latest `confirmURL`'s way out, to agree as the user would.
    var pendingConfirmation: (@MainActor () -> Void)?
    /// While set, `confirmURL` also raises the app's own prompt — the
    /// desktop effects' — over the terminal's window, for the check to answer;
    /// agreeing still opens through the recorder above.
    var asksTheUser = false
    var revealedFiles: [URL] = []
    var bells = 0
    var notifications: [(id: String, title: String, body: String, sessionID: UUID)] = []

    var surfaceEffects: TerminalSurfaceEffects {
        TerminalSurfaceEffects(
            openURL: { [weak self] url, _ in self?.openedURLs.append(url) },
            confirmURL: { [weak self] url, window, open in
                self?.confirmedURLs.append(url)
                self?.pendingConfirmation = open
                if self?.asksTheUser == true { TerminalSurfaceEffects.desktop.confirmURL(url, window, open) }
            },
            revealFile: { [weak self] file, _ in self?.revealedFiles.append(file) }
        )
    }

    var alertEffects: SessionAlertEffects {
        SessionAlertEffects(
            ringBell: { [weak self] _ in self?.bells += 1 },
            postNotification: { [weak self] id, title, body, sessionID in
                self?.notifications.append((id, title, body, sessionID))
            }
        )
    }
}

/// The check: one workspace with the real factory, its surfaces placed by
/// hand in real windows on the check's own display. Every wait is on a
/// condition with a bound; the bound only limits a failure.
final class SessionsCheck {
    let work: String
    let workspace = Workspace()
    let recorder = EffectRecorder()
    let factory: TerminalSurfaceFactory
    var alerts: SessionAlerts!
    let application: UnsafeMutablePointer<GtkApplication>
    let report = CheckReport()
    /// Re-tests every 20 ms: nothing here pokes it.
    let waiter = ConditionWaiter(tick: 20)
    private var isFinished = false
    var onFinish: (@MainActor (Bool) -> Void)?

    /// Every event each surface reported, before the model saw it.
    var events: [ObjectIdentifier: [PaneSurfaceEvent]] = [:]
    /// Every surface recorded, kept so no two ever share an identifier.
    var recorded: [TerminalSurface] = []
    var windows: [UnsafeMutablePointer<GtkWindow>] = []
    /// Panes `startUnshown` was asked to start.
    var unshownStarts: [ObjectIdentifier] = []

    init() {
        // Only characters a shell leaves alone unquoted, so commands below
        // can name paths in it bare.
        work = "/tmp/shell-sessions-check-\(getpid())"
        factory = TerminalSurfaceFactory(effects: recorder.surfaceEffects)
        // Never registered: the action map is all the check needs, and an
        // unregistered application touches no bus.
        application = gtk_application_new("com.github.tigercosmos.terminal.SessionsCheck", G_APPLICATION_NON_UNIQUE)!
    }

    // MARK: - Running

    func start() {
        try? FileManager.default.createDirectory(atPath: "\(work)/sub", withIntermediateDirectories: true)
        // A quiet bash with a bare prompt everywhere, through the session's
        // real launch plan: the plan runs the "login shell" it is given with
        // `-l`, so the shell named here is a script that drops that and
        // starts bash without profiles, and the prompt comes in through the
        // environment the CLI service will fill.
        let shell = "\(work)/quiet-shell"
        FileManager.default.createFile(
            atPath: shell, contents: Data("#!/bin/sh\nexec /bin/bash --noprofile --norc\n".utf8),
            attributes: [.posixPermissions: 0o755]
        )
        factory.launchOptions = { [work] _ in
            TerminalLaunchOptions(
                cliEnvironment: ["PS1": "$ ", "HISTFILE": "/dev/null", "PROMPT_COMMAND": ""],
                temporaryDirectory: URL(fileURLWithPath: work), loginShell: shell
            )
        }
        workspace.surfaceFactory = factory
        factory.installCommandHooks(on: workspace)
        alerts = SessionAlerts(
            workspace: workspace, application: terminal_gtk_application(UnsafeMutableRawPointer(application)),
            effects: recorder.alertEffects, window: { [weak self] in self?.windows.first }
        )
        Task {
            let started = ContinuousClock.now
            await run()
            print("check took about \(Int(Double((ContinuousClock.now - started).components.seconds))) s")
            finish()
        }
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        workspace.terminateAll()
        for window in windows { gtk_window_destroy(window) }
        windows.removeAll()
        // The last panes' kills, before the process takes them with it.
        TerminalPane.finishClosing()
        // Left behind, never removed as a tree; the system clears /tmp.
        print("work directory: \(work)")
        GLibLogCounter.recordCriticals(in: report)
        report.printSummary(notes: [GLibLogCounter.summary])
        onFinish?(report.isClean)
    }

    @discardableResult
    func step(_ name: String, _ body: () async throws -> Void) async -> Bool { await report.step(name, body) }
    func expect(_ condition: Bool, _ label: String) { report.expect(condition, label) }
    func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) { report.expectEqual(actual, expected, label) }
    func fail(_ message: String) { report.fail(message) }
    func until(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async throws {
        try await waiter.until(what, timeout: timeout, condition)
    }

    // MARK: - Surfaces

    /// The surface the factory made for `session`, with its events recorded
    /// on their way to the model.
    func recordedSurface(of session: TerminalSession) throws -> TerminalSurface {
        guard let surface = session.surface as? TerminalSurface else {
            throw CheckFailure("the factory made no TerminalSurface for \(session.id)")
        }
        let key = ObjectIdentifier(surface)
        if events[key] == nil {
            events[key] = []
            recorded.append(surface)
            let toModel = surface.eventHandler
            surface.eventHandler = { [weak self] event in
                self?.events[key, default: []].append(event)
                toModel?(event)
            }
            // The check's server has no window manager to give a window the
            // keyboard, and focus is checked on its own below.
            surface.pane.focusOverride = false
        }
        return surface
    }

    func events(of surface: TerminalSurface) -> [PaneSurfaceEvent] {
        events[ObjectIdentifier(surface)] ?? []
    }

    /// A shown window holding a vertical box, for surfaces to go in.
    func makeWindow(_ title: String) -> UnsafeMutablePointer<GtkWidget> {
        let windowWidget = gtk_window_new()!
        let window = terminal_gtk_window(windowWidget)!
        gtk_window_set_title(window, "shell-sessions-check: \(title)")
        gtk_window_set_default_size(window, 820, 520)
        let box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_window_set_child(window, box)
        windows.append(window)
        gtk_window_present(window)
        return box
    }

    func place(_ surface: TerminalSurface, in box: UnsafeMutablePointer<GtkWidget>) {
        if let parent = gtk_widget_get_parent(surface.widget) {
            gtk_box_remove(terminal_gtk_box(parent), surface.widget)
        }
        gtk_box_append(terminal_gtk_box(box), surface.widget)
    }

    func visibleLines(_ surface: TerminalSurface) -> [String] {
        (surface.readVisibleText(maxLines: 200, maxColumns: 400) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// The last line is the bare prompt.
    func atPrompt(_ surface: TerminalSurface) -> Bool {
        visibleLines(surface).last { !$0.isEmpty }?.trimmingCharacters(in: .whitespaces) == "$"
    }

    func waitForPrompt(_ surface: TerminalSurface, _ name: String) async throws {
        try await until("the prompt in \(name)", timeout: 10) { atPrompt(surface) }
    }

    /// Runs `command` and waits for a line reading exactly `output`.
    func run(_ command: String, in surface: TerminalSurface, expecting output: String) async throws {
        surface.sendText(command + "\n")
        try await until("\"\(output)\" on screen") { visibleLines(surface).contains(output) }
    }

    /// The viewport line showing exactly `text`.
    func line(showing text: String, in surface: TerminalSurface) -> Int? {
        surface.pane.session?.visibleLines().lastIndex(of: text)
    }

    // MARK: - The check's own clipboard

    /// What this process put on CLIPBOARD, read back from GDK's content
    /// provider: the selection is ours, so no round trip is needed.
    func localClipboardText(_ surface: TerminalSurface) -> String? {
        guard let clipboard = gtk_widget_get_clipboard(surface.pane.drawingArea),
              gdk_clipboard_is_local(clipboard) != 0,
              let provider = gdk_clipboard_get_content(clipboard)
        else { return nil }
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        defer { g_value_unset(&value) }
        var error: UnsafeMutablePointer<GError>?
        guard gdk_content_provider_get_value(provider, &value, &error) != 0 else {
            if let error { g_error_free(error) }
            return nil
        }
        return g_value_get_string(&value).map { String(cString: $0) }
    }
}
