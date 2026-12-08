//
//  ShellCheck+Keys.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import WorkspaceModel

extension ShellCheck {
    /// Real keys, through XTest into the nested server, with a terminal
    /// focused: the keys a shell or TUI reads must reach it untouched, and
    /// the command table's keys must do what the table says and nothing
    /// else. A raw-mode probe in the terminal writes each read's bytes to a
    /// file, one line per read, so what reached the program is known exactly.
    func keyboardOwnership() async throws {
        let input = try unwrap(input, "the injector")
        let project = try unwrap(workspace.selectedProject, "a project")
        let probeTab = try unwrap(project.selectedTab, "the selected tab")
        let probeSession = try unwrap(workspace.focusedSession, "a focused terminal")
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: probeTab)
        try await untilPrompt(probeSession)

        let log = "\(root)/keys.log"
        let script = "\(root)/keyprobe.py"
        FileManager.default.createFile(atPath: script, contents: Data(Self.keyProbe.utf8))
        FileManager.default.createFile(atPath: log, contents: Data())
        try await run("python3 \(script) \(log)", in: probeSession, expecting: "PROBE-READY")
        func reads() -> [String] {
            ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let projects = workspace.projects.count
        let tabs = project.tabs.count

        /// Presses a key and waits for the probe to read `bytes`, and for
        /// nothing else to have arrived.
        func expectReached(_ name: String, _ keysym: UInt, holding modifiers: [UInt] = [], bytes: String) async throws {
            let before = reads().count
            input.tap(keysym, holding: modifiers)
            do {
                try await until("\(name) to reach the program") { reads().count > before }
            } catch {
                fail("\(name) never reached the program")
                return
            }
            let got = Array(reads().dropFirst(before))
            expect(got == [bytes], "\(name) reaches the program as \(bytes) (read \(got))")
        }

        /// The probe has read nothing since `count` reads: checked by a
        /// sentinel key, whose read must be the next one.
        func expectNothingSince(_ count: Int, _ what: String) async throws {
            try await untilGTKFocus(on: probeTab)
            input.tap(UInt(Character("x").asciiValue!))
            try await until("the sentinel to arrive") { reads().count > count }
            let got = Array(reads().dropFirst(count))
            expect(got == ["78"], "\(what), and the program saw none of it (read \(got))")
        }

        let control = [Keysym.controlL]
        let alt = [Keysym.altL]
        func letter(_ character: Character) -> UInt { UInt(character.asciiValue!) }
        try await expectReached("Ctrl+C", letter("c"), holding: control, bytes: "03")
        try await expectReached("Ctrl+D", letter("d"), holding: control, bytes: "04")
        try await expectReached("Ctrl+W", letter("w"), holding: control, bytes: "17")
        try await expectReached("Ctrl+T", letter("t"), holding: control, bytes: "14")
        try await expectReached("Ctrl+N", letter("n"), holding: control, bytes: "0e")
        // Alt is ⌘ for the app's own keys; an Alt+letter the Mac's ⌘ does
        // not take is still the program's Meta key.
        try await expectReached("Alt+U", letter("u"), holding: alt, bytes: "1b75")
        try await expectReached("Alt+Y", letter("y"), holding: alt, bytes: "1b79")
        try await expectReached("Tab", Keysym.tab, bytes: "09")
        try await expectReached("Shift+Tab", Keysym.tab, holding: [Keysym.shiftL], bytes: "1b5b5a")
        try await expectReached("F10", Keysym.f10, bytes: "1b5b32317e")
        expect(
            workspace.projects.count == projects && project.tabs.count == tabs && probeTab.allPanes.count == 1,
            "none of them changed the workspace"
        )

        // Shift+Alt+] / [: the next and previous tab, the Mac's ⇧⌘] and ⇧⌘[.
        let bracketRight: UInt = 0x5d
        let bracketLeft: UInt = 0x5b
        var count = reads().count
        input.tap(bracketRight, holding: alt + [Keysym.shiftL])
        try await until("the next tab") { project.selectedTabID == project.tabs[1].id }
        input.tap(bracketLeft, holding: alt + [Keysym.shiftL])
        try await until("the previous tab") { project.selectedTabID == probeTab.id }
        try await expectNothingSince(count, "Shift+Alt+] and Shift+Alt+[ switch tabs")

        // Alt+T opens a tab; Alt+W closes it; Ctrl+1 selects the first tab.
        count = reads().count
        input.tap(letter("t"), holding: alt)
        try await until("a new tab") { project.tabs.count == tabs + 1 }
        try await untilPrompt(project.selectedSession, "the new tab's prompt")
        input.tap(letter("w"), holding: alt)
        try await until("the new tab to close") { project.tabs.count == tabs }
        input.tap(letter("1"), holding: control)
        try await until("the first tab") { project.selectedTabID == probeTab.id }
        try await expectNothingSince(count, "Alt+T opens a tab, Alt+W closes it, Ctrl+1 selects tab 1")

        // The Linux terminals' keys work beside the Mac's: Ctrl+Shift+T
        // opens a tab and Ctrl+Shift+W closes it.
        count = reads().count
        input.tap(letter("t"), holding: control + [Keysym.shiftL])
        try await until("a new tab from Ctrl+Shift+T") { project.tabs.count == tabs + 1 }
        try await untilPrompt(project.selectedSession, "that tab's prompt")
        input.tap(letter("w"), holding: control + [Keysym.shiftL])
        try await until("that tab to close") { project.tabs.count == tabs }
        input.tap(letter("1"), holding: control)
        try await until("the first tab again") { project.selectedTabID == probeTab.id }
        try await expectNothingSince(count, "Ctrl+Shift+T opens a tab and Ctrl+Shift+W closes it")

        // Alt+D splits; Ctrl+Alt+arrows move focus; Alt+W closes the pane.
        count = reads().count
        let probePaneID = probeTab.focusedPaneID
        input.tap(letter("d"), holding: alt)
        try await until("a split") { probeTab.allPanes.count == 2 }
        try await untilPrompt(workspace.focusedSession, "the new pane's prompt")
        let newPaneID = probeTab.focusedPaneID
        input.tap(Keysym.left, holding: control + alt)
        try await until("focus on the probe's pane") { probeTab.focusedPaneID == probePaneID }
        try await untilGTKFocus(on: probeTab)
        input.tap(Keysym.right, holding: control + alt)
        try await until("focus on the new pane") { probeTab.focusedPaneID == newPaneID }
        try await untilGTKFocus(on: probeTab)
        input.tap(letter("w"), holding: alt)
        try await until("the new pane to close") { probeTab.allPanes.count == 1 }
        try await expectNothingSince(
            count, "Alt+D splits, Ctrl+Alt+Left and Right move focus, Alt+W closes the pane"
        )

        // Shift+Alt+D splits downward.
        count = reads().count
        input.tap(letter("d"), holding: alt + [Keysym.shiftL])
        try await until("a split below") { probeTab.allPanes.count == 2 }
        try await untilPrompt(workspace.focusedSession, "the lower pane's prompt")
        input.tap(letter("w"), holding: alt)
        try await until("the lower pane to close") { probeTab.allPanes.count == 1 }
        try await expectNothingSince(count, "Shift+Alt+D splits down and the program sees none of it")

        // Ctrl+Tab: hold Control, press Tab, let go — the most recent other
        // tab; again, back.
        count = reads().count
        let previous = try unwrap(project.tabsByRecency.dropFirst().first, "a previous tab")
        input.key(Keysym.controlL, down: true)
        input.tap(Keysym.tab)
        input.key(Keysym.controlL, down: false)
        try await until("the switcher to switch") { project.selectedTabID == previous.id }
        input.key(Keysym.controlL, down: true)
        input.tap(Keysym.tab)
        input.key(Keysym.controlL, down: false)
        try await until("the switcher to switch back") { project.selectedTabID == probeTab.id }
        try await expectNothingSince(count, "Ctrl+Tab switches to the last tab and back")

        // Zoom Out at the smallest font size has nothing to do, so it is
        // off and Alt+minus goes to the terminal rather than being eaten:
        // the program reads ESC -, readline's negative argument. One step
        // above, the key zooms out, and the program sees nothing.
        //
        // A step before this one may have left its last click on the shell's
        // own interface (a tab, the toolbar), which sends the zoom keys to
        // the sidebar font instead; a click in the terminal puts them back,
        // as it does for a person.
        if let pane = probeTab.focusedPane, let surface = surface(session(in: pane)) {
            try await click(surface.pane.drawingArea)
        }
        let settings = try unwrap(shell, "the shell").settings
        let zoomOut = try unwrap(Command.named(.zoomOut), "Zoom Out").name
        let fontSize = settings.fontSize
        // Also when a wait below times out: the steps after this one take
        // their screenshots at the size they started with.
        defer { settings.fontSize = fontSize }
        let smallest = AppSettings.fontSizeRange.lowerBound
        settings.fontSize = smallest
        try await until("Zoom Out to go off") { [self] in !isActionEnabled(zoomOut) }
        count = reads().count
        input.tap(letter("-"), holding: alt)
        try await until("Alt+minus to reach the program") { reads().count > count }
        expect(
            Array(reads().dropFirst(count)) == ["1b2d"],
            "at the smallest font size Zoom Out is off and Alt+minus reaches the program as ESC - "
                + "(read \(Array(reads().dropFirst(count))))"
        )
        expect(settings.fontSize == smallest, "and Alt+minus leaves the font as it is")
        settings.fontSize = smallest + 1
        try await until("Zoom Out to come back") { [self] in isActionEnabled(zoomOut) }
        count = reads().count
        input.tap(letter("-"), holding: alt)
        try await until("a zoom out") { settings.fontSize == smallest }
        try await expectNothingSince(count, "one step above it, Alt+minus zooms out")
        settings.fontSize = fontSize

        input.tap(letter("q"))
        try await untilPrompt(probeSession, "the prompt after the probe")

        // One tab holding one pane: the keys that switch tabs and move
        // between panes have nothing to act on, so their commands are
        // disabled and the keys reach the program — a TUI's own bindings.
        // Alt+arrows are no app key at all: word motion in a shell.
        let single = try unwrap(
            workspace.projects.first { $0.tabs.count == 1 && $0.tabs[0].allPanes.count == 1 },
            "a project with one tab and one pane"
        )
        let singleTab = single.tabs[0]
        workspace.select(projectID: single.id)
        try await untilGTKFocus(on: singleTab)
        let singleSession = try unwrap(single.selectedSession, "its terminal")
        try await untilPrompt(singleSession)
        let probes = reads().count
        try await run("python3 \(script) \(log)", in: singleSession, expecting: "PROBE-READY")
        expect(reads().count == probes, "a second probe, in a project with one tab and one pane")
        // As the encoder sends Alt+arrows: word motion, ESC b and ESC f
        // (`TerminalKeyEncoder`, after Ghostty's Option-arrow bindings).
        try await expectReached("Alt+Left", Keysym.left, holding: alt, bytes: "1b62")
        try await expectReached("Alt+Right", Keysym.right, holding: alt, bytes: "1b66")
        try await expectReached("Ctrl+Alt+Left", Keysym.left, holding: control + alt, bytes: "1b5b313b3744")
        try await expectReached("Ctrl+1", letter("1"), holding: control, bytes: "31")
        try await expectReached("Ctrl+PageDown", Keysym.pageDown, holding: control, bytes: "1b5b363b357e")
        expect(
            workspace.selectedProject === single && single.tabs.count == 1 && singleTab.allPanes.count == 1,
            "with nothing to switch to, none of them changed the workspace"
        )
        input.tap(letter("q"))
        try await untilPrompt(singleSession, "the prompt after the second probe")
        workspace.select(projectID: project.id)
        try await untilGTKFocus(on: probeTab)
    }

    /// Reads the terminal raw and logs each read's bytes in hex, one line
    /// per read, until it reads `q`.
    static let keyProbe = """
    import os, sys, termios, tty
    fd = 0
    saved = termios.tcgetattr(fd)
    tty.setraw(fd)
    log = open(sys.argv[1], "a", buffering=1)
    os.write(1, b"PROBE-READY\\r\\n")
    try:
        while True:
            data = os.read(fd, 64)
            log.write(data.hex() + "\\n")
            if data == b"q":
                break
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)

    """
}
