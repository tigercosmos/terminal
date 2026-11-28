//
//  PointerCheck+Keyboard.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import SurfaceKeys
import SurfacePointer

/// The keyboard path end to end with real key events: XTest key → X server
/// → GDK → the pane's `GtkEventControllerKey` → `TerminalPane` → the shell.
/// The app's own self-check can only call the handler directly.
extension PointerCheck {
    private var shellPID: Int32? { session.childPID }

    private func foregroundIsShell() -> Bool {
        session.foregroundPID == nil || session.foregroundPID == shellPID
    }

    /// Lines of output equal to `text`, not counting the command lines.
    private func outputCount(_ text: String) -> Int {
        lines.filter { $0 == text }.count
    }

    private func typeLine(_ text: String) {
        promptMark = prompts
        input.type(text)
        input.tap(Keysym.returnKey)
    }

    /// The state `key-pressed` carried for the last press of `keyval`.
    private func loggedState(_ keyval: UInt32) -> UInt32? {
        keyLog.last { $0.keyval == keyval }?.state
    }

    private func describe(_ state: UInt32) -> String {
        let bits: [(UInt32, String)] = [
            (GDKKeyTranslation.ModifierBit.shift, "SHIFT"), (GDKKeyTranslation.ModifierBit.control, "CONTROL"),
            (GDKKeyTranslation.ModifierBit.alt, "ALT"), (GDKKeyTranslation.ModifierBit.numLock, "MOD2"),
            (1 << 6, "MOD4"), (GDKKeyTranslation.ModifierBit.superKey, "SUPER"),
            (GDKKeyTranslation.ModifierBit.hyper, "HYPER"), (GDKKeyTranslation.ModifierBit.meta, "META"),
        ]
        let names = bits.filter { state & $0.0 != 0 }.map(\.1)
        return String(format: "0x%x", state) + " (\(names.isEmpty ? "none" : names.joined(separator: "|")))"
    }

