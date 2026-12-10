//
//  PointerCheck+InputMethod.swift
//  TerminalLinux
//

#if DEBUG
import CCheckInputMethod
import CGtk
import CheckSupport
import Foundation

/// A composition typed the way a person types Chinese: real key events, an
/// input method that turns them into uncommitted text, Enter to commit. The
/// input method is the check's own (`CCheckInputMethod`) behind the pane's
/// GtkIMMulticontext, so the path is the one fcitx5 or IBus takes — XTest
/// key → GDK → the key controller → `filter_keypress` → `preedit-changed`
/// and `commit` — with no daemon to install.
///
/// `PaneSteps.compositionOverlay` sets a composition directly; this is what
/// covers the keys, and what the input method is told on the way.
extension PointerCheck {
    /// What the check's input method composes for `keys`: a is ㄅ, b is ㄆ…
    private func bopomofo(_ keys: String) -> String {
        String(String.UnicodeScalarView(keys.unicodeScalars.compactMap {
            Unicode.Scalar(0x3105 + $0.value - 97)
        }))
    }

    private var reportedCursor: CGRect? {
        var location = GdkRectangle()
        guard terminal_check_input_method_cursor_location(&location) != 0 else { return nil }
        return CGRect(x: Int(location.x), y: Int(location.y), width: Int(location.width), height: Int(location.height))
    }

    func inputMethod() async throws {
        do {
            try await composeWithRealKeys()
        } catch {
            // The steps after this one run whatever happened here, and must
            // find the shell at its prompt with the terminal as it was, not
            // `cat` still reading with echo off. Ctrl+C rather than Ctrl+D:
            // it ends `cat` with a line half typed too — and the rest of the
            // command line with it, so the terminal is put back by hand.
            // Each waits for a prompt of its own: the interrupt's, so the
            // command is typed at a prompt, and the command's, so the next
            // step does not start while the terminal is still being put back.
            terminal_check_input_method_use(pane.automationInputMethod, 0)
            promptMark = prompts
            input.tap(UInt(UInt8(ascii: "c")), holding: [Keysym.controlL])
            try? await untilPrompt()
            run("stty \"$echoed\"")
            try? await untilPrompt()
            throw error
        }
    }

