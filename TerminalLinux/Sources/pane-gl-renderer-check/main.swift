//
//  main.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GLibMainQueue
import GtkInterop

// Opens a window holding a GtkGLArea, draws known frames through
// `PaneGLRenderer` from a synthetic atlas, reads each back with
// `glReadPixels` from the area's own framebuffer, and checks colours at known
// points: draw order, blending, both glyph kinds, translation, atlas dirty
// rows and growth, a context lost and recreated, Kitty images below and
// above the text — clipped, scrolled, failing to decode or upload, past the
// texture budget, deleted — and the CPU time of a 250×80 grid. Run with
// `GDK_SCALE=2` to check device pixels. `--capture file.png` also writes the
// images frame beside it, as `file-images.png`.
//
// Usage: pane-gl-renderer-check [--quit-after seconds] [--capture file.png]
//                               [--expect-scale n] [--use-es]
// Without `--quit-after` it quits as soon as every step has run, or after 30
// seconds. Exits 0 only when every step ran and every check passed.
//
// It opens its window on `DISPLAY`, which must be an Xvfb or Xephyr of this
// user's, never the desktop (`NestedDisplay`); it refuses to run otherwise.

let arguments = CommandLine.arguments
let display = NestedDisplay.enforce(
    ProcessInfo.processInfo.environment["DISPLAY"], flag: "DISPLAY", program: "pane-gl-renderer-check"
)
// Nothing it runs reaches the user's ssh agent or keyring, whatever session
// started the check — as the other checks, though this one starts no shell —
// nor does it leave shaders in the user's cache.
CheckEnvironment.dropAgents()
CheckEnvironment.dropShaderCache()

let quitAfter = CheckArguments.value(after: "--quit-after").flatMap(UInt32.init)
let capturePath = CheckArguments.value(after: "--capture")
let expectedScale = CheckArguments.value(after: "--expect-scale").flatMap(Int.init)
let usesES = arguments.contains("--use-es")

var check: RendererCheck?

func activate(_ application: UnsafeMutablePointer<GtkApplication>) {
    NestedDisplay.verifyOpened(display, program: "pane-gl-renderer-check")
    print("[gtk] GTK \(gtk_get_major_version()).\(gtk_get_minor_version()).\(gtk_get_micro_version())")
    let windowWidget = gtk_application_window_new(application)!
    let window = terminal_gtk_window(windowWidget)!
    gtk_window_set_title(window, "Pane GL renderer check")
    gtk_window_set_default_size(window, 420, 320)

    let areaWidget = gtk_gl_area_new()!
    let area = terminal_gtk_gl_area(areaWidget)!
    // GTK 4.6 answers with 3.2 core regardless; the renderer takes either.
    // `--use-es` asks for GLES instead, to exercise the renderer's GLES path.
    // GTK 4.6 on X11/GLX cannot honour it — the area's context must share
    // with the display's desktop-GL one, and realize fails — so it is only
    // useful where GDK's shared context is itself GLES. GTK 4.6 also rejects
    // any required version below 3.2, even for GLES, so none is set.
    if usesES {
        gtk_gl_area_set_use_es(area, 1)
    } else {
        gtk_gl_area_set_required_version(area, 3, 3)
    }
    gtk_widget_set_size_request(areaWidget, 400, 300)
    gtk_window_set_child(window, areaWidget)

    let rendererCheck = RendererCheck(area: area, window: window)
    rendererCheck.capturePath = capturePath
    rendererCheck.expectedScale = expectedScale
    rendererCheck.onFinish = {
        if quitAfter == nil { g_application_quit(terminal_gtk_application(application)) }
    }
    check = rendererCheck

    GObjectSignal.connect(area, "realize") { rendererCheck.realize() }
    GObjectSignal.connect(area, "unrealize") { rendererCheck.unrealize() }
    GObjectSignal.onRender(area) { _ in rendererCheck.render() }
    gtk_window_present(window)
}

private nonisolated func quitTimeout(_: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        g_application_quit(terminal_gtk_application(application))
    }
    return 0 // G_SOURCE_REMOVE
}

GLibMainQueue.install()
let application = gtk_application_new("dev.terminal.Linux.PaneGLRendererCheck", G_APPLICATION_NON_UNIQUE)!
GObjectSignal.connect(application, "activate") { activate(application) }
g_timeout_add_seconds(quitAfter ?? 30, quitTimeout, nil)
// No argv: GApplication would otherwise reject this tool's own flags.
let status = g_application_run(terminal_gtk_application(application), 0, nil)

let passed = status == 0 && check?.passed == true
if let check {
    // A run that never reached the end failed, whatever it counted; so the
    // verdict line says what the exit status does.
    if check.step != .done { check.report.record("stopped at step \(check.step.rawValue)") }
    if status != 0 { check.report.record("the application exited with status \(status)") }
    check.report.printSummary(counted: "last step: \(check.step.rawValue)", findings: check.timing.map { ["timing: \($0)"] } ?? [])
} else {
    print("---- summary ----")
    print("FAILED")
}
g_object_unref(application)
exit(passed ? 0 : 1)
