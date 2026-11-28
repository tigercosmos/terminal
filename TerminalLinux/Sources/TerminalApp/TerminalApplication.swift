//
//  TerminalApplication.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import WorkspaceModel

/// The app as the desktop sees it: one `AdwApplication` per user under the
/// fixed `AppPaths.applicationID`, which owns the one `AppShell` and through
/// it every window.
///
/// Unique, so a second `terminal-linux [directory…]` — or a folder opened
/// from the file manager (the desktop entry's `inode/directory`) — does not
/// start a second app: GApplication hands its arguments to the running
/// instance over D-Bus as an `open` with the directories as files, and
/// exits. The running instance opens each as a project in its front window
/// — the one last active, as macOS opens them in its key window — and
/// presents that window. A second launch with no directory presents it. Being unique and
/// registered is also what lets a notification's click reach the app
/// (`app.reveal-session`).
///
/// The first instance itself starts through `activate` (no directories: the
/// last session, or one project in the home directory on a first launch) or
/// through `open` (the directories, beside the restored session) — macOS's
/// `TerminalManager` start and `openDirectories`.
///
/// Ownership: `main` keeps this for the process's life; it owns the
/// application and the shell. Quitting ends the shell, whose window going is
/// what lets `g_application_run` return.
package final class TerminalApplication {
    let options: AppOptions
    let application: UnsafeMutablePointer<AdwApplication>
    private(set) var shell: AppShell?
    /// Set when the shell quit for Settings' Relaunch Terminal: `main`
    /// replaces the process once `run` has returned.
    package private(set) var relaunchesOnExit = false
    private var styleSheets: StyleSheets?

    package init(options: AppOptions) {
        self.options = options
        // Names the X11 window class and GLib's own messages after the app,
        // whatever the binary is called — the desktop entry's
        // `StartupWMClass` matches it.
        g_set_prgname(AppPaths.applicationID)
        application = adw_application_new(AppPaths.applicationID, G_APPLICATION_HANDLES_OPEN)!

        GObjectSignal.connect(application, "startup") { [weak self] in
            // After `adw_init`, which `startup` runs first: the providers
            // need the display. The shell fills them.
            self?.styleSheets = StyleSheets()
            // Before the first window: a window takes the default icon as it
            // is made.
            AppIcon.install(cacheDirectory: AppPaths().cacheDirectory)
        }
        GObjectSignal.connect(application, "activate") { [weak self] in self?.open(directories: []) }
        let thunk: @convention(c) (gpointer?, UnsafeMutablePointer<OpaquePointer?>?, gint, UnsafePointer<CChar>?, gpointer?) -> Void =
            openThunk
        // The paths are absolute already (`launchArguments`), in whichever
        // instance resolved them; this drops any that has gone since.
        let handler: OpenHandler = { [weak self] paths in
            self?.open(directories: Workspace.directories(fromArguments: paths))
        }
        GObjectSignal.connect(application, "open", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)

        // A session logging out, `kill`, or Ctrl+C in the terminal that
        // started the app: quit as the Quit command does, saving first and
        // hanging up every shell, rather than dying with the layout unsaved
        // and the shells left to the kernel. Nobody is there to ask if the
        // save fails, so that goes to stderr (`AppShell.QuitRequest`).
        Self.quitOnSignals { [weak self] in
            guard let self else { return }
            if let shell { shell.quit(.unattended) } else { g_application_quit(terminal_gtk_application(application)) }
        }
    }

    /// The signals that quit as the Quit command does: SIGTERM (`kill`, a
    /// session ending), SIGHUP (the terminal that started the app closing),
    /// SIGINT (Ctrl+C there) and SIGQUIT (Ctrl+\ there), whose default
    /// would end the process with no recovery copy, no saved session and
    /// every shell left to the kernel.
    static let quitSignals = [SIGTERM, SIGHUP, SIGINT, SIGQUIT]

    /// Runs `quit` on the main loop — never in a signal handler — whenever
    /// one of `quitSignals` arrives; the shell check installs its own. What
    /// the sources run is set before they exist: a source runs only from
    /// the main loop, which does not turn before `run`, but one that found
    /// no handler would use its signal up for nothing.
    package static func quitOnSignals(_ quit: @escaping @MainActor () -> Void) {
        quitOnSignal = quit
        guard !isWatchingSignals else { return }
        isWatchingSignals = true
        for signalNumber in quitSignals where signalNumber != SIGQUIT {
            g_unix_signal_add_full(G_PRIORITY_DEFAULT, signalNumber, quitOnSignalThunk, nil, nil)
        }
        watchQuitSignal()
    }

    /// What the signal sources run; one app per process, so one slot.
    fileprivate static var quitOnSignal: (@MainActor () -> Void)?
    private static var isWatchingSignals = false

    /// SIGQUIT the way GLib's sources do the others, which they refuse it:
    /// the handler writes one byte to a pipe, and the main loop watching the
    /// pipe's other end runs the quit.
    private static func watchQuitSignal() {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { return }
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        }
        // Set before the handler can run, and never again: the handler
        // reads it and nothing else.
        quitSignalPipe = descriptors[1]
        g_unix_fd_add_full(G_PRIORITY_DEFAULT, descriptors[0], G_IO_IN, quitSignalReadThunk, nil, nil)
        var action = sigaction()
        action.__sigaction_handler.sa_handler = forwardQuitSignal
        sigemptyset(&action.sa_mask)
        action.sa_flags = SA_RESTART
        sigaction(SIGQUIT, &action, nil)
    }

    /// Runs the main loop until the window has gone. GApplication sees only
    /// its own options a session passes (`AppOptions.toolkitFlags`) and the
    /// directories, already resolved (`launchArguments`).
    package func run() -> Int32 {
        let arguments = [CommandLine.arguments.first ?? "terminal-linux"] + options.toolkitFlags
            + Self.launchArguments(options.directories)
        var cStrings = arguments.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        let status = cStrings.withUnsafeMutableBufferPointer { buffer in
            g_application_run(terminal_gtk_application(application), Int32(buffer.count), buffer.baseAddress)
        }
        shell = nil
        g_object_unref(application)
        return status
    }

    /// The directories among `arguments` as absolute paths, for GApplication
    /// to hand on as files: resolved here, against this process's working
    /// directory, with a leading `~` expanded (`Workspace.directories`), and
    /// dropped unless they name a directory.
    ///
    /// Resolved before GApplication sees them, for two reasons. GFile takes
    /// a leading `~` as an ordinary name, so `'~/dir'` would arrive as
    /// `$PWD/~/dir` and open nothing. And GApplication parses its argv for
    /// options of its own, so a directory named like a flag — `--work`,
    /// given after `--` — would stop the launch as an unknown option; an
    /// absolute path never begins with `-`. The first instance and a second
    /// one handing its directories over then open exactly the same paths.
    ///
    /// A path is a Swift `String`, so one whose bytes are not UTF-8 cannot
    /// be named: it resolves to no directory and is dropped, in both
    /// instances alike.
    package static func launchArguments(
        _ arguments: [String], currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> [String] {
        Workspace.directories(fromArguments: arguments, currentDirectory: currentDirectory)
    }

    /// Starts the shell with `directories` on the first call, opens them as
    /// projects in the running one's front window after that, and presents
    /// the windows.
    private func open(directories: [String]) {
        if let shell {
            shell.open(handedOver: directories)
            return
        }
        let gtkApplication = terminal_gtk_gtk_application(application)!
        let shell = AppShell(
            application: gtkApplication, paths: AppPaths(), styleSheets: styleSheets, effects: .desktop
        )
        self.shell = shell
        shell.onRelaunch = { [weak self] in self?.relaunchesOnExit = true }
        shell.start(openingDirectories: directories)
        shell.present()
        // Finite and at most a day (`AppOptions.seconds`), so the
        // milliseconds fit.
        if let quitAfter = options.quitAfter {
            GLibTimeout.once(after: UInt32((quitAfter * 1000).rounded())) { [weak shell] in shell?.quit(.unattended) }
        }
    }
}

