//
//  ShellCheck.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import AutomationService
import GtkInterop
import ShellSessions
import ShellSettings
import TerminalApp
import TerminalPane
import WorkspaceModel

/// `terminal-linux-check --shell-check --nested-display :N`: the whole app — the
/// real `AppShell` and `MainWindow` over a real `Workspace`, with the real
/// sessions, layout, sidebar, tabs and settings — run end to end on a
/// nested X server, with the evidence built in.
///
/// Isolation, because it runs beside a desktop:
/// - Its `AppPaths` come from an environment whose `XDG_*` variables all
///   point into a temporary directory, so the user's `~/.config/terminal`,
///   `~/.local/state/terminal` and runtime directory are never read or
///   written. The check refuses to start if any path is outside it.
/// - The application is non-unique with an ID of its own (`main.swift`), so
///   it cannot reach a running Terminal over D-Bus or be reached by one.
/// - Links, file reveals, the bell and notifications go to recorders.
/// - Real keys are sent through XTest only to the nested server it was
///   pointed at (`NestedInput`'s guard); screenshots are read only from it.
/// - The terminals run a quiet bash with no profile, whose history goes to
///   `/dev/null`.
///
/// It drives the app through what a user's keys reach — the application's
/// actions (`g_action_group_activate_action`) and real key events — and
/// asserts on the model and on what the widgets show. Every wait is on a
/// condition with a bound; the bound only limits a failure. Any GLib
/// critical fails it. Steps are in `ShellCheck+Steps.swift`,
/// `ShellCheck+Keys.swift`, `ShellCheck+Pane.swift` and the other
/// `ShellCheck+…` files; more than one window in `ShellCheck+Windows.swift`.
final class ShellCheck {
    let application: UnsafeMutablePointer<GtkApplication>
    let options: CheckOptions
    /// Re-tests every 50 ms: nothing here pokes it.
    let waiter = ConditionWaiter(tick: 50)
    let report = CheckReport()
    let recorder = ShellEffectRecorder()
    /// Every file the check writes is under here.
    let root: String
    let paths: AppPaths
    var shell: AppShell?
    var styleSheets: StyleSheets?
    var input: NestedInput?
    var screen: ScreenCapture?

    private(set) var finished = false
    var passed: Bool { finished && report.isClean }
    /// Shells the steps started on purpose and must not outlive the check.
    var strays: [StartedProcess] = []
    /// What the relaunch must bring back, read before quitting.
    var expectedRestore: RestoreExpectation?
    /// What the review steps must find again after the relaunch.
    var reviewExpectation: ReviewExpectation?
    /// What the last `relaunch()` read of the saved session, as
    /// `AppShell.start` returned it.
    var lastLoadOutcome: WorkspaceStore.LoadOutcome?
    /// Each browser surface's link menus, as its observer reports them
    /// (`linkMenus(of:)`, ShellCheck+Browser.swift).
    var linkMenuRecords: [(surface: Weak<AnyObject>, record: LinkMenuRecord)] = []

    init(application: UnsafeMutablePointer<GtkApplication>, options: CheckOptions) {
        self.application = application
        self.options = options
        // Only characters a shell leaves alone unquoted, so commands can name
        // paths in it bare.
        root = "/tmp/terminal-shell-check-\(getpid())"
        paths = AppPaths(environment: Self.environment(root: root), home: "\(root)/home")
    }

    /// The XDG variables the check's `AppPaths` are resolved from.
    static func environment(root: String) -> [String: String] {
        [
            "XDG_CONFIG_HOME": "\(root)/config", "XDG_STATE_HOME": "\(root)/state",
            "XDG_CACHE_HOME": "\(root)/cache", "XDG_DATA_HOME": "\(root)/data",
            "XDG_RUNTIME_DIR": "\(root)/runtime",
        ]
    }

    var workspace: Workspace { shell!.workspace }
    var window: MainWindow { shell!.window }

    // MARK: - Running

