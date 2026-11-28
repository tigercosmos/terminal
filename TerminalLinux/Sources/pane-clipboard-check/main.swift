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

// Checks `PaneClipboardGtk` in a real window holding a real `TerminalPane`:
// copy and paste against a selection another process owns or reads, paste
// protection and OSC 52 prompts answered through the dialogs' own response
// signal, PRIMARY, the context menu's model and actions, drops emitted on the
// pane's real drop target, and reads whose owner is slow, silent or gone.
//
// It must run on an X server of its own, never the desktop: it replaces
// CLIPBOARD and PRIMARY, which on X11 belong to the whole display. See
// `NestedDisplay`. Xvfb is the server to use — it shows nothing on the
// desktop; Xephyr works too but opens a window there.
//
//     Xvfb :62 -screen 0 1800x1200x24 -nolisten tcp &
//     DISPLAY=:62 pane-clipboard-check --display :62 [--quit-after seconds] [--shots directory]
//
// `--shots` renders each prompt and the menu to a PNG in that directory while
// it is up, for a person to look at.
//
// Exits 0 only when every check passed, 1 when one failed, and 2 when it
// refused to run. With `--helper` it is the second process instead; see
// `SelectionHelper`.

let arguments = CommandLine.arguments
let display = NestedDisplay.enforce(
    CheckArguments.value(after: "--display"), flag: "--display", program: "pane-clipboard-check"
)
// Its shells never reach the user's ssh agent or keyring, whatever session
// started the check, nor does it leave shaders in the user's cache: taken
// out before any shell or GL context starts.
CheckEnvironment.dropAgents()
CheckEnvironment.dropShaderCache()
// The prompts in English, which the checks compare with, whatever the
// caller's locale.
CheckEnvironment.useCheckLanguage()
// Line by line, so a log of the run reads in order with stderr.
setvbuf(stdout, nil, _IOLBF, 0)
// A reader that goes away costs a write error, not the check — without the
// pane's shell and the helper inheriting the ignored SIGPIPE.
ChildProcessSignals.ignoreInThisProcessOnly(SIGPIPE)

if arguments.contains("--helper") {
    SelectionHelper.run(arguments, display: display)
}

GLibLogCounter.install()
PaneFontLibrary.registerBundledFonts()
GLibMainQueue.install()
gtk_init()
NestedDisplay.verifyOpened(display, program: "pane-clipboard-check")

let loop = g_main_loop_new(nil, 0)!
var passed = false
let check = ClipboardCheck(display: display)
check.shotsDirectory = CheckArguments.value(after: "--shots")
check.onFinish = { result in
    passed = result
    g_main_loop_quit(loop)
}
let quitAfter = CheckArguments.value(after: "--quit-after").flatMap(Double.init) ?? 180
GLibTimeout.once(after: UInt32(quitAfter * 1000)) {
    // Counted, so a run cut short is never summed up as passed.
    check.report.record("the whole check did not finish within \(Int(quitAfter)) s")
    Task { await check.finish() }
}
check.start()
g_main_loop_run(loop)
exit(passed ? 0 : 1)
