//
//  PointerCheck.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import CheckSupport
import Foundation
import GtkInterop
import PanePointerGtk
import SurfacePointer
import TerminalPane
import TerminalSurface

/// The check: a window with one pane running bash, `PanePointerAttachment`
/// attached, and every behaviour driven by real XTest input in the nested
/// server — presses, drags, wheel detents, modifier keys, typed keys — then
/// read back from the emulator, from the closures the attachment calls, and
/// from the pane's own framebuffer.
///
/// What a program receives is read by a program: `reader.sh` turns mouse
/// tracking on, then prints every byte it reads from the terminal as hex,
/// which the check reads back off the grid.
///
/// Every closure that would reach outside the process is replaced before
/// the first event: nothing is opened, nothing goes to a clipboard.
final class PointerCheck {
    let application: UnsafeMutablePointer<GtkApplication>
    let input: NestedInput
    /// Re-tests every 10 ms, and whenever the pane reports an event or a
    /// frame (`poke`).
    let waiter = ConditionWaiter(tick: 10)
    let report = CheckReport()
    let timeLimit: Double
    let workDirectory: String

    var window: UnsafeMutablePointer<GtkWindow>!
    var pane: TerminalPane!
    var attachment: PanePointerAttachment!

    private(set) var finished = false
    var passed: Bool { finished && report.isClean }
    var notes: [String] = []

    // What the attachment handed out.
    var published: [String] = []
    var primaryPastes = 0
    var menus: [(point: CGPoint, link: PointerLink?)] = []
    var openedLinks: [PointerLink] = []
    var openedURLs: [URL] = []
    var confirmedURLs: [URL] = []
    var openedFiles: [URL] = []
    var copies = 0
    var actionLog: [PointerAction] = []
    /// `key-pressed` as GTK delivered it to the window, before the pane.
    var keyLog: [(keyval: UInt32, state: UInt32)] = []
    var frames = 0
    /// OSC 133;A prompts the shell has drawn, and the count when the last
    /// command was sent: a prompt is only the command's once it is newer.
    var prompts = 0
    var promptMark = 0

    /// The drawing area's top-left on the root window, in device pixels.
    var areaOrigin = (x: 0, y: 0)
    var doubleClickTime = 400

    var session: AlacrittySession { pane.session! }
    var geometry: PaneGeometry { pane.geometry! }
    var lines: [String] { pane.session?.visibleLines() ?? [] }
    var scale: Int { Int(geometry.metrics.scale) }

    init(application: UnsafeMutablePointer<GtkApplication>, input: NestedInput, timeLimit: Double) {
        self.application = application
        self.input = input
        self.timeLimit = timeLimit
        workDirectory = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("pane-pointer-check-\(getpid())")
        report.afterFailure = { [weak self] in self?.printScreenEnd() }
    }

    // MARK: - Running

    func start() {
        g_application_hold(terminal_gtk_application(application))
        try? FileManager.default.createDirectory(atPath: workDirectory, withIntermediateDirectories: true)
        GLibTimeout.once(after: UInt32(timeLimit * 1000)) { [weak self] in
            guard let self, !finished else { return }
            fail("the whole check did not finish within \(timeLimit) s")
            finish()
        }
        Task { [weak self] in
            await self?.run()
            self?.finish()
        }
    }

    private func run() async {
        // The pane's own behaviour first, in a window of its own that is gone
        // before this check's maps: its last step requires that no child of
        // this process is left once its shell exits.
        let paneDirectory = (workDirectory as NSString).appendingPathComponent("pane")
        try? FileManager.default.createDirectory(atPath: paneDirectory, withIntermediateDirectories: true)
        let paneSteps = PaneSteps(application: application, report: report, waiter: waiter, workDirectory: paneDirectory)
        await paneSteps.run()
        notes += paneSteps.notes

        let started = ContinuousClock.now
        guard await step("startup", startup) else { return }
        await step("selection: drag", selectionDrag)
        await step("selection: double and triple click", selectionClicks)
        await step("selection: shift-click extends", selectionExtend)
        await step("selection: dragging past the edges", selectionPastEdges)
        await step("wheel: scrollback", wheelScrollback)
        await step("wheel: alternate screen", wheelAlternateScreen)
        await step("mouse reporting: click mode, SGR", reportingClicks)
        await step("mouse reporting: drag mode", reportingDrag)
        await step("mouse reporting: motion mode", reportingMotion)
        await step("mouse reporting: legacy encoding", reportingLegacy)
        await step("links: hover and underline", linkHover)
        await step("links: hover follows the grid", linkHoverFollowsGrid)
        await step("links: Ctrl-click and the open policy", linkOpen)
        await step("middle and right buttons", otherButtons)
        await step("pointer shape: OSC 22", pointerShape)
        await step("smooth scrolling (synthetic events)", smoothScrolling)
        await step("keyboard: real key events", keyboard)
        #if DEBUG
        await step("input method: a composition typed with real keys", inputMethod)
        #endif
        await step("typing and the viewport", typingAndViewport)
        await step("detach", detach)
        notes.append("check took \(String(format: "%.1f", Double((ContinuousClock.now - started).components.seconds))) s")
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        report.printSummary(notes: notes)
        attachment?.detach()
        pane?.close()
        // Left behind, never removed as a tree: a few small files in the
        // temporary directory, and where to look after a failure.
        print("the check's files are in \(workDirectory)")
        if let window { gtk_window_destroy(window) }
        g_application_release(terminal_gtk_application(application))
        g_application_quit(terminal_gtk_application(application))
    }