    private func composeWithRealKeys() async throws {
        // `cat` rather than the shell's prompt: it prints the bytes it read
        // whatever the shell's locale would make of them, and a key that
        // slipped past the composition shows in the line it prints. After a
        // label, so the cursor is away from the pane's left edge — where a
        // composition thrown to the edge would look as if it had stayed —
        // and on the second row, so an Up that slipped through has a row to
        // move the printed line to.
        // Echo is turned off for it and put back as it was: the steps below
        // read "nothing on screen" as "nothing was sent", and whether the
        // terminal echoes is otherwise whatever an earlier step left.
        let label = "input:"
        /// Whether the screen is the label and nothing else.
        func untouched() -> Bool { lines.filter { !$0.isEmpty } == [label] && lines.dropFirst().first == label }
        run("clear; echoed=$(stty -g); stty -echo; printf '\\n\(label) '; cat; stty \"$echoed\"")
        try await until("cat in the foreground after its label") { [self] in
            session.foregroundPID != nil && session.foregroundPID != session.childPID && untouched()
        }
        try await nextFrame()
        terminal_check_input_method_use(pane.automationInputMethod, 1)
        defer { terminal_check_input_method_use(pane.automationInputMethod, 0) }

        guard let anchor = session.compositionAnchor() else { throw CheckFailure("no composition anchor") }
        let cell = geometry.origin(line: anchor.line, column: anchor.column)
        let place = CGRect(
            x: Int(cell.x), y: Int(cell.y),
            width: Int(geometry.metrics.cellWidth), height: Int(geometry.metrics.cellHeight)
        )

        input.type("su")
        try await until("the first two keys composed") { [self] in pane.preeditText == bopomofo("su") }
        expect(pane.isComposing && untouched(),
               "typed keys become a composition, and none of them reaches the program")
        let first = pane.automationCompositionFrame
        expect(first.map { $0.minX == cell.x && $0.minY == cell.y } == true,
               "the composition shows at the cursor (\(anchor.line),\(anchor.column)): \(first.map { "\($0)" } ?? "hidden")")
        expect(reportedCursor == place,
               "the input method is told the cursor's cell for its candidate window: \(reportedCursor.map { "\($0)" } ?? "never")")

        // The rest of a phrase, a correction, and frames in between, as
        // while a person picks the next key. The cursor has not moved, so
        // the input method must hear nothing more: each report moves its
        // candidate window, and reports that alternated made it jump from
        // the cursor to the pane's edge and back on every press.
        let updates = terminal_check_input_method_cursor_updates()
        var moved: [String] = []
        func watch(_ moment: String) async throws {
            try await nextFrame()
            if reportedCursor != place || pane.automationCompositionFrame?.minX != cell.x {
                moved.append("\(moment): told \(reportedCursor.map { "\($0)" } ?? "nothing"), "
                             + "shown at \(pane.automationCompositionFrame.map { "\($0)" } ?? "nowhere")")
            }
        }
        for (index, key) in "cjo".enumerated() {
            input.type(String(key))
            let expected = bopomofo("su" + "cjo".prefix(index + 1))
            try await until("the key \(key) composed") { [self] in pane.preeditText == expected }
            try await watch("after \(key)")
            try await watch("a frame later")
        }
        input.tap(Keysym.backspace)
        try await until("Backspace to shorten the composition") { [self] in pane.preeditText == bopomofo("sucj") }
        try await watch("after Backspace")
        expect(moved.isEmpty, "the composition and the candidate window stay at the cursor through "
               + "a phrase: \(moved.isEmpty ? "5 changes, 7 frames" : moved.joined(separator: "; "))")
        let extra = terminal_check_input_method_cursor_updates() - updates
        expect(extra == 0, "and the input method is told the cursor's place once, not on every key (\(extra) more)")

        // A key the input method declines is still the composition's. Until
        // the pane has had both arrows, counted from here so no earlier
        // step's keys can stand in for them. Whether one was sent on cannot
        // be seen yet — `cat` holds its line until it ends — and is judged
        // below, by the line it prints.
        let pressed = keyLog.count
        input.tap(Keysym.up)
        input.tap(Keysym.left)
        try await until("the arrows to reach the pane") { [self] in
            keyLog.dropFirst(pressed).map(\.keyval) == [UInt32(Keysym.up), UInt32(Keysym.left)]
        }
        try await nextFrame()
        expect(pane.preeditText == bopomofo("sucj"), "arrows during a composition leave it as it is")

        // Enter commits, and is not itself sent: the check's terminal does
        // not echo, so `cat` shows nothing until a line ends, and a newline
        // sent with the commit would have it print the line now.
        let committed = bopomofo("sucj")
        input.tap(Keysym.returnKey)
        try await until("Enter to end the composition") { [self] in !pane.isComposing }
        await pause(milliseconds: 300)
        try await nextFrame()
        expect(pane.automationCompositionFrame == nil, "Enter ends the composition and hides it")
        expect(untouched(), "the Enter that committed the text is not sent to the program")
        input.tap(Keysym.returnKey)
        let echoed = "\(label) \(committed)"
        // The line as `cat` read it: an arrow sent on during the composition
        // would be in it, and printed back would move the cursor before the
        // text — Up by a row, Left by a column — so the line would not read
        // like this, here.
        try await until("cat's echo of the line") { [self] in lines.contains { $0.hasSuffix(committed) } }
        await pause(milliseconds: 300)
        expect(lines.filter { !$0.isEmpty } == [echoed] && lines.dropFirst().first == echoed,
               "the next Enter is an ordinary key, and the program read the committed text once "
               + "and no arrow before it: \(lines.prefix(3))")

        // Escape abandons a composition and sends nothing.
        input.type("ab")
        try await until("a second composition") { [self] in pane.preeditText == bopomofo("ab") }
        input.tap(Keysym.escape)
        try await until("Escape to abandon it") { [self] in !pane.isComposing }
        try await nextFrame()
        input.tap(Keysym.returnKey)
        try await until("cat's echo of an empty line") { [self] in session.compositionAnchor()?.line == 3 }
        expect(lines.filter { !$0.isEmpty } == [echoed], "an abandoned composition sends the program nothing")

        // Back to the default input method: keys are plain keys again.
        terminal_check_input_method_use(pane.automationInputMethod, 0)
        input.tap(UInt(UInt8(ascii: "d")), holding: [Keysym.controlL])
        try await untilPrompt()
        promptMark = prompts
        input.type("echo plain-keys")
        input.tap(Keysym.returnKey)
        try await until("a line typed without the input method") { [self] in
            lines.contains("plain-keys")
        }
        expect(true, "with the default input method back, typed keys go straight to the shell")
        try await untilPrompt()
    }
}
#endif
