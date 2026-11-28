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

// Opens a window holding a real `TerminalPane` with `PanePointerAttachment`
// attached, and checks the pointer — and the keyboard path nobody could drive
// before — with real input: XTest events sent into a nested X server, which
// reach GTK exactly as a person's would. See `PointerCheck` for what is
// covered and `NestedDisplay` for the guard that keeps the events off the
// desktop.
//
// Usage:
//
//     Xvfb :61 -screen 0 1800x1200x24 -nolisten tcp &
//     DISPLAY=:61 pane-pointer-check --nested-display :61 [--quit-after seconds]
//
// `--nested-display` has no default and must match `DISPLAY`; the check
// refuses to start otherwise, and refuses display 0 outright. Exits 0 only
// when every step ran and every check passed.

setvbuf(stdout, nil, _IOLBF, 0)
// Checked before GTK opens anything: GTK connects to DISPLAY, the injector
// to the named display, and both must be the nested server. GDK is then
// held to X11 and GTK's own input method, which the keyboard steps run
// through.
let nestedDisplay = NestedDisplay.enforce(
    CheckArguments.value(after: "--nested-display"), flag: "--nested-display", program: "pane-pointer-check"
)
// Its shells never reach the user's ssh agent or keyring, whatever session
// started the check, nor does it leave shaders in the user's cache: taken
// out before any shell or GL context starts. Nor does anything reach the
// desktop's session bus.
CheckEnvironment.dropAgents()
CheckEnvironment.dropShaderCache()
CheckEnvironment.dropSessionBus()
// Any of the app's text in English, whatever the caller's locale, as in
// every check.
CheckEnvironment.useCheckLanguage()
// A reader that goes away costs a write error, not the check — without the
// pane's shell inheriting the ignored SIGPIPE.
ChildProcessSignals.ignoreInThisProcessOnly(SIGPIPE)

let quitAfter = CheckArguments.value(after: "--quit-after").flatMap(Double.init) ?? 240

PaneFontLibrary.registerBundledFonts()
GLibMainQueue.install()

let application = gtk_application_new("dev.terminal.Linux.PanePointerCheck", G_APPLICATION_NON_UNIQUE)!
let gtkApplication = terminal_gtk_gtk_application(application)!
var check: PointerCheck?

GObjectSignal.connect(application, "activate") {
    guard check == nil else { return }
    NestedDisplay.verifyOpened(nestedDisplay, program: "pane-pointer-check")
    do {
        let input = try NestedInput(displayName: nestedDisplay, expected: nestedDisplay)
        let pointerCheck = PointerCheck(application: gtkApplication, input: input, timeLimit: quitAfter)
        check = pointerCheck
        pointerCheck.start()
    } catch {
        print("pane-pointer-check: \(error)")
        g_application_quit(terminal_gtk_application(application))
    }
}

// No argv: GApplication would otherwise reject this tool's own flags.
let status = g_application_run(terminal_gtk_application(application), 0, nil)
let passed = status == 0 && check?.passed == true
g_object_unref(application)
exit(passed ? 0 : 1)
