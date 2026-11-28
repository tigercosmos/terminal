//
//  SelectionAndLinkTests.swift
//  TerminalLinux
//

import Foundation
import SurfacePointer
import TerminalSurface
import Testing

struct SelectionTests {
    @Test func clickCountPicksTheKind() {
        for (count, kind) in [(1, SelectionKind.simple), (2, .word), (3, .line), (4, .simple)] {
            var terminal = FakeTerminal()
            let actions = terminal.send(
                .pressed(.primary, at: point(line: 2, column: 6, rightHalf: true), clickCount: count, modifiers: [])
            )
            #expect(actions == [.grabFocus, .startSelection(cell(2, 6, right: true), kind: kind)])
        }
    }

    @Test func dragUpdatesOnlyWhenTheCellOrSideChanges() {
        var terminal = FakeTerminal()
        terminal.send(.pressed(.primary, at: point(line: 1, column: 1), clickCount: 1, modifiers: []))
        #expect(terminal.send(.moved(to: point(line: 1, column: 1), modifiers: [])) == [])
        #expect(terminal.send(.moved(to: point(line: 1, column: 1, rightHalf: true), modifiers: []))
            == [.updateSelection(cell(1, 1, right: true))])
        #expect(terminal.send(.moved(to: point(line: 3, column: 0), modifiers: []))
            == [.updateSelection(cell(3, 0))])
        #expect(terminal.send(.released(.primary, at: point(line: 3, column: 0), modifiers: []))
            == [.publishPrimarySelection])
        // The button is up: motion no longer touches the selection.
        #expect(terminal.send(.moved(to: point(line: 5, column: 5), modifiers: [])) == [])
        #expect(terminal.selection == FakeTerminal.Selection(anchor: cell(1, 1), end: cell(3, 0), kind: .simple))
    }

    @Test func multiClickSelectionsFollowTheDrag() {
        var terminal = FakeTerminal()
        terminal.send(.pressed(.primary, at: point(line: 0, column: 2), clickCount: 2, modifiers: []))
        terminal.send(.moved(to: point(line: 0, column: 20), modifiers: []))
        #expect(terminal.selection == FakeTerminal.Selection(anchor: cell(0, 2), end: cell(0, 20), kind: .word))
        terminal.send(.pressed(.primary, at: point(line: 4, column: 0), clickCount: 3, modifiers: []))
        terminal.send(.moved(to: point(line: 6, column: 0), modifiers: []))
        #expect(terminal.selection == FakeTerminal.Selection(anchor: cell(4, 0), end: cell(6, 0), kind: .line))
    }

    @Test func dragPastTheEdgesClampsIntoTheGrid() {
        var terminal = FakeTerminal()
        terminal.send(.pressed(.primary, at: point(line: 10, column: 10), clickCount: 1, modifiers: []))
        // Above the view, left of it: first row, first column, left half.
        terminal.send(.moved(to: CGPoint(x: -40, y: -200), modifiers: []))
        #expect(terminal.selection?.end == cell(0, 0))
        // Below and right of the view: last row, last column, right half.
        terminal.send(.moved(to: CGPoint(x: 2_000, y: 2_000), modifiers: []))
        #expect(terminal.selection?.end == cell(23, 79, right: true))
        // Below the grid but over a column: that column on the last row.
        terminal.send(.moved(to: CGPoint(x: point(line: 0, column: 30).x, y: 1_000), modifiers: []))
        #expect(terminal.selection?.end == cell(23, 30))
    }

    @Test func plainClickDoesNotTouchPrimary() {
        var terminal = FakeTerminal()
        terminal.send(.pressed(.primary, at: point(line: 1, column: 1), clickCount: 1, modifiers: []))
        #expect(terminal.send(.released(.primary, at: point(line: 1, column: 1), modifiers: [])) == [])
        terminal.send(.pressed(.primary, at: point(line: 1, column: 1), clickCount: 2, modifiers: []))
        #expect(terminal.send(.released(.primary, at: point(line: 1, column: 1), modifiers: []))
            == [.publishPrimarySelection])
    }

    @Test func shiftClickGrowsAnExistingSelection() {
        var terminal = FakeTerminal()
        terminal.send(.pressed(.primary, at: point(line: 2, column: 4), clickCount: 1, modifiers: []))
        terminal.send(.released(.primary, at: point(line: 2, column: 4), modifiers: []))
        let actions = terminal.send(
            .pressed(.primary, at: point(line: 5, column: 9, rightHalf: true), clickCount: 1, modifiers: .shift)
        )
        #expect(actions == [.grabFocus, .extendSelection(cell(5, 9, right: true), orStart: .simple)])
        // The anchor from the first click survives; only the end moves.
        #expect(terminal.selection == FakeTerminal.Selection(
            anchor: cell(2, 4), end: cell(5, 9, right: true), kind: .simple
        ))
        #expect(terminal.send(.released(.primary, at: point(line: 5, column: 9), modifiers: .shift))
            == [.publishPrimarySelection])
    }

    @Test func shiftClickWithNothingSelectedStartsOne() {
        var terminal = FakeTerminal()
        terminal.send(.pressed(.primary, at: point(line: 3, column: 3), clickCount: 2, modifiers: .shift))
        #expect(terminal.selection == FakeTerminal.Selection(anchor: cell(3, 3), end: cell(3, 3), kind: .word))
    }

    @Test func middleClickPastesPrimary() {
        var terminal = FakeTerminal()
        #expect(terminal.send(.pressed(.middle, at: point(line: 0, column: 0), clickCount: 1, modifiers: []))
            == [.grabFocus, .pastePrimarySelection])
        #expect(terminal.send(.released(.middle, at: point(line: 0, column: 0), modifiers: [])) == [])
        // A program tracking the mouse gets the middle button instead.
        terminal.mode = [.mouseReporting, .mouseClick, .sgrMouse]
        terminal.send(.pressed(.middle, at: point(line: 0, column: 0), clickCount: 1, modifiers: []))
        terminal.send(.released(.middle, at: point(line: 0, column: 0), modifiers: []))
        #expect(terminal.primaryPastes == 1)
        #expect(String(decoding: terminal.written, as: UTF8.self) == "\u{1b}[<1;1;1M\u{1b}[<1;1;1m")
    }

    @Test func rightClickOpensTheMenuUnlessTracked() {
        var terminal = FakeTerminal()
        let where_ = point(line: 1, column: 1)
        #expect(terminal.send(.pressed(.secondary, at: where_, clickCount: 1, modifiers: []))
            == [.grabFocus, .showContextMenu(at: where_, link: nil)])
        terminal.mode = [.mouseReporting, .mouseClick]
        #expect(terminal.send(.pressed(.secondary, at: where_, clickCount: 1, modifiers: []))
            == [.grabFocus, .writeControl([0x1b, 0x5b, 0x4d, 0x22, 0x22, 0x22])])
    }
}

