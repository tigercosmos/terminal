//
//  main.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import TerminalApp

// The app's own end-to-end check, a program of its own beside the app
// (`terminal-linux`), linking the same host library (`TerminalApp`) so it
// drives the real `AppShell` and its windows. `--shell-check` runs the whole
// app end to end in `ShellCheck.swift`, and exits non-zero on any failure.
// Options are listed in `CheckOptions`.
//
// GTK draws only when the compositor repaints the window, which a locked
// session or a sleeping monitor never does. So the check runs inside an X
// server of its own, which has no compositor to wait for:
//
//     Xvfb :57 -screen 0 1800x1200x24 -nolisten tcp &
//     DISPLAY=:57 terminal-linux-check --shell-check --nested-display :57
//
// `Xvfb` has no window; `Xephyr :57 -screen 1800x1200` shows what the check
// sees. `--nested-display` names that server, which lets the check also take
// its clipboard, raise prompts and send real keys to it — things it never
// does to a desktop (`NestedDisplay`). `make e2e` and `make test-linux-smoke`
// run it through scripts/test-linux-display.sh, which isolates it further.

let options = CheckOptions(CommandLine.arguments)

guard options.shellCheck, options.refusal == nil else {
    let refused = options.refusal.map { "\($0); " } ?? ""
    FileHandle.standardError.write(Data(
        "terminal-linux-check: \(refused)run with --shell-check (see CheckOptions)\n".utf8
    ))
    exit(2)
}

// A check never reaches the user's ssh agent or keyring, whatever session
// started it: taken out before anything — a shell, an ssh — is started.
CheckEnvironment.dropAgents()
// Nor does it leave shaders in the user's cache: before GTK makes a GL context.
CheckEnvironment.dropShaderCache()
// X11 and GTK's own input method, whatever the session offers; the display
// itself is proved before anything opens a window (`ShellCheck`).
NestedDisplay.prepareEnvironment()
// No language from Settings, which the check never reads (its settings are
// throwaway), nor the environment's: the app's text in English, which the
// steps compare with, whatever the caller's locale.
CheckEnvironment.useCheckLanguage()

AppHost.prepareOutput()
AppHost.prepareToRun()

// Never unique, an ID of its own, and — inside the check — its own
// configuration, state and runtime directories: the check never hands its
// window to a running app over D-Bus, nor takes one from it.
let application = adw_application_new("com.github.tigercosmos.terminal.ShellCheck", G_APPLICATION_NON_UNIQUE)!
var shellCheck: ShellCheck?
GObjectSignal.connect(application, "activate") {
    guard shellCheck == nil else { return }
    let check = ShellCheck(application: terminal_gtk_gtk_application(application)!, options: options)
    shellCheck = check
    check.start()
}
// No argv: GApplication would otherwise reject the check's own flags.
let status = g_application_run(terminal_gtk_application(application), 0, nil)
let checkPassed = shellCheck?.passed ?? false
g_object_unref(application)

AppHost.finishRun()
exit(status == 0 && checkPassed ? 0 : 1)