    func keyboard() async throws {
        run("clear")
        try await untilPrompt()
        // A click gives the pane GTK's focus; the window already has X's.
        await clickGap()
        move(line: geometry.rows - 2, column: 2)
        input.click(1)
        session.clearSelection()
        try await until("the pane to have focus") { [self] in
            gtk_widget_has_focus(pane.drawingArea) != 0 && gtk_window_is_active(window) != 0
        }
        expect(pane.hasEffectiveFocus, "the pane has real focus: GTK focus in the active window")

        typeLine("echo typed-ok")
        try await until("the typed line to run") { [self] in outputCount("typed-ok") == 1 }
        expect(true, "a typed line and Enter run in the shell")

        typeLine("sleep 30")
        // Not just another group holding the terminal: its process must
        // have exec'd sleep, or the Ctrl+C is lost (`ProcessProbe.name`).
        try await until("sleep in the foreground") { [self] in
            !foregroundIsShell() && session.foregroundPID.flatMap(ProcessProbe.name(of:)) == "sleep"
        }
        let interrupted = ContinuousClock.now
        input.tap(UInt(UInt8(ascii: "c")), holding: [Keysym.controlL])
        try await until("Ctrl+C to end sleep") { [self] in
            foregroundIsShell() && lines.last { !$0.isEmpty } == "$"
        }
        let elapsed = ContinuousClock.now - interrupted
        expect(elapsed < .seconds(3), "Ctrl+C interrupts sleep 30 and the prompt returns in \(elapsed)")

        input.type("echo abc")
        input.tap(Keysym.left)
        input.type("X")
        input.tap(Keysym.returnKey)
        try await until("the edited line") { [self] in outputCount("abXc") == 1 }
        expect(true, "Left moves the cursor: echo abc, Left, X runs as abXc")
        input.tap(Keysym.up)
        input.tap(Keysym.returnKey)
        try await until("the recalled line") { [self] in outputCount("abXc") == 2 }
        expect(true, "Up recalls the last line from bash's history")

        let bKey = UInt32(UInt8(ascii: "b"))
        input.type("echo one two")
        input.tap(UInt(bKey), holding: [Keysym.altL])
        input.type("X")
        input.tap(Keysym.returnKey)
        try await until("the Alt+b line") { [self] in outputCount("one Xtwo") == 1 }
        let altState = loggedState(bKey) ?? 0
        expect(true, "Alt+b reaches readline as ESC b (backward-word): echo one two, Alt+b, X runs as one Xtwo")
        notes.append("Alt+b arrived with state \(describe(altState))")
        expect(altState & GDKKeyTranslation.ModifierBit.alt != 0, "GDK reports Alt as GDK_ALT_MASK")

        run("clear; seq 1 200")
        try await untilPrompt()
        try await nextFrame()
        input.tap(Keysym.pageUp, holding: [Keysym.shiftL])
        try await until("Shift+PageUp") { [self] in session.displayOffset == geometry.rows }
        expect(true, "Shift+PageUp scrolls the view a page (\(geometry.rows) rows)")
        input.tap(Keysym.pageDown, holding: [Keysym.shiftL])
        try await until("Shift+PageDown") { [self] in session.displayOffset == 0 }
        expect(true, "Shift+PageDown scrolls it back")

        let copiesBefore = copies
        input.type("echo A")
        input.tap(UInt(UInt8(ascii: "c")), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("the copy action") { [self] in copies > copiesBefore }
        input.type("B")
        input.tap(Keysym.returnKey)
        try await until("the line after Ctrl+Shift+C") { [self] in outputCount("AB") == 1 }
        expect(true, "Ctrl+Shift+C calls the pane's copy action and sends the shell nothing: echo A, "
               + "Ctrl+Shift+C, B runs as AB")
        if let copyKey = keyLog.last(where: { $0.state & GDKKeyTranslation.ModifierBit.control != 0 }) {
            notes.append(
                "Ctrl+Shift+C arrived as keyval \(String(format: "0x%x", copyKey.keyval)) "
                    + "with state \(describe(copyKey.state))"
            )
        }

        let aKey = UInt32(UInt8(ascii: "a"))
        input.type("echo S")
        input.tap(UInt(aKey), holding: [Keysym.superL])
        input.type("T")
        input.tap(Keysym.returnKey)
        try await until("the line after Super+a") { [self] in outputCount("ST") + outputCount("SaT") == 1 }
        notes.append("Super+a arrived with state \(describe(loggedState(aKey) ?? 0))")
        // The encoder leaves a Super key to the desktop, and GTK's simple
        // input method commits the plain character for any modifier outside
        // Control and Alt — so the pane must hand such a key back to GTK
        // unseen (`TerminalPane.belongsToDesktop`), or "a" is typed.
        expect(outputCount("ST") == 1, "Super+a does not reach the shell: echo S, Super+a, T runs as ST, not SaT")
    }

    /// What typing does to a scrolled-back view and to a selection, with real
    /// keys — the bridge's `write` and the macOS view's behaviour.
    func typingAndViewport() async throws {
        // Ten rows more than the screen, so a page up shows the first line.
        try await runClean("printf 'keep this selected\\n'; seq 1 \(geometry.rows + 8)")
        input.tap(Keysym.pageUp, holding: [Keysym.shiftL])
        try await until("the view scrolled back") { [self] in session.displayOffset > 0 }
        guard let word = locate("keep this selected") else { throw CheckFailure("the text is not in view") }
        await clickGap()
        move(line: word.line, column: word.column + 6)
        input.click(1, count: 2)
        try await until("the word") { [self] in selection() == "this" }
        let offset = session.displayOffset
        input.type("x")
        try await until("typing to jump to the live bottom") { [self] in session.displayOffset == 0 }
        expect(offset > 0, "typing while \(offset) rows back jumps the view to the live bottom")
        try await nextFrame()
        expect(selection() == "this", "and leaves the selection alone, as the macOS view does")
        input.tap(0xff08) // BackSpace
        try await nextFrame()
    }

    func detach() async throws {
        try await runClean("seq 1 100")
        attachment.detach()
        expect(cursorName(of: pane.drawingArea) == nil, "detaching takes the pointer shape back")
        session.clearSelection()
        await clickGap()
        move(line: 2, column: 0, x: 0.25)
        input.button(1, down: true)
        move(line: 2, column: 1, x: 0.75)
        input.button(1, down: false)
        input.click(4)
        await pause(milliseconds: 300)
        try await nextFrame()
        expect(selection() == nil && session.displayOffset == 0, "after detaching, drags and the wheel do nothing")
        let framesBefore = frames
        run("echo still-observed")
        try await until("the pane's observers") { [self] in frames > framesBefore && outputCount("still-observed") == 1 }
        expect(true, "the pane's own observers, chained before attaching, still run")
    }
}
