//
//  PaneSteps.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import CTerminalAlacritty
import CheckSupport
import Foundation
import GtkInterop
import PaneGlyphs
import SurfaceKeys
import TerminalCore
import TerminalPane
import TerminalSurface

/// The pane's own behaviour, before any pointer handling is attached: a bare
/// `TerminalPane` running bash in a window of its own, driven through the
/// same entry points GTK's signals call — the key handler with keyval and
/// state values, the input method's commit path — and judged on the pane's
/// own events and frames (never a fixed delay), the shell's answers read back
/// from the grid, and every judged frame read back from the pane's
/// framebuffer to compare pixels with cells (`FrameInspector`).
///
/// It keeps off whatever else is on the display: the window asks not to be
/// focused, real key events reaching it are swallowed, the bell and
/// notifications are only counted, and OSC 52 is answered here, never by a
/// clipboard. Focus is simulated with `TerminalPane.focusOverride`, so the
/// steps run the same whether or not the window has the keyboard.
///
/// What it cannot show — a real key or mouse event travelling through GTK's
/// controllers — is `PointerCheck`'s, which runs after it in this program.
/// These steps were the app's `--self-check` until that window of its own
/// was retired; how the app joins the pane to its pointer and clipboard
/// handling is `shell-sessions-check`'s.
final class PaneSteps: TerminalPaneDelegate {
    /// One pane filling one window. The two end together: the shell exiting
    /// closes the window, and the window closing ends the shell.
    final class PaneWindow {
        let window: UnsafeMutablePointer<GtkWindow>
        let pane: TerminalPane
        var isDestroyed = false
        var onDestroy: (@MainActor () -> Void)?

        init(window: UnsafeMutablePointer<GtkWindow>, pane: TerminalPane) {
            self.window = window
            self.pane = pane
        }

        var title: String { gtk_window_get_title(window).map { String(cString: $0) } ?? "" }
    }

    /// The default grid, as a new terminal window has it everywhere.
    static let defaultGrid = (columns: 80, rows: 24)

    private let application: UnsafeMutablePointer<GtkApplication>
    private let report: CheckReport
    private let waiter: ConditionWaiter
    private let workDirectory: String
    /// The main window, where every step but the last two runs.
    private var window: PaneWindow?
    /// Every window opened, the main one among them.
    private var windows: [PaneWindow] = []
    private(set) var notes: [String] = []

    // What the pane reported.
    private var frames: [TerminalPaneFrameReport] = []
    private var titles: [String] = []
    private var bells = 0
    private var directories: [TerminalWorkingDirectory] = []
    private var notifications: [String] = []
    private var progressReports: [String] = []
    private var shellEvents: [TerminalPaneShellEvent] = []
    private var closes = 0
    private var clipboardStores: [String] = []
    private var clipboardLoads = 0
    private var viewportJumps = 0
    private var spawnFailure: Error?

    /// Frames drawn because the pane asked, as opposed to GTK redrawing.
    private var requestedFrames: Int {
        window.map { $0.pane.statistics.framesDrawn - $0.pane.statistics.framesDrawnUnrequested } ?? 0
    }

    // Synchronized update.
    private var syncCapture: TerminalPaneCapture?
    private var wantsSyncCapture = false

    private var pane: TerminalPane { window!.pane }
    private var session: AlacrittySession? { window?.pane.session }
    private var lines: [String] { session?.visibleLines() ?? [] }

    init(application: UnsafeMutablePointer<GtkApplication>, report: CheckReport, waiter: ConditionWaiter,
         workDirectory: String) {
        self.application = application
        self.report = report
        self.waiter = waiter
        self.workDirectory = workDirectory
    }

    // MARK: - Running

    /// Every step, ending with the pane's shell exiting and its window gone.
    func run() async {
        let started = ContinuousClock.now
        guard await step("startup", startup) else { return }
        await step("environment", environment)
        await step("grid", gridMatchesPixels)
        await step("keyboard", keyboard)
        await step("scroll shortcuts", scrollShortcuts)
        await step("focus reports", focusReports)
        await step("cursor blink", cursorBlink)
        await step("resize", resize)
        await step("styles", styles)
        await step("inline images", inlineImages)
        await step("full-screen programs", fullScreen)
        await step("synchronized updates", synchronizedUpdates)
        await step("events out", eventsOut)
        await step("palette", paletteSwitch)
        #if DEBUG
        await step("composition overlay", compositionOverlay)
        #endif
        await step("idle and frame time", idleAndFrameTime)
        await step("a closed pane's images", closedPaneImages)
        await step("closing the window", closingTheWindow)
        await step("exit", exitClosesTheWindow)
        // Whatever a failed step left open, before the pointer's window maps.
        for window in windows where !window.isDestroyed { gtk_window_destroy(window.window) }
        notes.append("the pane's steps took \(String(format: "%.1f", (ContinuousClock.now - started).milliseconds / 1000)) s")
    }

    @discardableResult
    private func step(_ name: String, _ body: () async throws -> Void) async -> Bool {
        await report.step("pane: \(name)", body)
    }

    private func expect(_ condition: Bool, _ label: String) { report.expect(condition, label) }
    private func fail(_ message: String) { report.fail(message) }

    // MARK: - Window

