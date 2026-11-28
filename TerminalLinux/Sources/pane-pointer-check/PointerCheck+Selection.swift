//
//  PointerCheck+Selection.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import SurfacePointer

extension PointerCheck {
    // MARK: - Selection

    func selectionDrag() async throws {
        try await runClean("printf 'alpha beta gamma\\nsecond line here\\nthird row\\n'")
        guard let row = locate("alpha beta gamma") else { throw CheckFailure("the text did not print") }
        let line = row.line
        let publishedBefore = published.count

        // From the left half of `b` to the right half of the last `a`.
        move(line: line, column: 6, x: 0.25)
        input.button(1, down: true)
        move(line: line, column: 10, x: 0.75)
        move(line: line, column: 15, x: 0.75)
        input.button(1, down: false)
        try await until("the drag's selection to be published") { [self] in published.count > publishedBefore }
        expect(selection() == "beta gamma", "a drag selects what it covers: \(String(reflecting: selection()))")
        expect(published.last == "beta gamma", "the finished drag is offered as PRIMARY")
        expect(gtk_widget_has_focus(pane.drawingArea) != 0, "the press gave the pane GTK's focus")
    }

    func selectionClicks() async throws {
        guard let row = locate("alpha beta gamma") else { throw CheckFailure("the text is gone") }
        await clickGap()
        move(line: row.line, column: 13)
        input.click(1, count: 2)
        try await until("a word selection") { [self] in selection() == "gamma" }
        expect(true, "a double click selects the word under it: \"gamma\"")
        try await until("the word to be published") { [self] in published.last == "gamma" }
        expect(true, "and offers it as PRIMARY")

        await clickGap()
        move(line: row.line + 1, column: 3)
        input.click(1, count: 3)
        try await until("a line selection") { [self] in
            selection()?.trimmingCharacters(in: .newlines) == "second line here"
        }
        expect(true, "a triple click selects the line: \(String(reflecting: selection()))")
        let lineSelections = actionLog.filter {
            if case let .startSelection(cell, .line) = $0 { cell.line == row.line + 1 && cell.column == 3 } else { false }
        }
        expect(!lineSelections.isEmpty, "GTK's n_press reached the controller as a third click")

        // A plain click afterwards leaves an empty anchor, which must not
        // replace what PRIMARY holds.
        await clickGap()
        let publishedBefore = published.count
        move(line: row.line + 2, column: 2)
        input.click(1)
        try await settle()
        expect(published.count == publishedBefore, "a plain click publishes nothing")
    }

    func selectionExtend() async throws {
        guard let row = locate("alpha beta gamma") else { throw CheckFailure("the text is gone") }
        await clickGap()
        move(line: row.line, column: 7)
        input.click(1, count: 2)
        try await until("the word beta") { [self] in selection() == "beta" }
        await clickGap()
        input.key(Keysym.shiftL, down: true)
        move(line: row.line + 1, column: 14)
        input.click(1)
        input.key(Keysym.shiftL, down: false)
        try await until("the selection to grow") { [self] in selection()?.contains("\n") == true }
        expect(
            selection() == "beta gamma\nsecond line here",
            "shift-click grows the word selection to the word clicked: \(String(reflecting: selection()))"
        )
        // Grown on the press, published on the release, which may still be
        // on its way.
        try await until("the grown selection to be published") { [self] in
            published.last == "beta gamma\nsecond line here"
        }
        expect(true, "the grown selection is offered as PRIMARY on release")

        // Shift-click with nothing selected starts a selection instead.
        session.clearSelection()
        await clickGap()
        input.key(Keysym.shiftL, down: true)
        move(line: row.line + 2, column: 0, x: 0.25)
        input.button(1, down: true)
        move(line: row.line + 2, column: 4, x: 0.75)
        input.button(1, down: false)
        input.key(Keysym.shiftL, down: false)
        try await until("a selection from a shift-drag") { [self] in selection() == "third" }
        expect(true, "a shift-drag with no selection starts one: \"third\"")
    }