    func start() {
        // Keeps the application alive between the windows the check opens.
        g_application_hold(terminal_gtk_application(application))
        GLibLogCounter.install()
        if let limit = options.quitAfter {
            GLibTimeout.once(after: UInt32(limit * 1000)) { [weak self] in
                guard let self, !finished else { return }
                fail("the whole check did not finish within \(limit) s")
                finish()
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let started = ContinuousClock.now
            if let refusal = isolationRefusal() {
                print("[REFUSED] \(refusal)")
                report.record(refusal)
            } else {
                await run()
            }
            print("check took about \((ContinuousClock.now - started).components.seconds) s")
            finish()
        }
    }

    /// Why the check may not run here, or nil.
    private func isolationRefusal() -> String? {
        guard let nested = options.nestedDisplay else {
            return "--shell-check needs --nested-display :N naming the Xvfb or Xephyr it runs on"
        }
        if let refusal = NestedDisplay.refusal(for: nested) { return refusal }
        let mine = [paths.configDirectory, paths.stateDirectory, paths.cacheDirectory, paths.dataHome]
            + [paths.runtimeDirectory].compactMap { $0 }
        if let outside = mine.first(where: { !$0.path.hasPrefix(root + "/") }) {
            return "refusing: \(outside.path) is outside the check's directory \(root)"
        }
        do {
            input = try NestedInput(displayName: nested, expected: nested)
            screen = try ScreenCapture(displayName: nested, expected: nested)
        } catch {
            return "\(error)"
        }
        for directory in ["home", "work", "tmp", "runtime"] {
            try? FileManager.default.createDirectory(
                atPath: "\(root)/\(directory)", withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        FileManager.default.createFile(
            atPath: quietShell, contents: Data("#!/bin/sh\nexec /bin/bash --noprofile --norc\n".utf8),
            attributes: [.posixPermissions: 0o755]
        )
        if let shots = options.shotsDirectory {
            try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
        }
        return nil
    }

    private func run() async {
        guard await step("first launch", firstLaunch) else { return }
        await step("the progress bar and the overlay scrollbar", overlays)
        await step("the pane's additions", paneAdditions)
        await step("commands", commands)
        await step("tabs and projects", tabsAndProjects)
        await step("a shell that exits closes its pane", shellExitClosesPane)
        await step("find", find)
        await step("settings", settingsWindow)
        await step("the menu, the FPS badge and the language setting", menuBadgeAndLanguage)
        await step("screenshots", screenshots)
        await step("two selections in one turn", twoSelectionsInOneTurn)
        await step("the repository toolbar", repositoryToolbar)
        await step("dragging tabs into splits, pane counts, file tab items and switcher cards", tabFeatures)
        await step("a program's title and notification shown as text", programTitles)
        await step("keyboard ownership", keyboardOwnership)
        await step("closing what has the keyboard", closingFocusedContentMovesTheKeyboard)
        await step(Self.reviewStep, reviewFeatures)
        await step("the info panel", infoPanelSteps)
        await step("file-type icons", fileTypeIcons)
        await step("the panels, the editor and the diff view follow ssh", remoteFollowing)
        await step("colour themes", colourThemes)
        await step("programs start with default signals", programsStartWithDefaultSignals)
        await step("the browser pane", browserPane)
        await step("a page's context menu gives the keyboard back", pageContextMenuKeepsTheKeyboard)
        guard await step("quit", quitEndsTerminals) else { return }
        await step("relaunch restores", relaunchRestores)
        await step("the browser after the relaunch", browserAfterRelaunch)
        await step("colour themes after the relaunch", colourThemesAfterRelaunch)
        await step("resources and translations", resourcesAndText)
        await step("desktop entry", desktopEntry)
        await step("desktop entry around a directory", desktopEntryLeavesDirectories)
        await step("desktop entry for folders", desktopEntryOpensFolders)
        await step("the window's saved state", windowStateFile)
        await step("the command line", commandLine)
        guard await step("a failed save at quit", failedSaveAtQuit) else { return }
        guard await step("damaged files are kept aside", damagedFilesKeptAside) else { return }
        guard await step("a quit by signal keeps unsaved edits", signalKeepsUnsavedEdits) else { return }
        await step("empty state and quitting from it", emptyStateQuits)
        await step("agents", agents)
        await step("the menu's own actions and relaunching", menuActionsAndRelaunch)
        await step("a second window", aSecondWindow)
        await step("more than one window", windows)
        await step("each window's own prompts, Settings and menu entries", windowContext)
    }

    func finish() {
        guard !finished else { return }
        finished = true
        if let shell, !shell.isQuitting { shell.quit(.unattended) }
        for process in strays { process.send(SIGKILL) }
        GLibLogCounter.recordCriticals(in: report)
        if GLibLogCounter.snapshotsWithoutAllocation > 0 {
            report.record(
                "GTK drew a widget \(GLibLogCounter.snapshotsWithoutAllocation) time(s) without a current allocation"
            )
        }
        print("")
        report.printSummary(notes: [GLibLogCounter.summary])
        // Left behind, never removed as a tree: it is under /tmp, which the
        // system clears, and says where to look after a failure.
        print("the check's files are in \(root)")
        let application = terminal_gtk_application(application)
        g_application_release(application)
        // With every step passed, the quit above leaves nothing open and
        // the release ends the main loop. A step that failed part-way can
        // leave a window of its own behind, which would keep the process —
        // and whoever is waiting for its exit status — alive for good.
        GLibTimeout.once(after: 3000) {
            print("the application was still running 3 s after the check ended; quitting it")
            g_application_quit(application)
        }
    }

    // MARK: - Steps

    /// Named sets of steps for `SHELL_CHECK_ONLY`, by exact step name. A
    /// word would not do: "quit" is in four steps' names and "relaunch" in
    /// four more, and the smoke must not grow when a step is added.
    ///
    /// `smoke` is what CI runs on every change (`make test-linux-display`):
    /// a launch whose pane answers a command and echoes typed keys, splits
    /// and tabs, a quit that ends every shell, the relaunch that restores
    /// them, and a second window. Each depends only on the ones before it.
    static let reviewStep = "files, git, comparisons, the editor, the palette and the command line"

    static let stepGroups: [String: Set<String>] = [
        "smoke": ["first launch", "commands", "quit", "relaunch restores", "a second window"],
    ]

    /// Whether `SHELL_CHECK_ONLY` (absent: every step) runs the step `name`:
    /// a group's name selects its steps, any other word the steps whose
    /// names contain it.
    static func isSelected(_ name: String, only: String?) -> Bool {
        guard let only, !only.isEmpty else { return true }
        return only.split(separator: ",").contains { word in
            if let group = stepGroups[String(word)] { return group.contains(name) }
            return name.contains(word)
        }
    }

    func isSelected(_ name: String) -> Bool {
        Self.isSelected(name, only: ProcessInfo.processInfo.environment["SHELL_CHECK_ONLY"])
    }

    @discardableResult
    func step(_ name: String, _ body: () async throws -> Void) async -> Bool {
        // `SHELL_CHECK_ONLY=first launch,browser,quit,relaunch` runs only
        // the steps whose names contain one of the words: for working on
        // one feature. A run that skips steps says so, and is no evidence
        // beyond the steps it ran.
        if !isSelected(name) {
            print("== \(name) (skipped: SHELL_CHECK_ONLY)")
            return true
        }
        // A step passes when it added no failure, thrown or not: the steps
        // after a failed one may depend on it.
        let before = report.failures.count
        await report.step(name, body)
        return report.failures.count == before
    }

    func expect(_ condition: Bool, _ what: String) { report.expect(condition, what) }
    func fail(_ what: String) { report.fail(what) }

    func until(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async throws {
        try await waiter.until(what, timeout: timeout, condition)
    }

    /// Lets the main loop run for `seconds` — only where nothing can be
    /// waited on: a frame drawn for a screenshot, or a key that must have
    /// had its chance to arrive and did not.
    func settle(_ seconds: Double) async {
        await pause(milliseconds: UInt32(seconds * 1000))
    }

    // MARK: - The app

    var quietShell: String { "\(root)/quiet-shell" }

    /// The app's shell over the check's directories, with the quiet bash.
    func makeShell() -> AppShell {
        if styleSheets == nil { styleSheets = StyleSheets() }
        let root = root
        let shellPath = quietShell
        // A `claude` that does nothing, first on every pane's `PATH`: the
        // resume a relaunch types must not start a Claude Code installed on
        // this machine, which would take the pane's screen and act as the
        // user. The agents step runs its own stand-in by its full path.
        let stubs = "\(root)/stubbin"
        try? FileManager.default.createDirectory(atPath: stubs, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: "\(stubs)/claude", contents: Data("#!/bin/sh\nexit 0\n".utf8), attributes: [.posixPermissions: 0o755]
        )
        let shell = AppShell(
            application: application, paths: paths, styleSheets: styleSheets, effects: isolatingAgents(recorder.effects),
            // Armed, so `terminal-cli` outside any pane finds the app through
            // the driver bridge in the check's own runtime directory.
            automation: AutomationService.Configuration(armed: true)
        ) { factory in
            // The automation service's variables — the socket, the token,
            // `PATH` with the `terminal` command first — under the check's
            // own, so `terminal +pane` works from inside a pane.
            let automation = factory.cliEnvironment
            factory.launchOptions = { session in
                let environment = automation(session)
                let path = environment["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
                return TerminalLaunchOptions(
                    cliEnvironment: environment.merging([
                        "PATH": "\(stubs):\(path)",
                        "PS1": "$ ", "HISTFILE": "/dev/null",
                        // OSC 7 at every prompt, so each shell reports its
                        // directory whether or not its pane has focus. And
                        // OSC 133 D after each command, so the panels see
                        // commands finish.
                        "PROMPT_COMMAND": "printf '\\033]133;D\\007\\033]7;file://%s%s\\007' \"$HOSTNAME\" \"$PWD\"",
                    ]) { _, check in check },
                    temporaryDirectory: URL(fileURLWithPath: "\(root)/tmp"), loginShell: shellPath
                )
            }
        }
        self.shell = shell
        return shell
    }

    /// Runs `name` as a key or menu would: through the application.
    func activate(_ name: String) {
        g_action_group_activate_action(terminal_g_action_group(UnsafeMutableRawPointer(application)), name, nil)
    }

    func isActionEnabled(_ name: String) -> Bool {
        g_action_group_get_action_enabled(terminal_g_action_group(UnsafeMutableRawPointer(application)), name) != 0
    }

    // MARK: - Terminals

    func surface(_ session: TerminalSession?) -> TerminalSurface? {
        session?.surface as? TerminalSurface
    }

    func text(_ session: TerminalSession?) -> String {
        surface(session)?.readVisibleText(maxLines: 200, maxColumns: 300) ?? ""
    }

    /// Waits for `session`'s shell to be at a prompt.
    func untilPrompt(_ session: TerminalSession?, _ what: String = "a prompt", timeout: Double = 10) async throws {
        try await until(what, timeout: timeout) { [self] in
            surface(session)?.childPID != nil && text(session).split(separator: "\n").last?.hasPrefix("$") == true
        }
    }

    /// Runs `command` in `session` and waits for `answer` on its screen.
    func run(_ command: String, in session: TerminalSession?, expecting answer: String, timeout: Double = 5) async throws {
        surface(session)?.sendText(command + "\n")
        try await until("'\(answer)' in reply to '\(command)'", timeout: timeout) { [self] in
            text(session).contains(answer)
        }
    }

    /// The number following `prefix` on the screen, as `echo PREFIX-$$`
    /// prints it.
    func number(after prefix: String, in session: TerminalSession?) -> Int32? {
        text(session).split(separator: "\n").lazy.compactMap { line -> Int32? in
            guard line.hasPrefix(prefix) else { return nil }
            return Int32(line.dropFirst(prefix.count))
        }.first
    }
}

/// What left through the effects instead of reaching the desktop.
final class ShellEffectRecorder {
    var openedURLs: [URL] = []
    var confirmedURLs: [URL] = []
    var revealedFiles: [URL] = []
    var bells = 0
    var notifications: [(title: String, body: String, sessionID: UUID)] = []
    /// Every toast a window showed, oldest first, with that window held
    /// weakly: a toast the overlay has queued or dismissed is not in the
    /// widget tree, and a window gone is no other window's.
    private var toasts: [(window: Weak<MainWindow>, text: String)] = []

    /// The toasts `window` has shown, oldest first.
    func toasts(in window: MainWindow) -> [String] {
        toasts.filter { $0.window.object === window }.map(\.text)
    }

    var effects: AppEffects {
        AppEffects(
            surface: TerminalSurfaceEffects(
                openURL: { [weak self] url, _ in self?.openedURLs.append(url) },
                confirmURL: { [weak self] url, _, _ in self?.confirmedURLs.append(url) },
                revealFile: { [weak self] file, _ in self?.revealedFiles.append(file) }
            ),
            alerts: SessionAlertEffects(
                ringBell: { [weak self] _ in self?.bells += 1 },
                postNotification: { [weak self] _, title, body, sessionID in
                    self?.notifications.append((title, body, sessionID))
                }
            ),
            // The browser's pages are the check's own, on loopback; any
            // other request goes to the discard port, closed here, and fails.
            browserProxy: "http://127.0.0.1:9",
            toastShown: { [weak self] window, text in self?.toasts.append((Weak(window), text)) }
        )
    }
}

/// A reference that does not keep its object alive.
struct Weak<Object: AnyObject> {
    weak var object: Object?

    init(_ object: Object) {
        self.object = object
    }
}