    private func openWindow() -> PaneWindow {
        let launch = TerminalPaneLaunch(
            workingDirectory: workDirectory,
            command: ["/bin/bash", "--noprofile", "--norc"],
            // A bare prompt the check can recognise; no history written to the
            // user's file; nothing of the user's own prompt hooks.
            environment: ["PS1": "$ ", "HISTFILE": "/dev/null", "PROMPT_COMMAND": ""]
        )
        let pane = TerminalPane(launch: launch, palette: TerminalPalette.dark)
        let windowWidget = gtk_application_window_new(application)!
        let window = PaneWindow(window: terminal_gtk_window(windowWidget)!, pane: pane)
        gtk_window_set_title(window.window, "pane-pointer-check: the pane's steps")
        gtk_window_set_child(window.window, pane.widget)
        // Sized for the default grid in the default font; the grid then fits
        // whatever GTK allocates.
        let metrics = pane.font.cellMetrics(scale: 1)
        let padding = PaneGeometry.defaultPadding
        gtk_window_set_default_size(
            window.window,
            Int32(CGFloat(Self.defaultGrid.columns) * metrics.cellWidth + padding.x * 2),
            Int32(CGFloat(Self.defaultGrid.rows) * metrics.cellHeight + padding.y * 2)
        )
        gtk_window_set_focus(window.window, pane.drawingArea)
        // Before the window maps: a user time of 0 asks an X11 window manager
        // not to give it focus.
        GObjectSignal.connect(windowWidget, "realize") {
            guard let surface = gtk_native_get_surface(OpaquePointer(windowWidget)),
                  terminal_gdk_surface_is_x11(surface) != 0
            else { return }
            gdk_x11_surface_set_user_time(surface, 0)
        }
        // Real keys never reach the shell during these steps.
        let swallow = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(swallow, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(swallow) { _, _, _ in true }
        gtk_widget_add_controller(windowWidget, swallow)
        GObjectSignal.connect(windowWidget, "destroy") { [weak window] in
            guard let window else { return }
            window.isDestroyed = true
            // Ended here, with the hang-up and the kill of its job, rather
            // than left to the session's deinit.
            window.pane.close()
            window.onDestroy?()
        }

        pane.focusOverride = false
        pane.keepsFrameGrid = true
        pane.delegate = self
        pane.eventObserver = { [weak self, weak pane] event in
            guard let self, let pane else { return }
            observe(event, from: pane)
        }
        pane.frameObserver = { [weak self] report in
            self?.frames.append(report)
            self?.waiter.poke()
        }
        pane.onViewportJumped = { [weak self] in self?.viewportJumps += 1 }
        pane.onClipboardStore = { [weak self] text in self?.clipboardStores.append(text) }
        pane.onClipboardLoad = { [weak self] request in
            self?.clipboardLoads += 1
            request.resolve(contents: "", approved: false)
        }
        gtk_widget_set_visible(windowWidget, 1)
        windows.append(window)
        return window
    }

    private func observe(_ event: AlacrittySession.Event, from pane: TerminalPane) {
        if event == .wakeup, wantsSyncCapture, pane.session?.isInSynchronizedUpdate == true {
            wantsSyncCapture = false
            pane.captureNextFrame { [weak self] capture in
                self?.syncCapture = capture
                self?.waiter.poke()
            }
        }
        waiter.poke()
    }

    // MARK: - Driving the pane

    private var display: OpaquePointer? { gtk_widget_get_display(pane.drawingArea) }

    /// The hardware keycode GDK maps `keyval` from, as a real press carries.
    private func keycode(for keyval: UInt32) -> UInt32 {
        var keys: UnsafeMutablePointer<GdkKeymapKey>?
        var count: Int32 = 0
        guard let display, gdk_display_map_keyval(display, keyval, &keys, &count) != 0, let keys
        else { return 0 }
        defer { g_free(keys) }
        return count > 0 ? keys[0].keycode : 0
    }

    /// A key press through the pane's `key-pressed` handler, with NumLock on
    /// as every key event on this machine carries it.
    @discardableResult
    private func press(_ keyval: Int32, _ modifiers: UInt32 = 0, in target: TerminalPane? = nil) -> Bool {
        let pane = target ?? self.pane
        return pane.handleKeyPress(
            keyval: UInt32(keyval), keycode: keycode(for: UInt32(keyval)),
            state: modifiers | GDKKeyTranslation.ModifierBit.numLock
        )
    }

    /// Text through the input method's commit path, then Enter as a key.
    private func type(_ command: String, in target: TerminalPane? = nil) {
        (target ?? pane).commitText(command)
        press(GDK_KEY_Return, in: target)
    }

    private let shift = GDKKeyTranslation.ModifierBit.shift
    private let control = GDKKeyTranslation.ModifierBit.control
    private let alt = GDKKeyTranslation.ModifierBit.alt
    private let meta = GDKKeyTranslation.ModifierBit.meta

    private func until(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async throws {
        try await waiter.until(what, timeout: timeout, condition)
    }

    private func atPrompt(_ session: AlacrittySession? = nil) -> Bool {
        (session ?? self.session)?.visibleLines().last { !$0.isEmpty } == "$"
    }

    private func untilPrompt() async throws {
        try await until("the prompt") { [self] in atPrompt() }
    }

    /// Whether a program other than the shell holds the terminal.
    private func childInForeground(_ session: AlacrittySession? = nil) -> Bool {
        guard let session = session ?? self.session, let shell = session.childPID,
              let foreground = session.foregroundPID
        else { return false }
        return foreground != shell
    }

    private func mode() -> TerminalInputMode {
        TerminalInputMode(rawValue: session?.mode ?? 0)
    }

    private func capture() async -> TerminalPaneCapture {
        await withCheckedContinuation { continuation in
            pane.captureNextFrame { continuation.resume(returning: $0) }
        }
    }

    /// The next frame the pane draws on its own.
    private func nextFrame(timeout: Double = 2) async throws {
        let count = frames.count
        try await until("a frame", timeout: timeout) { [self] in frames.count > count }
    }

    private func verify(_ capture: TerminalPaneCapture, _ name: String, cursorColorIsUnique: Bool = true) {
        guard let inspector = FrameInspector(capture) else { return fail("\(name): the capture has no grid") }
        let result = inspector.verifyCells(cursorColorIsUnique: cursorColorIsUnique)
        expect(
            result.problems.isEmpty,
            "\(name): pixels agree with the grid — \(result.glyphs) glyph cells, \(result.plain) empty "
                + "cells, \(result.coloured) coloured cells, cursor shape \(inspector.grid.cursorShape) at "
                + "(\(inspector.grid.cursorLine),\(inspector.grid.cursorColumn))"
                + (result.problems.isEmpty ? "" : ": " + result.problems.joined(separator: "; "))
        )
    }

    /// A measuring window, not a wait for anything: idle cost is what happens
    /// over a span of time in which nothing is supposed to happen.
    private func measure(seconds: Double) async {
        await pause(milliseconds: UInt32(seconds * 1000))
    }

    // MARK: - Steps

    private func startup() async throws {
        let started = ContinuousClock.now
        let opened = openWindow()
        window = opened
        opened.onDestroy = { [weak self] in self?.waiter.poke() }
        try await until("the shell to spawn") { [self] in session != nil || spawnFailure != nil }
        if let spawnFailure { throw CheckFailure("the shell failed to start: \(spawnFailure)") }
        try await until("the first prompt") { [self] in atPrompt() }
        let elapsed = (ContinuousClock.now - started).milliseconds
        let geometry = pane.geometry
        notes.append(
            "the pane's steps: scale \(geometry.map { Int($0.metrics.scale) } ?? 0); "
                + "grid \(geometry?.columns ?? 0)x\(geometry?.rows ?? 0); first prompt after \(Int(elapsed)) ms"
        )
        expect(session?.childPID != nil, "shell spawned, pid \(session?.childPID ?? 0)")
        let reported = session?.reportedGridSize
        expect(
            reported?.columns == geometry?.columns && reported?.rows == geometry?.rows,
            "the emulator's grid is the pane's geometry"
        )
    }

    private func environment() async throws {
        type(#"printf 'ENV<%s|%s|%s|%s|%s|%s>\n' "$TERM" "$COLORTERM" "$TERMINAL_TERM" "$TERM_PROGRAM" "$TERM_PROGRAM_VERSION" "${WINDOWID-unset}/${ALACRITTY_WINDOW_ID-unset}""#)
        let expected = "ENV<xterm-256color|truecolor|alacritty|ghostty|1.3.2-dev|unset/unset>"
        try await until(expected) { [self] in lines.contains(expected) }
        expect(true, "the launch shim's environment reached the shell: \(expected)")
        type(#"printf 'CWD<%s>\n' "$PWD""#)
        try await until("the working directory") { [self] in lines.contains { $0.hasPrefix("CWD<") } }
        let cwd = lines.first { $0.hasPrefix("CWD<") } ?? ""
        let resolved = URL(fileURLWithPath: workDirectory).resolvingSymlinksInPath().path
        expect(cwd == "CWD<\(workDirectory)>" || cwd == "CWD<\(resolved)>", "the shell started in the requested directory: \(cwd)")
        try await untilPrompt()
    }

    private func gridMatchesPixels() async throws {
        type("clear")
        try await until("a cleared screen") { [self] in lines.first == "$" }
        type("printf 'GRID-%s %s\\n' alpha 'The quick brown fox jumps over the lazy dog 0123456789 ()[]{}<>'")
        try await until("the grid text") { [self] in lines.contains { $0.hasPrefix("GRID-alpha The quick") } }
        try await untilPrompt()

        let unfocused = await capture()
        verify(unfocused, "unfocused")
        expect(unfocused.grid?.cursorShape == 3, "an unfocused pane draws its block cursor hollow")
        if let grid = unfocused.grid, let anchor = session?.compositionAnchor() {
            expect(
                grid.cursorLine == anchor.line && grid.cursorColumn == anchor.column && grid.cursorColumn == 2,
                "the cursor sits after the prompt, where the composition anchor is (\(anchor.line),\(anchor.column))"
            )
        }

        pane.focusOverride = true
        // Typing restarts the blink with the cursor shown, so the capture is
        // of a visible cursor whatever phase the blink was in.
        pane.commitText(" ")
        press(GDK_KEY_BackSpace)
        let focused = await capture()
        verify(focused, "focused")
        expect(focused.grid?.cursorShape == 0, "a focused pane draws a solid block")
        pane.focusOverride = false
    }

    private func keyboard() async throws {
        // Enter.
        pane.commitText("echo KEY-$((6*7))")
        expect(press(GDK_KEY_Return), "Enter is handled by the pane")
        try await until("KEY-42") { [self] in lines.contains("KEY-42") }
        expect(true, "committed text and Enter reached the shell")
        try await untilPrompt()

        // A release goes to the input method only when its press would have:
        // a Super combination is the desktop's, not the composition's.
        expect(
            !pane.handleKeyRelease(state: GDKKeyTranslation.ModifierBit.superKey),
            "a Super combination's release is kept from the input method, as its press is"
        )
        expect(pane.handleKeyRelease(state: 0), "a plain release is offered to the input method")

        // Ctrl+C interrupts a running program.
        type("printf 'SLEEP-%s\\n' start; sleep 30")
        // Exec'd, not only forked, or the Ctrl+C is lost (`ProcessProbe.name`).
        try await until("sleep in the foreground") { [self] in
            lines.contains("SLEEP-start") && childInForeground()
                && session?.foregroundPID.flatMap(ProcessProbe.name(of:)) == "sleep"
        }
        let sleepPID = session?.foregroundPID
        expect(press(GDK_KEY_c, control), "Ctrl+C is handled")
        try await untilPrompt()
        type("echo RC-$?")
        try await until("the exit status") { [self] in lines.contains { $0.hasPrefix("RC-") } }
        expect(lines.contains("RC-130"), "Ctrl+C interrupted sleep (status \(lines.first { $0.hasPrefix("RC-") } ?? "?"))")
        if let sleepPID {
            expect(await ProcessProbe.waitForExit(sleepPID, timeout: 3, waiter: waiter), "sleep (pid \(sleepPID)) is gone")
        }
        try await untilPrompt()

        // Arrows in normal mode, Alt, and Alt arriving as Alt+Meta.
        type("cat -v")
        try await until("cat in the foreground") { [self] in childInForeground() }
        press(GDK_KEY_Up)
        expect(press(GDK_KEY_x, alt), "Alt+x is sent without the input method")
        press(GDK_KEY_y, alt | meta)
        press(GDK_KEY_Return)
        try await until("cat's echo") { [self] in lines.filter { $0 == "^[[A^[x^[y" }.count >= 2 }
        expect(true, "Up is CSI A in normal mode; Alt+x and Alt+Meta+y are ESC-prefixed")
        press(GDK_KEY_d, control)
        try await untilPrompt()

        // Arrows in application cursor mode.
        type("printf '\\033[?1h'; cat -v")
        try await until("cat in application cursor mode") { [self] in
            childInForeground() && mode().contains(.applicationCursor)
        }
        press(GDK_KEY_Up)
        press(GDK_KEY_Return)
        try await until("cat's echo") { [self] in lines.filter { $0 == "^[OA" }.count >= 2 }
        expect(true, "Up is SS3 A in application cursor mode")
        press(GDK_KEY_d, control)
        try await untilPrompt()
        type("printf '\\033[?1l'")
        try await until("normal cursor mode") { [self] in !mode().contains(.applicationCursor) && atPrompt() }

        // The clipboard shortcuts call their closures and nothing else: on a
        // cleared screen, so the ^C the interrupted sleep left cannot count.
        type("clear")
        try await until("a cleared screen") { [self] in lines.first == "$" }
        var copies = 0
        var pastes = 0
        let (copyAction, pasteAction) = (pane.copyAction, pane.pasteAction)
        pane.copyAction = { copies += 1 }
        pane.pasteAction = { pastes += 1 }
        expect(press(GDK_KEY_c, alt) && copies == 1, "Alt+C calls the copy action")
        expect(press(GDK_KEY_C, alt) && copies == 2, "Alt+C with CapsLock is the same shortcut")
        expect(press(GDK_KEY_v, alt) && pastes == 1, "Alt+V calls the paste action")
        pane.copyAction = copyAction
        pane.pasteAction = pasteAction
        type("echo AFTER-SHORTCUTS")
        try await until("the line after the shortcuts") { [self] in lines.contains("AFTER-SHORTCUTS") }
        expect(!lines.contains { $0.contains("\u{3}") || $0.contains("^C") || $0.contains("^V") },
               "the shortcuts sent nothing to the shell")
        try await untilPrompt()
    }

    private func scrollShortcuts() async throws {
        guard let session else { throw CheckFailure("no session") }
        type("seq -f 'LINE-%g' 1 300")
        try await until("300 lines") { [self] in lines.contains("LINE-300") && atPrompt() }
        let rows = pane.geometry?.rows ?? 0
        let jumps = viewportJumps
        expect(session.displayOffset == 0, "the view starts at the live bottom")

        expect(press(GDK_KEY_Page_Up, alt), "Alt+PageUp is a shortcut")
        try await until("a frame scrolled back a page") { [self] in frames.last?.displayOffset == rows }
        expect(session.displayOffset == rows, "Alt+PageUp scrolled back one page (\(rows) rows)")
        let scrolled = await capture()
        verify(scrolled, "scrolled back")
        expect(scrolled.grid?.displayOffset == rows, "the drawn grid is the scrolled-back one")

        press(GDK_KEY_Page_Down, alt)
        expect(session.displayOffset == 0, "Alt+PageDown scrolled forward a page")
        press(GDK_KEY_Home, alt)
        let history = session.scrollbackLineCount
        expect(history > 0 && session.displayOffset == history, "Alt+Home went to the top (\(session.displayOffset) of \(history))")
        try await until("a frame at the top") { [self] in frames.last?.displayOffset == history }
        press(GDK_KEY_End, alt)
        expect(session.displayOffset == 0, "Alt+End came back to the live bottom")
        expect(viewportJumps == jumps + 4, "each jump told the pointer layer (\(viewportJumps - jumps))")

        press(GDK_KEY_Page_Up, alt)
        pane.commitText("x")
        expect(session.displayOffset == 0, "typing returns the view to the live bottom")
        expect(viewportJumps == jumps + 6, "and tells the pointer layer, as a jump (\(viewportJumps - jumps - 5))")
        press(GDK_KEY_BackSpace)
        try await until("a frame at the bottom") { [self] in frames.last?.displayOffset == 0 }
    }

    private func focusReports() async throws {
        pane.focusOverride = true
        type("printf '\\033[?1004h'; cat -v")
        try await until("focus reporting on") { [self] in childInForeground() && mode().contains(.focusReporting) }
        try await until("the focus-in report") { [self] in lines.joined().contains("^[[I") }
        expect(true, "a program enabling focus reports hears the current focus at once")
        pane.focusOverride = false
        try await until("the focus-out report") { [self] in lines.joined().contains("^[[I^[[O") }
        pane.focusOverride = true
        try await until("the second focus-in report") { [self] in lines.joined().contains("^[[I^[[O^[[I") }
        pane.focusOverride = true
        expect(!lines.joined().contains("^[[I^[[O^[[I^[[I"), "focus is reported once per change")
        press(GDK_KEY_Return)
        press(GDK_KEY_d, control)
        try await untilPrompt()
        type("printf '\\033[?1004l'")
        try await until("focus reporting off") { [self] in !mode().contains(.focusReporting) && atPrompt() }
        expect(true, "focus reports in and out")
    }

    private func cursorBlink() async throws {
        pane.focusOverride = true
        type("clear")
        try await until("a cleared screen") { [self] in lines.first == "$" }
        // Wait for the blink to hide the cursor, then show it again, judging
        // each phase from the pixels of the frame the blink itself drew.
        var hidden: TerminalPaneCapture?
        var shownAgain: TerminalPaneCapture?
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline, shownAgain == nil {
            try await nextFrame()
            let frame = await capture()
            if hidden == nil, frame.grid?.cursorLine == -1 { hidden = frame }
            if hidden != nil, (frame.grid?.cursorLine ?? -1) >= 0 { shownAgain = frame }
        }
        guard let hidden, let shownAgain, let grid = shownAgain.grid else {
            throw CheckFailure("the cursor did not blink off and on within 3 s")
        }
        let inspector = FrameInspector(hidden)
        let cursorPixels = inspector?.pixels(line: grid.cursorLine, column: grid.cursorColumn)
            .filter { FrameInspector.distance($0, grid.cursorColor) <= 24 }.count ?? -1
        expect(cursorPixels == 0, "the hidden phase draws no cursor at (\(grid.cursorLine),\(grid.cursorColumn))")
        verify(shownAgain, "the shown phase")
        pane.focusOverride = false
        try await nextFrame()
        let unfocused = await capture()
        expect(unfocused.grid?.cursorLine == grid.cursorLine && unfocused.grid?.cursorShape == 3,
               "losing focus stops the blink with the cursor shown, hollow")
    }

    private func resize() async throws {
        guard let window, let before = pane.geometry else { throw CheckFailure("no geometry") }
        // The default size, not the widget's: the widget's size includes
        // the client-side decoration's margins, which setting it back would
        // add a second time.
        var width: Int32 = 0
        var height: Int32 = 0
        gtk_window_get_default_size(window.window, &width, &height)

        for (step, size) in [("larger", (width + 160, height + 102)), ("back", (width, height))] {
            let previous = pane.geometry
            gtk_window_set_default_size(window.window, size.0, size.1)
            try await until("the pane to be \(step)", timeout: 3) { [self] in
                pane.geometry != previous && pane.geometry?.columns != previous?.columns
            }
            guard let geometry = pane.geometry else { continue }
            type("stty size")
            let expected = "\(geometry.rows) \(geometry.columns)"
            try await until("stty to report \(expected)") { [self] in lines.contains(expected) }
            expect(true, "resized \(step): stty size is \(expected), the pane's grid")
            try await untilPrompt()
            let frame = await capture()
            verify(frame, "after resizing \(step)")
        }
        expect(pane.geometry?.columns == before.columns && pane.geometry?.rows == before.rows,
               "the grid is back to \(before.columns)x\(before.rows)")
    }

    private func styles() async throws {
        let script = [
            "WIDE:\\344\\270\\255\\346\\226\\207|",
            "COMB:e\\314\\201|e|",
            "EMOJI:\\360\\237\\230\\200|",
            "BOLD:\\033[1mMM\\033[0mMM",
            "ITAL:\\033[3mI\\033[0m I",
            "UNDR:\\033[4mUU\\033[0mUU",
            "INVR:\\033[7mII\\033[0mII",
            "C256:\\033[48;5;196m  \\033[0m\\033[38;5;46mGG\\033[0m",
            "TRUE:\\033[48;2;10;200;30m  \\033[0m\\033[38;2;250;100;5m\\342\\226\\210\\342\\226\\210\\033[0m",
        ].joined(separator: "\\n")
        type("clear; printf '\(script)\\n'")
        try await until("the styled lines") { [self] in lines.contains { $0.hasPrefix("TRUE:") } && atPrompt() }
        let frame = await capture()
        verify(frame, "styles")
        guard let inspector = FrameInspector(frame) else { return }
        let grid = inspector.grid
        let palette = pane.palette

        if let wide = inspector.locate("中", inLineStartingWith: "WIDE:") {
            expect(grid[wide.line, wide.column].has(TERMINAL_CELL_WIDE), "中 is a wide cell")
            let left = inspector.inkCount(line: wide.line, column: wide.column)
            let right = inspector.inkCount(line: wide.line, column: wide.column + 1)
            expect(left > 0 && right > 0, "中 has ink in both of its cells (\(left), \(right) px)")
        } else { fail("中 not found in the grid") }

        if let combined = inspector.locate("e\u{301}", inLineStartingWith: "COMB:"),
           let plain = inspector.locate("|e|", inLineStartingWith: "COMB:") {
            let cell = grid[combined.line, combined.column]
            expect(cell.cluster == "e\u{301}", "e + U+0301 is one cell holding the cluster")
            let accented = inspector.inkWeight(line: combined.line, column: combined.column)
            let bare = inspector.inkWeight(line: plain.line, column: plain.column + 1)
            expect(Double(accented) > Double(bare) * 1.1, "the accent adds ink over a plain e (\(accented) vs \(bare))")
        } else { fail("the combining sequence was not found") }

        if let emoji = inspector.locate("😀", inLineStartingWith: "EMOJI:") {
            expect(grid[emoji.line, emoji.column].has(TERMINAL_CELL_WIDE), "the emoji is a wide cell")
            expect(inspector.hasOwnColour(line: emoji.line, column: emoji.column, columns: 2),
                   "the emoji is drawn in its own colours")
        } else { fail("the emoji was not found") }

        if let bold = inspector.locate("MM", inLineStartingWith: "BOLD:") {
            let heavy = inspector.inkWeight(line: bold.line, column: bold.column)
            let regular = inspector.inkWeight(line: bold.line, column: bold.column + 2)
            expect(Double(heavy) > Double(regular) * 1.05, "bold M carries more ink than regular M (\(heavy) vs \(regular))")
        }
        // I, not l: JetBrains Mono's l has a foot that curves right, which
        // drags the lower half's ink right whatever the slant.
        if let italic = inspector.locate("I I", inLineStartingWith: "ITAL:") {
            // Spaced apart: the lean is measured half a cell either side, to
            // catch a slanted glyph's overhang, and must not catch a neighbour.
            let slanted = inspector.inkLean(line: italic.line, column: italic.column)
            let upright = inspector.inkLean(line: italic.line, column: italic.column + 2)
            expect(slanted > upright + 0.5 * Double(frame.scale),
                   String(format: "italic I leans right (%.2f px vs %.2f px)", slanted, upright))
        }
        if let underline = inspector.locate("UU", inLineStartingWith: "UNDR:") {
            expect(inspector.hasUnderline(line: underline.line, column: underline.column)
                && !inspector.hasUnderline(line: underline.line, column: underline.column + 2),
                   "underlined U has a full-width line and plain U none")
        }
        if let inverse = inspector.locate("II", inLineStartingWith: "INVR:") {
            let rect = frame.pixelRect(line: inverse.line, column: inverse.column)
            let corner = frame.pixel(x: rect.x, y: rect.y) ?? 0
            expect(FrameInspector.distance(corner, palette.foreground) <= 2,
                   String(format: "inverse video swaps the background to the foreground (#%06x)", corner))
        }
        if let line = (0..<grid.rows).first(where: { grid.text(line: $0).hasPrefix("C256:") }) {
            let rect = frame.pixelRect(line: line, column: 5)
            let corner = frame.pixel(x: rect.x, y: rect.y) ?? 0
            let red = TerminalPalette.color(196, in: palette)
            expect(FrameInspector.distance(corner, red) <= 2, String(format: "256-colour background 196 is #%06x (#%06x)", red, corner))
            let green = TerminalPalette.color(46, in: palette)
            let greenInk = inspector.pixels(line: line, column: 7, columns: 2).filter { FrameInspector.distance($0, green) <= 40 }.count
            expect(greenInk > 0, String(format: "256-colour foreground 46 draws in #%06x (%d px)", green, greenInk))
        }
        if let line = (0..<grid.rows).first(where: { grid.text(line: $0).hasPrefix("TRUE:") }) {
            let rect = frame.pixelRect(line: line, column: 5)
            let corner = frame.pixel(x: rect.x, y: rect.y) ?? 0
            expect(FrameInspector.distance(corner, 0x0ac81e) <= 2, String(format: "truecolour background is #0ac81e (#%06x)", corner))
            let block = frame.pixelRect(line: line, column: 7)
            let centre = frame.pixel(x: block.x + block.width / 2, y: block.y + block.height / 2) ?? 0
            expect(FrameInspector.distance(centre, 0xfa6405) <= 2, String(format: "truecolour █ is #fa6405 (#%06x)", centre))
        }
    }

    /// A 2×2 RGBA image sent with the Kitty graphics protocol, by direct
    /// transmission, stretched over 4×2 cells: drawn over the text where the
    /// cursor was, gone when deleted with not a pixel left, moved with the
    /// text when scrolled back, and resized with the font.
    private func inlineImages() async throws {
        guard let session else { throw CheckFailure("no session") }
        // Red, green / blue, white, all opaque. Each quadrant is its pure
        // colour within a quarter of the image from each corner, linear
        // filtering or not.
        let quadrants: [(Double, Double, UInt32, String)] = [
            (0.125, 0.125, 0xff0000, "red"), (0.875, 0.125, 0x00ff00, "green"),
            (0.125, 0.875, 0x0000ff, "blue"), (0.875, 0.875, 0xffffff, "white"),
        ]
        let pixels: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255]
        let payload = Data(pixels).base64EncodedString()
        // q=2: the bridge answers nothing, so no reply reaches the shell as
        // typed input.
        let show = #"printf '\033_Ga=T,f=32,s=2,v=2,c=4,r=2,q=2;\#(payload)\033\\'; printf '\nIMG-%s\n' SHOWN"#
        let placements = { () -> [(row: Int, column: Int, columns: Int, rows: Int)] in
            session.withKittySnapshot { snapshot in
                guard let list = snapshot.placements else { return [] }
                return UnsafeBufferPointer(start: list, count: snapshot.placements_len).map {
                    (Int($0.viewport_row), Int($0.column), Int($0.display_columns), Int($0.display_rows))
                }
            } ?? []
        }
        // The image is decoded off the main thread: the frame that places it
        // draws the cells beneath, and the decode's end asks for the frame
        // that draws it. Judged once that frame is drawn.
        func untilDrawn(_ label: String) async throws {
            try await until("\(label): the image decoded and drawn") { [self] in
                pane.drawnImageCount > 0 && pane.pendingImageCount == 0
            }
        }
        func judge(_ frame: TerminalPaneCapture, _ label: String) {
            guard let placement = placements().first else { return fail("\(label): the bridge shows no image") }
            let rect = frame.pixelRect(line: placement.row, column: placement.column, columns: placement.columns)
            let height = rect.height * placement.rows
            for (x, y, colour, name) in quadrants {
                let pixel = frame.pixel(
                    x: rect.x + Int(Double(rect.width) * x), y: rect.y + Int(Double(height) * y)) ?? 0
                expect(FrameInspector.distance(pixel, colour) <= 2,
                       String(format: "\(label): the image's \(name) quadrant is drawn (#%06x)", pixel))
            }
        }

        type("clear")
        try await until("a cleared screen") { [self] in lines.first == "$" }
        type(show)
        try await until("the image to be placed") { [self] in lines.contains("IMG-SHOWN") && atPrompt() }
        let placed = placements()
        expect(placed.count == 1 && placed.first?.columns == 4 && placed.first?.rows == 2 && placed.first?.column == 0,
               "the bridge holds one 4x2-cell placement at the cursor's column: \(placed)")
        try await untilDrawn("placed")
        judge(await capture(), "placed")

        type(#"printf '\033_Ga=d,d=A,q=2\033\\'; printf 'IMG-%s\n' DELETED"#)
        try await until("the image to be deleted") { [self] in lines.contains("IMG-DELETED") && atPrompt() }
        expect(placements().isEmpty, "the delete command left the bridge no placement")
        let deleted = await capture()
        // Every cell's pixels match its cell again: none of the image is left.
        verify(deleted, "after deleting the image")

        type("clear")
        try await until("a cleared screen") { [self] in lines.first == "$" }
        type(show)
        try await until("the image to be placed again") { [self] in lines.contains("IMG-SHOWN") && atPrompt() }
        let rows = pane.geometry?.rows ?? 0
        type("seq -f 'IMGLINE-%g' 1 \(rows + 5)")
        try await until("the image to scroll away") { [self] in lines.contains("IMGLINE-\(rows + 5)") && atPrompt() }
        expect(placements().isEmpty, "scrolled out of the viewport, the image is not drawn")
        verify(await capture(), "with the image scrolled away")
        press(GDK_KEY_Home, alt)
        let history = session.scrollbackLineCount
        try await until("a frame at the top") { [self] in frames.last?.displayOffset == history }
        try await untilDrawn("scrolled back")
        let scrolledBack = await capture()
        expect(placements().first.map { $0.row >= 0 } == true,
               "scrolled back, the image is in view again at row \(placements().first?.row ?? -1)")
        judge(scrolledBack, "scrolled back")

        // A larger font: the image keeps its cells, so it grows with them.
        let font = pane.font
        let before = pane.geometry?.metrics.cellWidth
        pane.font = PaneFont(family: font.family, size: font.size + 4)
        try await until("a frame at the larger font") { [self] in
            pane.geometry?.metrics.cellWidth != before && frames.last?.displayOffset == session.displayOffset
        }
        try await untilDrawn("larger font")
        judge(await capture(), "larger font")
        pane.font = font
        press(GDK_KEY_End, alt)
        type("printf '\\033_Ga=d,d=A,q=2\\033\\\\'; clear")
        try await until("the images gone and the screen cleared") { [self] in
            lines.first == "$" && placements().isEmpty && session.displayOffset == 0
        }
    }

    private func fullScreen() async throws {
        type("seq -f 'PAGE-%g' 1 500 > pages.txt; less pages.txt")
        try await until("less on the alternate screen") { [self] in
            mode().contains(.alternateScreen) && lines.first == "PAGE-1"
        }
        expect(session?.hasScrollback == false, "the alternate screen has no scrollback")
        verify(await capture(), "less", cursorColorIsUnique: false)
        press(GDK_KEY_Page_Down)
        try await until("less to page down") { [self] in lines.first != "PAGE-1" && lines.first?.hasPrefix("PAGE-") == true }
        expect(true, "PageDown reached less (now at \(lines.first ?? "?"))")
        pane.commitText("q")
        try await until("less to quit") { [self] in !mode().contains(.alternateScreen) && atPrompt() }
        expect(lines.contains { $0.contains("less pages.txt") }, "leaving the alternate screen restored the shell's screen")

        type("vim -u NONE -N -i NONE -n")
        try await until("vim on the alternate screen") { [self] in
            mode().contains(.alternateScreen) && lines.filter { $0 == "~" }.count > 3
        }
        verify(await capture(), "vim", cursorColorIsUnique: false)
        pane.commitText("iVIM-TEXT")
        press(GDK_KEY_Escape)
        try await until("vim to show the typed text") { [self] in lines.first == "VIM-TEXT" }
        pane.commitText(":q!")
        press(GDK_KEY_Return)
        try await until("vim to quit") { [self] in !mode().contains(.alternateScreen) && atPrompt() }
        expect(true, "vim took text, Escape and a command, and left the alternate screen")
    }

    private func synchronizedUpdates() async throws {
        // An update the program closes in time: no frame may show its first
        // half alone, and a frame GTK forces meanwhile repeats the last one.
        let firstFrame = frames.count
        syncCapture = nil
        wantsSyncCapture = true
        type("printf '\\033[?2026hSYNC-%s' A; sleep 0.1; printf 'SYNC-%s\\033[?2026l\\n' B")
        try await until("the completed update") { [self] in lines.contains("SYNC-ASYNC-B") }
        try await until("a frame showing it") { [self] in
            frames.last?.grid.map { grid in (0..<grid.rows).contains { grid.text(line: $0) == "SYNC-ASYNC-B" } } == true
        }
        let torn = frames[firstFrame...].filter { frame in
            guard let grid = frame.grid else { return false }
            return (0..<grid.rows).contains { grid.text(line: $0).hasPrefix("SYNC-A") && !grid.text(line: $0).contains("SYNC-B") }
        }
        expect(torn.isEmpty, "no frame showed the update half done (\(frames.count - firstFrame) frames)")
        if let syncCapture {
            let shown = syncCapture.grid.map { grid in (0..<grid.rows).contains { grid.text(line: $0).contains("SYNC-A") } } ?? true
            expect(syncCapture.wasHeldForSynchronizedUpdate && !shown,
                   "a frame forced mid-update repeated the previous screen")
        } else {
            fail("no wakeup arrived while the update was open")
        }
        try await untilPrompt()

        // An update left open: the bridge expires it, and the pane's retry
        // draws it although no more output comes.
        let retries = pane.statistics.synchronizedUpdateRetries
        type("printf '\\033[?2026hOPEN-%s' sync; sleep 3")
        try await until("the expired update on screen", timeout: 2) { [self] in
            frames.last?.grid.map { grid in (0..<grid.rows).contains { grid.text(line: $0).hasPrefix("OPEN-sync") } } == true
        }
        expect(pane.statistics.synchronizedUpdateRetries > retries,
               "the retry drew an update the program left open (\(pane.statistics.synchronizedUpdateRetries - retries) retries)")
        press(GDK_KEY_c, control)
        try await untilPrompt()
    }

    private func eventsOut() async throws {
        type("printf '\\033]0;TITLE-%s\\007' check")
        try await until("the window title") { [self] in window?.title == "TITLE-check" }
        expect(titles.last == "TITLE-check", "OSC 0 retitles the window")

        let bellsBefore = bells
        type("printf '\\007'")
        try await until("the bell") { [self] in bells > bellsBefore }
        expect(true, "BEL reaches the window (silenced for the check)")

        type(#"printf '\033]7;file://%s%s\033\\' "$(hostname)" "$PWD""#)
        try await until("a local OSC 7") { [self] in directories.contains { $0.host != nil && $0.isLocal } }
        let local = directories.last { $0.host != nil && $0.isLocal }
        expect(local?.path.hasPrefix("/") == true, "OSC 7 naming this host is local: \(local?.path ?? "")")

        // Inside ssh — a copy of sleep named ssh holds the foreground while a
        // background job reports for the far end — another host is remote,
        // and the shell's own directory comes back once ssh ends.
        type("cp /bin/sleep ./ssh")
        try await untilPrompt()
        // The far end also claims this machine's own name, as a hostile
        // server can, to have its path taken as one here.
        type(#"(sleep 0.5; printf '\033]7;file://far.example/srv/remote\033\\'; sleep 0.3; printf '\033]7;file://%s/srv/claimed\033\\' "$(hostname)") & ./ssh 2.5"#)
        try await until("an OSC 7 from inside ssh") { [self] in directories.contains { $0.host == "far.example" } }
        let remote = directories.last { $0.host == "far.example" }
        expect(remote?.isLocal == false && remote?.path == "/srv/remote", "OSC 7 from inside ssh naming another host is remote")
        try await until("an OSC 7 from inside ssh naming this machine") { [self] in
            directories.contains { $0.path == "/srv/claimed" }
        }
        let claimed = directories.last { $0.path == "/srv/claimed" }
        expect(claimed?.isLocal == false, "and so is one naming this machine: inside ssh no name is believed")
        // The poll that notices ssh ending runs only while focused.
        pane.focusOverride = true
        try await until("the local directory back after ssh", timeout: 6) { [self] in
            directories.last.map { $0.isLocal && $0.path == local?.path } == true
        }
        expect(true, "when ssh ends the shell's own directory is reported again")
        pane.focusOverride = false
        try await untilPrompt()

        // Outside ssh, a name that is not this machine's is still this
        // machine, renamed since the shell started — as on macOS.
        type(#"printf '\033]7;file://elsewhere.example/srv/x\033\\'"#)
        try await until("an OSC 7 naming another host") { [self] in directories.contains { $0.host == "elsewhere.example" } }
        let renamed = directories.last { $0.host == "elsewhere.example" }
        expect(renamed?.isLocal == true && renamed?.path == "/srv/x", "outside ssh, OSC 7 naming another host is local")

        type("printf '\\033]9;NOTE-%s\\007' check")
        try await until("the notification") { [self] in notifications.contains("NOTE-check") }
        expect(true, "OSC 9 asks for a notification (not posted during the check)")

        type("printf '\\033]9;4;1;40\\007'")
        try await until("the progress report") { [self] in progressReports.contains("set 40") }
        expect(true, "OSC 9;4 reports progress")

        let marks = shellEvents.count
        type("printf '\\033]133;A\\007\\033]133;B\\007\\033]133;C\\007\\033]133;D;7\\007'")
        try await until("four shell-integration marks") { [self] in shellEvents.count >= marks + 4 }
        expect(Array(shellEvents[marks..<(marks + 4)]) == [.promptStart, .commandStart, .commandExecuting, .commandFinished(exitCode: 7)],
               "OSC 133 marks arrive in order with the exit code")

        type("printf '\\033]22;%s\\007' pointer")
        try await until("the pointer shape") { [self] in pane.pointerShapeName == "pointer" }
        type("printf '\\033]22;%s\\007' no-such-shape")
        type("printf '\\033]22;%s\\007' text")
        try await until("the pointer shape back") { [self] in pane.pointerShapeName == "text" }
        expect(true, "OSC 22 names the pointer shape; an unknown name is ignored")

        type(#"printf '\033]52;c;%s\007' "$(printf 'CLIP-%s' check | base64)""#)
        try await until("the OSC 52 store") { [self] in clipboardStores.contains("CLIP-check") }
        type(#"printf '\033]52;c;?\007'"#)
        try await until("the OSC 52 load request") { [self] in clipboardLoads > 0 }
        expect(true, "OSC 52 store and load reach the clipboard handler (refused, never the real clipboard)")
        try await untilPrompt()
    }

    /// The switch a window makes when the system goes light or dark.
    private func paletteSwitch() async throws {
        type("clear")
        try await until("a cleared screen") { [self] in lines.first == "$" }
        let dark = pane.palette
        pane.palette = TerminalPalette.light
        let light = await capture()
        verify(light, "light palette", cursorColorIsUnique: false)
        expect(light.pixel(x: 1, y: 1) == TerminalPalette.light.background && light.grid?.background == 0xffffff,
               "the light palette repaints the background white")
        pane.palette = dark
        let back = await capture()
        expect(back.pixel(x: 1, y: 1) == dark.background, "and back to the dark palette")
    }

    #if DEBUG
    /// Where an input method's composition shows. A real input method cannot
    /// be driven from here; this sets the composition as one would.
    private func compositionOverlay() async throws {
        guard let geometry = pane.geometry, let anchor = session?.compositionAnchor() else {
            throw CheckFailure("no geometry or anchor")
        }
        let cell = geometry.origin(line: anchor.line, column: anchor.column)
        let short = pane.automationCompose("にほんご")
        expect(pane.isComposing, "a composition makes the pane composing")
        // Four ideographs in the fallback font at the terminal's size: far
        // wider than one cell, narrower than the pane.
        expect(short.map { $0.minX == cell.x && $0.minY == cell.y && $0.width > geometry.metrics.cellWidth * 4 } == true,
               "the composition sits at the anchor cell (\(anchor.line),\(anchor.column)): \(short.map { "\($0)" } ?? "hidden")")
        expect(pane.automationCursorLocation?.minX == cell.x && pane.automationCursorLocation?.minY == cell.y,
               "the input method is told the composition's place for its candidate window")
        // Placed again with nothing changed — every frame does this — the
        // composition and the candidate window stay where they are.
        let again = pane.automationCompose("にほんご")
        expect(again == short && pane.automationCursorLocation?.minX == cell.x,
               "placing the same composition again leaves it in place: \(again.map { "\($0)" } ?? "hidden")")
        let long = pane.automationCompose(String(repeating: "長い入力", count: 40))
        let usable = geometry.viewSize.width - geometry.padding.x * 2
        expect(long.map { $0.minX == geometry.padding.x && $0.width == usable } == true,
               "a composition wider than the pane fills it from the left padding: \(long.map { "\($0)" } ?? "hidden")")
        expect(pane.automationCompose("") == nil && !pane.isComposing, "an empty composition hides the overlay")

        // Every key belongs to the composition, as marked text does on macOS:
        // with no input method here to take them, Up and Enter must be
        // dropped, not sent to the program under the candidate window.
        type("clear; cat -v")
        try await until("cat in the foreground on a cleared screen") { [self] in
            childInForeground() && lines.allSatisfy(\.isEmpty)
        }
        _ = pane.automationCompose("にほんご")
        expect(press(GDK_KEY_Up) && press(GDK_KEY_Return), "Up and Enter during a composition are the pane's")
        _ = pane.automationCompose("")
        pane.commitText("COMPOSED")
        press(GDK_KEY_Return)
        try await until("cat's echo") { [self] in lines.filter { $0 == "COMPOSED" }.count == 2 }
        expect(Array(lines.prefix(2)) == ["COMPOSED", "COMPOSED"],
               "nothing typed during the composition reached cat: \(Array(lines.prefix(3)))")
        press(GDK_KEY_d, control)
        try await untilPrompt()
    }
    #endif

    private func idleAndFrameTime() async throws {
        // vim's exit sequence includes CSI ? 12 l, which stops the cursor
        // blinking — as in xterm, it stays stopped. Turn it back on.
        type("clear; printf '\\033[?12h'")
        try await until("a cleared screen") { [self] in lines.first == "$" }
        try await until("a blinking cursor again") { [self] in
            session?.withSnapshot { $0.cursor_blinking } == true
        }

        // Idle cost is what the pane asks for. GTK may also redraw the area
        // of its own accord — after a resize — which is counted
        // apart: the pane cannot prevent it and does nothing extra for it.
        pane.focusOverride = false
        try await nextFrame()
        // Earlier steps leave focus changes in flight, and the pane draws a
        // frame for each. Idle is measured from the moment they have all
        // landed, which a pane that never stops drawing never reaches.
        var settledFrames = requestedFrames
        var settledAt = ContinuousClock.now
        try await until("the pane to stop asking for frames") { [self] in
            if requestedFrames != settledFrames {
                settledFrames = requestedFrames
                settledAt = .now
            }
            return ContinuousClock.now - settledAt > .milliseconds(300)
        }
        var requestedBefore = requestedFrames
        var unrequestedBefore = pane.statistics.framesDrawnUnrequested
        var cpuBefore = processCPUTime()
        await measure(seconds: 2)
        let unfocusedFrames = requestedFrames - requestedBefore
        let unfocusedGTK = pane.statistics.framesDrawnUnrequested - unrequestedBefore
        let unfocusedCPU = (processCPUTime() - cpuBefore).milliseconds
        expect(unfocusedFrames == 0, "an unfocused idle pane asks for no frame (\(unfocusedFrames) in 2 s)")

        pane.focusOverride = true
        try await nextFrame()
        requestedBefore = requestedFrames
        unrequestedBefore = pane.statistics.framesDrawnUnrequested
        cpuBefore = processCPUTime()
        await measure(seconds: 2)
        let focusedFrames = requestedFrames - requestedBefore
        let focusedGTK = pane.statistics.framesDrawnUnrequested - unrequestedBefore
        let focusedCPU = (processCPUTime() - cpuBefore).milliseconds
        expect((3...5).contains(focusedFrames), "a focused idle pane asks only for the blink (\(focusedFrames) frames in 2 s)")
        notes.append(String(
            format: "idle over 2 s: unfocused %d frames asked for, %d drawn by GTK unasked, %.1f ms CPU; "
                + "focused %d frames asked for (the blink), %d unasked, %.1f ms CPU",
            unfocusedFrames, unfocusedGTK, unfocusedCPU, focusedFrames, focusedGTK, focusedCPU
        ))
        pane.focusOverride = false

        let built = frames.compactMap { report -> Double? in
            if case .built = report.kind { return report.cpuTime.milliseconds }
            return nil
        }.sorted()
        let full = frames.compactMap { report -> Double? in
            if case .built(rebuiltRows: nil) = report.kind { return report.cpuTime.milliseconds }
            return nil
        }.sorted()
        func describe(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "none" }
            return String(
                format: "median %.2f ms, p95 %.2f ms, max %.2f ms (n=%d)",
                values[values.count / 2], values[min(values.count - 1, values.count * 95 / 100)],
                values.last!, values.count
            )
        }
        notes.append("frame CPU time, all built frames: \(describe(built))")
        notes.append("frame CPU time, full rebuilds: \(describe(full))")
        notes.append("frames drawn: \(pane.statistics.framesDrawn), held for synchronized updates: "
            + "\(pane.statistics.framesHeldForSynchronizedUpdate), wakeups without damage: "
            + "\(pane.statistics.wakeupsWithoutDamage)")
        if let median = built.dropLast(built.count / 2).last {
            expect(median < 8, String(format: "median frame CPU time under 8 ms (%.2f ms)", median))
        }
    }

    /// A pane its owner closes while its widget stays — a dead terminal's
    /// tab left open — keeps none of the process's image budget: its Kitty
    /// textures are deleted with its session, though its GL context lives.
    private func closedPaneImages() async throws {
        let other = openWindow()
        var destroyed = false
        other.onDestroy = { [weak self] in
            destroyed = true
            self?.waiter.poke()
        }
        try await until("the other window's prompt") { [self] in other.pane.session.map { atPrompt($0) } ?? false }
        let payload = Data([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255]).base64EncodedString()
        type(#"printf '\033_Ga=T,f=32,s=2,v=2,c=4,r=2,q=2;\#(payload)\033\\'; printf '\nIMG-%s\n' SHOWN"#, in: other.pane)
        try await until("the other pane's image drawn") {
            other.pane.drawnImageCount > 0 && other.pane.pendingImageCount == 0
        }
        expect(other.pane.imageTextureBytes == 16, "the image is a 16-byte texture (\(other.pane.imageTextureBytes))")
        other.pane.close()
        expect(
            other.pane.imageTextureBytes == 0 && other.pane.pendingImageCount == 0
                && gtk_widget_get_realized(other.pane.drawingArea) != 0,
            "closed, the pane holds no image texture while its widget is still realized "
                + "(\(other.pane.imageTextureBytes) bytes)"
        )
        gtk_window_close(other.window)
        try await until("the other window to close") { destroyed }
    }

    private func closingTheWindow() async throws {
        let second = openWindow()
        var destroyed = false
        second.onDestroy = { [weak self] in
            destroyed = true
            self?.waiter.poke()
        }
        try await until("the second window's prompt") { [self] in second.pane.session.map { atPrompt($0) } ?? false }
        type("sleep 300 & echo BG-$!", in: second.pane)
        try await until("the background job's pid") {
            second.pane.session?.visibleLines().contains { $0.hasPrefix("BG-") } ?? false
        }
        // A job meant to outlive the terminal, and a foreground job that
        // ignores the hangup — the case the teardown's SIGKILL is for.
        type("nohup sleep 600 >/dev/null 2>&1 & echo NOHUP-$!", in: second.pane)
        try await until("the nohup job's pid") {
            second.pane.session?.visibleLines().contains { $0.hasPrefix("NOHUP-") } ?? false
        }
        // Behind a pipe: `true` leads the job's process group and exits at
        // once, so the job that ignores SIGHUP is a group with no leader.
        type("true | sh -c 'trap \"\" HUP; echo FG-$$; exec sleep 600'", in: second.pane)
        try await until("the HUP-ignoring job in the foreground") { [self] in
            guard let session = second.pane.session else { return false }
            return session.visibleLines().contains { $0.hasPrefix("FG-") } && childInForeground(session)
        }
        func pid(after prefix: String) -> Int32? {
            second.pane.session?.visibleLines().first { $0.hasPrefix(prefix) }.flatMap { Int32($0.dropFirst(prefix.count)) }
        }
        guard let shell = second.pane.session?.childPID, let background = pid(after: "BG-"),
              let survivor = pid(after: "NOHUP-"), let foreground = pid(after: "FG-")
        else {
            throw CheckFailure("no pids from the second window")
        }
        let survivorProcess = StartedProcess(pid: survivor)
        defer { survivorProcess.send(SIGKILL) }
        expect(
            second.pane.session?.foregroundPID != foreground,
            "the foreground job's group leader has exited, leaving a group with no leader"
        )
        gtk_window_close(second.window)
        try await until("the second window to close") { destroyed }
        expect(await ProcessProbe.waitForExit(shell, timeout: 5, waiter: waiter), "closing the window ended its shell (pid \(shell))")
        expect(await ProcessProbe.waitForExit(background, timeout: 5, waiter: waiter),
               "and the shell's background job (pid \(background)), which the shell hung up")
        expect(await ProcessProbe.waitForExit(foreground, timeout: 5, waiter: waiter),
               "and the foreground job that ignored SIGHUP (pid \(foreground)), killed after the grace period")
        // Past the grace period and the kill that ended the foreground job.
        await measure(seconds: 0.3)
        expect(ProcessProbe.exists(survivor), "a nohup job (pid \(survivor)) is not the pane's to end")
    }

    private func exitClosesTheWindow() async throws {
        guard let shell = session?.childPID, let window else { throw CheckFailure("no shell") }
        let closesBefore = closes
        type("exit")
        try await until("the exit event") { [self] in closes > closesBefore }
        expect(closes == closesBefore + 1, "the exit is reported once")
        try await until("the window to close") { window.isDestroyed }
        expect(true, "the window closed when the shell exited")
        expect(await ProcessProbe.waitForExit(shell, timeout: 5, waiter: waiter), "the shell (pid \(shell)) is gone and reaped")
        let children = processChildPIDs(pid: getpid())
        expect(children.isEmpty, "no child process is left (\(children))")
    }

    // MARK: - TerminalPaneDelegate

    func terminalPane(_ pane: TerminalPane, didChangeTitle title: String) {
        // As a window following its terminal's title does.
        if let window, window.pane === pane, !window.isDestroyed { gtk_window_set_title(window.window, title) }
        titles.append(title)
        waiter.poke()
    }

    func terminalPane(_ pane: TerminalPane, didChangeWorkingDirectory directory: TerminalWorkingDirectory) {
        directories.append(directory)
        waiter.poke()
    }

    func terminalPaneDidRingBell(_ pane: TerminalPane) {
        bells += 1
        waiter.poke()
    }

    func terminalPane(_ pane: TerminalPane, didReportShellIntegration event: TerminalPaneShellEvent) {
        shellEvents.append(event)
        waiter.poke()
    }

    /// The shell exiting closes its window, as every terminal window does.
    func terminalPaneDidClose(_ pane: TerminalPane, processAlive: Bool) {
        if pane === window?.pane { closes += 1 }
        if let closing = windows.first(where: { $0.pane === pane && !$0.isDestroyed }) {
            gtk_window_destroy(closing.window)
        }
        waiter.poke()
    }

    func terminalPane(_ pane: TerminalPane, didRequestDesktopNotification title: String, body: String) {
        notifications.append(body)
        waiter.poke()
    }

    func terminalPane(_ pane: TerminalPane, didReportProgress state: TerminalPaneProgressState, percent: Int?) {
        progressReports.append("\(state) \(percent.map(String.init) ?? "-")")
        waiter.poke()
    }

    func terminalPane(_ pane: TerminalPane, didFailToStart error: Error) {
        spawnFailure = error
        waiter.poke()
    }
}

/// Process CPU time, user plus system.
private func processCPUTime() -> Duration {
    var usage = rusage()
    getrusage(RUSAGE_SELF.rawValue, &usage)
    let microseconds = Int64(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
        + Int64(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
    return .microseconds(microseconds)
}

private extension Duration {
    var milliseconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }
}