private typealias OpenHandler = @MainActor (_ paths: [String]) -> Void

/// `GApplication::open`: the files, how many, and a hint the app ignores.
/// Only local paths are taken; a URI with no path opens nothing.
private nonisolated func openThunk(
    _ application: gpointer?, _ files: UnsafeMutablePointer<OpaquePointer?>?, _ count: gint,
    _ hint: UnsafePointer<CChar>?, _ data: gpointer?
) {
    var paths: [String] = []
    if let files {
        for index in 0..<Int(max(count, 0)) {
            guard let file = files[index], let path = g_file_get_path(file) else { continue }
            paths.append(String(cString: path))
            g_free(path)
        }
    }
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: OpenHandler.self)(paths)
    }
}

/// A `GSourceFunc` for `g_unix_signal_add_full`, which runs it on the main
/// loop — not in the signal handler — so it may do anything.
private nonisolated func quitOnSignalThunk(_ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated { TerminalApplication.quitOnSignal?() }
    return 1 // G_SOURCE_CONTINUE: a second signal while quitting is harmless.
}

/// The write end of SIGQUIT's pipe; see `watchQuitSignal`.
nonisolated(unsafe) private var quitSignalPipe: Int32 = -1

/// SIGQUIT's handler. Async-signal-safe: one `write`, errno kept.
private nonisolated func forwardQuitSignal(_ number: Int32) {
    let saved = errno
    var byte: UInt8 = 0
    _ = write(quitSignalPipe, &byte, 1)
    errno = saved
}

/// A `GUnixFDSourceFunc` on SIGQUIT's pipe, on the main loop: drains it —
/// several signals are one quit — and quits.
private nonisolated func quitSignalReadThunk(_ descriptor: gint, _ condition: GIOCondition, _ data: gpointer?) -> gboolean {
    var bytes = [UInt8](repeating: 0, count: 64)
    while read(descriptor, &bytes, bytes.count) > 0 {}
    MainActor.assumeIsolated { TerminalApplication.quitOnSignal?() }
    return 1 // G_SOURCE_CONTINUE, as for the other signals.
}