    func selectionPastEdges() async throws {
        guard let row = locate("alpha beta gamma") else { throw CheckFailure("the text is gone") }
        let size = geometry.viewSize
        let offsetBefore = session.displayOffset

        // Up and out past the top, then the left: the far end clamps to the
        // first row, then to its first column.
        await clickGap()
        session.clearSelection()
        var publishedBefore = published.count
        move(line: row.line + 1, column: 7, x: 0.25)
        input.button(1, down: true)
        move(to: CGPoint(x: point(line: 0, column: 3).x, y: -30))
        try await until("motion above the pane to reach the selection") { [self] in
            selection()?.hasPrefix("ha beta gamma") == true
        }
        expect(true, "motion past the top edge still arrives, during GTK's implicit grab: the far end "
               + "clamps to row 0 under the pointer's column")
        move(to: CGPoint(x: -40, y: -30))
        try await until("motion above and left of the pane") { [self] in
            selection()?.hasPrefix("alpha beta gamma") == true
        }
        input.button(1, down: false)
        try await until("the release outside the pane") { [self] in published.count > publishedBefore }
        expect(
            selection()?.trimmingCharacters(in: .whitespaces) == "alpha beta gamma\nsecond",
            "dragging past the top-left corner selects to the first cell: \(String(reflecting: selection()))"
        )

        await clickGap()
        publishedBefore = published.count
        move(line: row.line, column: 6, x: 0.25)
        input.button(1, down: true)
        move(to: CGPoint(x: size.width + 40, y: size.height + 30))
        try await until("motion below and right of the pane") { [self] in
            selection()?.hasPrefix("beta gamma\nsecond line here\nthird row\n$") == true
        }
        input.button(1, down: false)
        try await until("the release below the pane") { [self] in published.count > publishedBefore }
        expect(published.last == selection(), "the release outside the pane publishes the selection")
        expect(true, "dragging past the bottom-right corner selects to the last cell: "
               + String(reflecting: selection().map { String($0.prefix(60)) }))
        expect(session.displayOffset == offsetBefore, "the view did not scroll to follow the drag, as on macOS")
        session.clearSelection()
    }

    // MARK: - Wheel

    func wheelScrollback() async throws {
        try await runClean("seq 1 300")
        let perNotch = Int(attachment.configuration.linesPerWheelNotch)
        let middle = CGPoint(x: geometry.viewSize.width / 2, y: geometry.viewSize.height / 2)
        move(to: middle)
        expect(session.displayOffset == 0, "the view starts at the live bottom")

        input.click(4)
        try await until("a wheel notch up") { [self] in session.displayOffset == perNotch }
        expect(true, "one notch up moves the view \(perNotch) lines into the scrollback")
        input.click(4)
        try await until("a second notch up") { [self] in session.displayOffset == 2 * perNotch }
        input.click(5)
        try await until("a wheel notch down") { [self] in session.displayOffset == perNotch }
        expect(true, "one notch down moves it \(perNotch) lines back")
        input.click(5)
        try await until("the live bottom") { [self] in session.displayOffset == 0 }
        let scrollsBefore = actionLog.count { if case .scrollViewport = $0 { true } else { false } }
        input.click(5)
        try await settle()
        try await nextFrame()
        let scrollsAfter = actionLog.count { if case .scrollViewport = $0 { true } else { false } }
        expect(
            session.displayOffset == 0 && scrollsAfter == scrollsBefore,
            "a notch down at the live bottom stays there and asks the emulator for nothing"
        )

        let top = session.scrollbackLineCount
        session.scroll(toOffset: top - 1)
        try await nextFrame()
        move(to: middle)
        input.click(4)
        try await until("the top of the scrollback") { [self] in session.displayOffset == top }
        expect(true, "a notch up one line from the top stops at the top (\(top))")
        input.click(4)
        try await settle()
        try await nextFrame()
        expect(session.displayOffset == top, "and a further notch stays there")
        session.scroll(toOffset: 0)
        try await nextFrame()
    }

    func wheelAlternateScreen() async throws {
        run("clear; seq 1 200 | less")
        try await until("less on the alternate screen") { [self] in
            PointerTerminalMode(rawValue: session.mode).contains(.alternateScreen) && lines.first == "1"
        }
        let mode = PointerTerminalMode(rawValue: session.mode)
        expect(mode.contains(.alternateScroll), "alternate scroll (DECSET 1007) is on, as Alacritty defaults")
        move(to: CGPoint(x: geometry.viewSize.width / 2, y: geometry.viewSize.height / 2))
        input.click(5)
        try await until("less to scroll down") { [self] in lines.first == "4" }
        expect(actionLog.contains(.sendCursorKeys(up: false, count: 3)),
               "a notch down sends less three cursor-down keys: its first line is now 4")
        input.click(4)
        try await until("less to scroll up") { [self] in lines.first == "1" }
        expect(actionLog.contains(.sendCursorKeys(up: true, count: 3)), "a notch up sends three cursor-up keys")
        expect(session.displayOffset == 0, "the emulator's own view did not move")
        promptMark = prompts
        pane.commitText("q")
        try await untilPrompt()
    }
}