    @discardableResult
    private func step(_ name: String, _ body: () async throws -> Void) async -> Bool {
        guard await report.step(name, body) else {
            // Leave nothing held for the next step.
            for keysym in [Keysym.shiftL, Keysym.controlL, Keysym.altL, Keysym.superL] {
                input.key(keysym, down: false)
            }
            for button: UInt32 in 1...3 { input.button(button, down: false) }
            return false
        }
        return true
    }

    func expect(_ condition: Bool, _ label: String) { report.expect(condition, label) }

    /// Each failure is followed by the end of the screen, which is what a
    /// failed wait was most likely waiting to see.
    func fail(_ message: String) { report.fail(message) }

    private func printScreenEnd() {
        // `PaneSteps` reports through the same report before this check's
        // pane exists; reading `lines` then crashed the whole check.
        guard pane?.session != nil else { return }
        let shown = lines.filter { !$0.isEmpty }.suffix(6)
        print("       screen ends: " + shown.map { String(reflecting: $0) }.joined(separator: " / "))
        print("       terminal: " + terminalState())
        print("       last keys (keyval/state): " + recentKeys())
    }

    func until(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async throws {
        try await waiter.until(what, timeout: timeout, condition)
    }

    // MARK: - Startup

    private func startup() async throws {
        let reader = """
            #!/bin/bash
            # Turns on the DECSET modes named as arguments, prints a marker,
            # then prints every byte read from the terminal as two hex digits.
            stty -echo
            for mode in "$@"; do printf '\\033[?%sh' "$mode"; done
            printf 'RX<'
            trap 'for mode in "$@"; do printf "\\033[?%sl" "$mode"; done; stty echo; printf ">\\n"; exit 0' INT
            export LC_ALL=C
            while IFS= read -r -s -n1 -d '' c; do printf '%02x' "'$c"; done
            """
        let readerPath = (workDirectory as NSString).appendingPathComponent("reader.sh")
        try reader.write(toFile: readerPath, atomically: true, encoding: .utf8)

        let launch = TerminalPaneLaunch(
            workingDirectory: workDirectory,
            command: ["/bin/bash", "--noprofile", "--norc"],
            // The prompt marks itself with OSC 133;A, which the bridge takes
            // out of the output and reports, so a wait for "the prompt" can
            // tell the next one from the one already on screen.
            environment: [
                "PS1": "\\[\\e]133;A\\a\\]$ ", "HISTFILE": "/dev/null", "PROMPT_COMMAND": "",
                "INPUTRC": "/dev/null",
            ]
        )
        pane = TerminalPane(launch: launch, palette: TerminalPalette.dark)
        pane.keepsFrameGrid = true
        // Before attaching, so the attachment chains these.
        pane.eventObserver = { [weak self] event in
            if event == .shellPromptStart { self?.prompts += 1 }
            self?.waiter.poke()
        }
        pane.frameObserver = { [weak self] _ in
            self?.frames += 1
            self?.waiter.poke()
        }
        pane.copyAction = { [weak self] in self?.copies += 1 }

        attachment = PanePointerAttachment(pane: pane)
        attachment.publishPrimarySelection = { [weak self] text in self?.published.append(text) }
        attachment.pastePrimarySelection = { [weak self] in self?.primaryPastes += 1 }
        attachment.showContextMenu = { [weak self] point, link in self?.menus.append((point, link)) }
        // Never the desktop's handlers: every way out of the process is a
        // recorder before any event is sent.
        attachment.openLink = { [weak self] link in self?.openedLinks.append(link) }
        attachment.openURL = { [weak self] url in self?.openedURLs.append(url) }
        attachment.confirmURL = { [weak self] url in self?.confirmedURLs.append(url) }
        attachment.openFile = { [weak self] url in self?.openedFiles.append(url) }
        attachment.actionObserver = { [weak self] actions in
            self?.actionLog += actions
            self?.waiter.poke()
        }

        let windowWidget = gtk_application_window_new(application)!
        window = terminal_gtk_window(windowWidget)!
        gtk_window_set_title(window, "pane-pointer-check")
        // Small enough at GDK_SCALE=2 to leave room on every side of the
        // 1800x1200 nested screen for drags past the pane's edges.
        let doubled = ProcessInfo.processInfo.environment["GDK_SCALE"] == "2"
        gtk_window_set_default_size(window, doubled ? 640 : 900, doubled ? 420 : 560)
        gtk_window_set_child(window, pane.widget)
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, state in
            self?.keyLog.append((keyval, state.rawValue))
            return false
        }
        gtk_widget_add_controller(windowWidget, keys)
        gtk_window_present(window)

        try await until("the shell's first prompt", timeout: 10) { [self] in
            pane.session != nil && prompts > 0 && lines.last { !$0.isEmpty } == "$"
        }
        doubleClickTime = gtkIntSetting("gtk-double-click-time") ?? 400

        // No window manager: the window maps at the origin with no frame.
        // Moved away from the screen's edges so drags can leave it on every
        // side, then given the keyboard, which nobody else would.
        guard let surface = gtk_native_get_surface(OpaquePointer(windowWidget)),
              terminal_gdk_surface_is_x11(surface) != 0
        else { throw CheckFailure("the window is not an X11 surface") }
        let xid = gdk_x11_surface_get_xid(surface)
        input.moveWindow(xid, toX: 200, y: 180)
        try await until("the window to move") { [self] in input.rootPosition(of: xid) == (200, 180) }
        input.focus(xid)
        try await until("the window to become active") { [self] in gtk_window_is_active(window) != 0 }

        var source = graphene_point_t(x: 0, y: 0)
        var inRoot = graphene_point_t(x: 0, y: 0)
        _ = gtk_widget_compute_point(pane.drawingArea, windowWidget, &source, &inRoot)
        var surfaceX = 0.0
        var surfaceY = 0.0
        gtk_native_get_surface_transform(OpaquePointer(windowWidget), &surfaceX, &surfaceY)
        let windowOrigin = input.rootPosition(of: xid)
        areaOrigin = (
            windowOrigin.x + Int(((Double(inRoot.x) + surfaceX) * Double(scale)).rounded()),
            windowOrigin.y + Int(((Double(inRoot.y) + surfaceY) * Double(scale)).rounded())
        )
        notes.append(
            "GL: \(pane.rendererDescription ?? "?"); grid \(geometry.columns)x\(geometry.rows); "
                + "cell \(geometry.metrics.cellWidth)x\(geometry.metrics.cellHeight) pt; scale \(scale); "
                + "drawing area at \(areaOrigin) on the root window; double-click time \(doubleClickTime) ms"
        )
        notes.append("nested server modifier map: " + input.modifierMap().joined(separator: "; "))
        expect(pane.session?.childPID != nil, "the shell runs in the nested display's window")
        expect(cursorName(of: pane.drawingArea) == "text", "attaching sets the text pointer")
    }

