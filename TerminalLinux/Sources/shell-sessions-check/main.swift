//
//  main.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GLibMainQueue
import GtkInterop
import PaneGlyphs
import TerminalCore

// Checks `ShellSessions` against a real `Workspace`: the factory makes each
// session's terminal, the check puts the surfaces in real windows, and every
// assertion is on the model — titles, directories, alerts and closed panes
// arriving through the surface's events — or on what the terminal answers.
// It covers typed and pasted text read back from the screen, the find bar
// driven through its own actions, the context menu's split, a terminal never
// shown, moving a running terminal into another window and back, a shell
// that failed to start, notifications revealing their session, a shell
// exiting, and `close()` ending the process. Link effects and notifications
// go to recorders; the clipboard is the check's own display's.
//
// It must run on an X server of its own, never the desktop — an Xvfb or
// Xephyr of this user's, named on its command line (`NestedDisplay`):
//
//     Xvfb :78 -screen 0 1800x1200x24 -nolisten tcp &
//     DISPLAY=:78 shell-sessions-check --display :78 [--quit-after seconds]
//
// Exits 0 only when every check passed, 1 when one failed, and 2 when it
// refused to run.

let display = NestedDisplay.enforce(
    CheckArguments.value(after: "--display"), flag: "--display", program: "shell-sessions-check"
)
// Its shells never reach the user's ssh agent or keyring, whatever session
// started the check, nor does it leave shaders in the user's cache: taken
// out before any shell or GL context starts.
CheckEnvironment.dropAgents()
CheckEnvironment.dropShaderCache()
// The sessions' text in English, which the checks compare with, whatever
// the caller's locale.
CheckEnvironment.useCheckLanguage()
// Line by line, so a log of the run reads in order with stderr.
setvbuf(stdout, nil, _IOLBF, 0)
ChildProcessSignals.ignoreInThisProcessOnly(SIGPIPE)

GLibLogCounter.install()
PaneFontLibrary.registerBundledFonts()
GLibMainQueue.install()
gtk_init()
// For `AdwStyleManager`, which the factory follows for light and dark.
adw_init()
NestedDisplay.verifyOpened(display, program: "shell-sessions-check")

let loop = g_main_loop_new(nil, 0)!
var passed = false
let check = SessionsCheck()
check.onFinish = { result in
    passed = result
    g_main_loop_quit(loop)
}
let quitAfter = CheckArguments.value(after: "--quit-after").flatMap(Double.init) ?? 120
GLibTimeout.once(after: UInt32(quitAfter * 1000)) {
    // Counted, so a run cut short is never summed up as passed.
    check.report.record("the whole check did not finish within \(Int(quitAfter)) s")
    check.finish()
}
check.start()
g_main_loop_run(loop)
exit(passed ? 0 : 1)