struct LinkTests {
    static let link = PointerLink(
        value: "https://example.com", startLine: 2, startColumn: 4, endLine: 2, endColumn: 22
    )

    private func terminalWithLink() -> FakeTerminal {
        var terminal = FakeTerminal()
        terminal.links = [Self.link]
        return terminal
    }

    @Test func hoverWithoutTheModifierLooksNothingUp() {
        var terminal = terminalWithLink()
        #expect(terminal.send(.entered(at: point(line: 2, column: 5), modifiers: [])) == [])
        #expect(terminal.send(.moved(to: point(line: 2, column: 6), modifiers: [])) == [])
        #expect(terminal.linkLookups == 0)
        #expect(terminal.controller.hoveredLink == nil)
    }

    @Test func hoverWithControlUnderlinesAndPoints() {
        var terminal = terminalWithLink()
        #expect(terminal.send(.moved(to: point(line: 2, column: 5), modifiers: .control))
            == [.setHoveredLink(Self.link), .setPointerShape(.link)])
        // Still on the same link: nothing to change.
        #expect(terminal.send(.moved(to: point(line: 2, column: 20), modifiers: .control)) == [])
        #expect(terminal.send(.moved(to: point(line: 3, column: 5), modifiers: .control))
            == [.setHoveredLink(nil), .setPointerShape(.terminal)])
    }

    @Test func pressingAndReleasingControlInPlace() {
        var terminal = terminalWithLink()
        terminal.send(.moved(to: point(line: 2, column: 5), modifiers: []))
        #expect(terminal.send(.modifiersChanged(.control)) == [.setHoveredLink(Self.link), .setPointerShape(.link)])
        #expect(terminal.send(.modifiersChanged([])) == [.setHoveredLink(nil), .setPointerShape(.terminal)])
    }

    @Test func leavingClearsTheHover() {
        var terminal = terminalWithLink()
        terminal.send(.moved(to: point(line: 2, column: 5), modifiers: .control))
        #expect(terminal.send(.left) == [.setHoveredLink(nil), .setPointerShape(.terminal)])
        // Control pressed outside the pane lights nothing.
        #expect(terminal.send(.modifiersChanged(.control)) == [])
    }

    @Test func textMovingUnderAStillPointerIsRevalidated() {
        var terminal = terminalWithLink()
        terminal.send(.moved(to: point(line: 2, column: 5), modifiers: .control))
        terminal.links = []
        #expect(terminal.revalidate() == [.setHoveredLink(nil), .setPointerShape(.terminal)])
    }

    @Test func controlClickOpensInsteadOfSelecting() {
        var terminal = terminalWithLink()
        #expect(terminal.send(.pressed(.primary, at: point(line: 2, column: 5), clickCount: 1, modifiers: .control))
            == [.grabFocus, .openLink(Self.link)])
        #expect(terminal.send(.released(.primary, at: point(line: 2, column: 5), modifiers: .control)) == [])
        #expect(terminal.selection == nil)
    }

    @Test func plainClickOnALinkSelects() {
        var terminal = terminalWithLink()
        #expect(terminal.send(.pressed(.primary, at: point(line: 2, column: 5), clickCount: 1, modifiers: []))
            == [.grabFocus, .startSelection(cell(2, 5), kind: .simple)])
        #expect(terminal.linkLookups == 0)
    }

    @Test func controlClickOffALinkFallsThrough() {
        var terminal = terminalWithLink()
        #expect(terminal.send(.pressed(.primary, at: point(line: 9, column: 5), clickCount: 1, modifiers: .control))
            == [.grabFocus, .startSelection(cell(9, 5), kind: .simple)])
        terminal.mode = [.mouseReporting, .mouseClick, .sgrMouse]
        terminal.send(.pressed(.primary, at: point(line: 9, column: 5), clickCount: 1, modifiers: .control))
        #expect(terminal.written == csi("<16;6;10M"))
    }

    @Test func controlClickOpensEvenWhileTracked() {
        var terminal = terminalWithLink()
        terminal.mode = [.mouseReporting, .mouseClick, .sgrMouse]
        #expect(terminal.send(.pressed(.primary, at: point(line: 2, column: 5), clickCount: 1, modifiers: .control))
            == [.grabFocus, .openLink(Self.link)])
        #expect(terminal.written.isEmpty)
    }

    @Test func contextMenuOffersTheLinkOnlyWithControl() {
        var terminal = terminalWithLink()
        let where_ = point(line: 2, column: 5)
        #expect(terminal.send(.pressed(.secondary, at: where_, clickCount: 1, modifiers: .control))
            == [.grabFocus, .showContextMenu(at: where_, link: Self.link)])
        #expect(terminal.send(.pressed(.secondary, at: where_, clickCount: 1, modifiers: []))
            == [.grabFocus, .showContextMenu(at: where_, link: nil)])
    }

    @Test func noHoverDuringADrag() {
        var terminal = terminalWithLink()
        terminal.send(.pressed(.primary, at: point(line: 0, column: 0), clickCount: 1, modifiers: []))
        #expect(terminal.send(.moved(to: point(line: 2, column: 5), modifiers: .control))
            == [.updateSelection(cell(2, 5))])
        #expect(terminal.send(.modifiersChanged(.control)) == [])
    }
}

struct GDKDecodingTests {
    @Test func modifierState() {
        // GDK_SHIFT_MASK | GDK_LOCK_MASK | GDK_CONTROL_MASK | GDK_ALT_MASK |
        // GDK_BUTTON1_MASK | GDK_SUPER_MASK
        let state: UInt32 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 8) | (1 << 26)
        #expect(PointerModifiers(gdkState: state) == [.shift, .control, .alt, .superKey])
        #expect(PointerModifiers(gdkState: 1 << 1) == [])
    }

    @Test func buttons() {
        #expect(PointerButton(gdkButton: 1) == .primary)
        #expect(PointerButton(gdkButton: 2) == .middle)
        #expect(PointerButton(gdkButton: 3) == .secondary)
        #expect(PointerButton(gdkButton: 8) == nil)
    }
}