    // MARK: - Driving

    /// Text as a typed line, then Enter — through the pane's commit path, not
    /// XTest: setup is not what is being checked.
    func run(_ command: String) {
        promptMark = prompts
        pane.commitText(command + "\r")
    }

    /// The first prompt drawn since `promptMark`.
    func untilPrompt() async throws {
        try await until("the prompt") { [self] in
            prompts > promptMark && lines.last { !$0.isEmpty } == "$"
        }
    }

    /// Runs `command` after clearing the screen and waits for its prompt and
    /// a frame drawn after it, so the scrollback length the pointer reads is
    /// current.
    func runClean(_ command: String) async throws {
        // Ctrl+U first: a step that failed half way may have left a line.
        run("\u{15}clear; \(command)")
        try await untilPrompt()
        try await nextFrame()
    }

    func nextFrame() async throws {
        let count = frames
        pane.requestRedraw(fullDamage: false)
        try await until("a frame") { [self] in frames > count }
    }

    /// The viewport cell where `text` starts, in a line that is not the
    /// command echo, searching from the bottom.
    func locate(_ text: String) -> (line: Int, column: Int)? {
        for (index, line) in lines.enumerated().reversed() where !line.hasPrefix("$ ") {
            if let range = line.range(of: text) {
                return (index, line.distance(from: line.startIndex, to: range.lowerBound))
            }
        }
        return nil
    }

    /// A point in the drawing area: within a cell at fractions of its size.
    func point(line: Int, column: Int, x fractionX: CGFloat = 0.5, y fractionY: CGFloat = 0.5) -> CGPoint {
        let origin = geometry.origin(line: line, column: column)
        return CGPoint(
            x: origin.x + geometry.metrics.cellWidth * fractionX,
            y: origin.y + geometry.metrics.cellHeight * fractionY
        )
    }

    /// Moves the real pointer to a point in the drawing area's coordinates.
    func move(to point: CGPoint) {
        input.move(
            toRootX: areaOrigin.x + Int((point.x * CGFloat(scale)).rounded(.down)),
            y: areaOrigin.y + Int((point.y * CGFloat(scale)).rounded(.down))
        )
    }

    func move(line: Int, column: Int, x: CGFloat = 0.5) {
        move(to: point(line: line, column: column, x: x))
    }

    /// Keeps the next press from counting as a second click of the last.
    func clickGap() async {
        await pause(milliseconds: UInt32(doubleClickTime + 150))
    }

    /// Waits for GTK to have handled everything sent so far: a move to a
    /// distinct spot and back, seen through the controller's pointer location.
    func settle() async throws {
        let marker = CGPoint(x: 3, y: 3)
        move(to: marker)
        try await until("the pointer to arrive") { [self] in
            attachment.controller.pointerLocation.map { abs($0.x - marker.x) < 1 && abs($0.y - marker.y) < 1 } == true
        }
    }

    func selection() -> String? { pane.selectionText() }
}
