//
//  MouseReportTests.swift
//  TerminalLinux
//

import Foundation
import SurfacePointer
import TerminalSurface
import Testing

// Expected bytes follow xterm's ctlseqs, "Mouse Tracking": normal tracking
// sends `CSI M Cb Cx Cy` with each value plus 32 and 1-based coordinates, a
// release as button 3; SGR (1006) sends `CSI < Cb ; Cx ; Cy` and `M` for a
// press, `m` for a release that keeps the button. Buttons are 0, 1, 2; wheel
// up and down 64 and 65; motion adds 32; Shift 4, Meta 8, Control 16.

private let click: PointerTerminalMode = [.mouseReporting, .mouseClick]
private let drag: PointerTerminalMode = [.mouseReporting, .mouseDrag]
private let motion: PointerTerminalMode = [.mouseReporting, .mouseMotion]

struct MouseReportEncodingTests {
    @Test func legacyPressAndReleaseAtTheOrigin() {
        // Cb = 0 + 32 = ' ', Cx = Cy = 1 + 32 = '!'.
        #expect(MouseReport.encode(code: 0, column: 0, row: 0, modifiers: 0, released: false, mode: click)
            == [0x1b, 0x5b, 0x4d, 0x20, 0x21, 0x21])
        // A release is button 3 whatever was pressed: '#'.
        #expect(MouseReport.encode(code: 2, column: 4, row: 9, modifiers: 0, released: true, mode: click)
            == [0x1b, 0x5b, 0x4d, 0x23, 0x25, 0x2a])
    }

    @Test func sgrPressAndReleaseKeepTheButton() {
        let sgr = click.union(.sgrMouse)
        #expect(MouseReport.encode(code: 0, column: 0, row: 0, modifiers: 0, released: false, mode: sgr)
            == csi("<0;1;1M"))
        #expect(MouseReport.encode(code: 2, column: 4, row: 9, modifiers: 0, released: true, mode: sgr)
            == csi("<2;5;10m"))
    }

    @Test func legacyCoordinatesEndAt223() {
        // Column 222 is x = 223, the last that fits: 223 + 32 = 255.
        #expect(MouseReport.encode(code: 0, column: 222, row: 222, modifiers: 0, released: false, mode: click)
            == [0x1b, 0x5b, 0x4d, 0x20, 0xff, 0xff])
        #expect(MouseReport.encode(code: 0, column: 223, row: 0, modifiers: 0, released: false, mode: click) == nil)
        #expect(MouseReport.encode(code: 0, column: 0, row: 223, modifiers: 0, released: false, mode: click) == nil)
        // SGR is decimal, so it has no such edge.
        #expect(MouseReport.encode(code: 0, column: 300, row: 400, modifiers: 0, released: false, mode: click.union(.sgrMouse))
            == csi("<0;301;401M"))
    }

    @Test func modifierBits() {
        #expect(MouseReport.modifierBits([]) == 0)
        #expect(MouseReport.modifierBits(.shift) == 4)
        #expect(MouseReport.modifierBits(.alt) == 8)
        #expect(MouseReport.modifierBits(.control) == 16)
        #expect(MouseReport.modifierBits([.shift, .alt, .control]) == 28)
        // The protocol has no bit for Super.
        #expect(MouseReport.modifierBits(.superKey) == 0)
        // Wheel down with every modifier: 65 + 28 + 32 = 125 '}'.
        #expect(MouseReport.encode(code: 65, column: 0, row: 0, modifiers: 28, released: false, mode: click)
            == [0x1b, 0x5b, 0x4d, 0x7d, 0x21, 0x21])
    }

    @Test func nothingWithoutTracking() {
        #expect(MouseReport.encode(code: 0, column: 0, row: 0, modifiers: 0, released: false, mode: .sgrMouse) == nil)
        #expect(MouseReport.encode(code: 0, column: 0, row: 0, modifiers: 0, released: false, mode: []) == nil)
    }
}

struct MouseReportModeTests {
    @Test func clickTrackingReportsPressAndReleaseOnly() {
        var terminal = FakeTerminal()
        terminal.mode = click
        terminal.send(.moved(to: point(line: 2, column: 3), modifiers: []))
        #expect(terminal.written.isEmpty)

        let pressed = terminal.send(.pressed(.primary, at: point(line: 2, column: 3), clickCount: 1, modifiers: []))
        #expect(pressed == [.grabFocus, .writeControl([0x1b, 0x5b, 0x4d, 0x20, 0x24, 0x23])])
        // 1000 does not report drags.
        terminal.send(.moved(to: point(line: 5, column: 7), modifiers: []))
        terminal.send(.released(.primary, at: point(line: 5, column: 7), modifiers: []))
        #expect(terminal.written == [0x1b, 0x5b, 0x4d, 0x20, 0x24, 0x23, 0x1b, 0x5b, 0x4d, 0x23, 0x28, 0x26])
        #expect(terminal.selection == nil)
        #expect(terminal.primaryPublishes == 0)
    }

    @Test func dragTrackingReportsMotionWithAButtonHeld() {
        var terminal = FakeTerminal()
        terminal.mode = drag.union(.sgrMouse)
        terminal.send(.moved(to: point(line: 0, column: 0), modifiers: []))
        terminal.send(.pressed(.primary, at: point(line: 1, column: 1), clickCount: 1, modifiers: []))
        // Within the pressed cell: nothing new to say.
        terminal.send(.moved(to: point(line: 1, column: 1, rightHalf: true), modifiers: []))
        terminal.send(.moved(to: point(line: 1, column: 2), modifiers: []))
        terminal.send(.released(.primary, at: point(line: 1, column: 2), modifiers: []))
        terminal.send(.moved(to: point(line: 3, column: 3), modifiers: []))
        #expect(String(decoding: terminal.written, as: UTF8.self)
            == "\u{1b}[<0;2;2M\u{1b}[<32;3;2M\u{1b}[<0;3;2m")
    }

    @Test func legacyDragIsButtonPlusMotion() {
        var terminal = FakeTerminal()
        terminal.mode = drag
        terminal.send(.pressed(.middle, at: point(line: 0, column: 0), clickCount: 1, modifiers: []))
        terminal.send(.moved(to: point(line: 0, column: 1), modifiers: []))
        // Middle press '!', middle drag 1 + 32 + 32 = 65 'A'.
        #expect(terminal.written == [0x1b, 0x5b, 0x4d, 0x21, 0x21, 0x21, 0x1b, 0x5b, 0x4d, 0x41, 0x22, 0x21])
        #expect(terminal.primaryPastes == 0)
    }

    @Test func anyMotionTrackingReportsHoverOncePerCell() {
        var terminal = FakeTerminal()
        terminal.mode = motion.union(.sgrMouse)
        terminal.send(.entered(at: point(line: 0, column: 0), modifiers: []))
        #expect(terminal.written.isEmpty)
        terminal.send(.moved(to: point(line: 4, column: 9), modifiers: []))
        terminal.send(.moved(to: point(line: 4, column: 9, rightHalf: true), modifiers: []))
        terminal.send(.moved(to: point(line: 4, column: 10), modifiers: []))
        #expect(String(decoding: terminal.written, as: UTF8.self) == "\u{1b}[<35;10;5M\u{1b}[<35;11;5M")
    }

    @Test func legacyHoverMotion() {
        var terminal = FakeTerminal()
        terminal.mode = motion
        terminal.send(.moved(to: point(line: 0, column: 0), modifiers: []))
        // 35 + 32 = 67 'C'.
        #expect(terminal.written == [0x1b, 0x5b, 0x4d, 0x43, 0x21, 0x21])
    }

    @Test func anyMotionAlsoReportsDrags() {
        var terminal = FakeTerminal()
        terminal.mode = motion.union(.sgrMouse)
        terminal.send(.pressed(.secondary, at: point(line: 0, column: 0), clickCount: 1, modifiers: []))
        terminal.send(.moved(to: point(line: 1, column: 0), modifiers: []))
        terminal.send(.released(.secondary, at: point(line: 1, column: 0), modifiers: []))
        #expect(String(decoding: terminal.written, as: UTF8.self)
            == "\u{1b}[<2;1;1M\u{1b}[<34;1;2M\u{1b}[<2;1;2m")
    }

    @Test func modifiersRideAlong() {
        var terminal = FakeTerminal()
        terminal.mode = click.union(.sgrMouse)
        terminal.send(.pressed(.primary, at: point(line: 0, column: 0), clickCount: 1, modifiers: .control))
        terminal.send(.released(.primary, at: point(line: 0, column: 0), modifiers: [.control, .alt]))
        #expect(String(decoding: terminal.written, as: UTF8.self) == "\u{1b}[<16;1;1M\u{1b}[<24;1;1m")
    }

    @Test func shiftBypassesTracking() {
        var terminal = FakeTerminal()
        terminal.mode = motion.union(.sgrMouse)
        terminal.send(.moved(to: point(line: 0, column: 0), modifiers: .shift))
        terminal.send(.pressed(.primary, at: point(line: 1, column: 1), clickCount: 1, modifiers: .shift))
        terminal.send(.moved(to: point(line: 1, column: 4), modifiers: .shift))
        terminal.send(.released(.primary, at: point(line: 1, column: 4), modifiers: .shift))
        #expect(terminal.written.isEmpty)
        // Shift-click with nothing selected starts a selection, and the drag
        // grows it.
        #expect(terminal.selection == FakeTerminal.Selection(anchor: cell(1, 1), end: cell(1, 4), kind: .simple))
        #expect(terminal.primaryPublishes == 1)

        #expect(terminal.send(.pressed(.middle, at: point(line: 0, column: 0), clickCount: 1, modifiers: .shift))
            == [.grabFocus, .pastePrimarySelection])
        #expect(terminal.send(.pressed(.secondary, at: point(line: 0, column: 0), clickCount: 1, modifiers: .shift))
            == [.grabFocus, .showContextMenu(at: point(line: 0, column: 0), link: nil)])
        #expect(terminal.written.isEmpty)
    }

    @Test func shiftMidDragStillReportsTheDrag() {
        var terminal = FakeTerminal()
        terminal.mode = drag.union(.sgrMouse)
        terminal.send(.pressed(.primary, at: point(line: 0, column: 0), clickCount: 1, modifiers: []))
        terminal.send(.moved(to: point(line: 0, column: 1), modifiers: .shift))
        terminal.send(.released(.primary, at: point(line: 0, column: 1), modifiers: .shift))
        #expect(String(decoding: terminal.written, as: UTF8.self)
            == "\u{1b}[<0;1;1M\u{1b}[<36;2;1M\u{1b}[<4;2;1m")
        #expect(terminal.selection == nil)
    }

    @Test func wheelReportsAtThePointer() {
        var terminal = FakeTerminal()
        terminal.mode = click.union(.sgrMouse)
        terminal.send(.moved(to: point(line: 3, column: 5), modifiers: []))
        // One detent up is three rows, so three reports.
        terminal.scroll(.wheel(notches: -1))
        #expect(String(decoding: terminal.written, as: UTF8.self)
            == String(repeating: "\u{1b}[<64;6;4M", count: 3))

        terminal.written = []
        terminal.scroll(.wheel(notches: 1), modifiers: .shift)
        // Shift does not bypass the wheel: 65 + 4.
        #expect(String(decoding: terminal.written, as: UTF8.self)
            == String(repeating: "\u{1b}[<69;6;4M", count: 3))
        #expect(terminal.displayOffset == 0)
    }

    @Test func legacyWheelDown() {
        var terminal = FakeTerminal()
        terminal.mode = click
        terminal.controller.configuration.linesPerWheelNotch = 1
        terminal.send(.moved(to: point(line: 0, column: 0), modifiers: []))
        terminal.scroll(.wheel(notches: 1))
        // 65 + 32 = 97 'a'.
        #expect(terminal.written == [0x1b, 0x5b, 0x4d, 0x61, 0x21, 0x21])
    }

    @Test func wheelWithoutAKnownPointerReportsAtTheCentre() {
        var terminal = FakeTerminal()
        terminal.mode = click.union(.sgrMouse)
        terminal.controller.configuration.linesPerWheelNotch = 1
        terminal.scroll(.wheel(notches: -1))
        #expect(terminal.written == csi("<64;41;13M"))
    }

    @Test func touchpadReportsAccumulateToWholeRows() {
        var terminal = FakeTerminal()
        terminal.mode = click.union(.sgrMouse)
        terminal.send(.moved(to: point(line: 0, column: 0), modifiers: []))
        // 0.4 units is 4 points, a quarter row: the fourth makes one.
        for _ in 0..<3 { terminal.scroll(.smooth(units: -0.4)) }
        #expect(terminal.written.isEmpty)
        terminal.scroll(.smooth(units: -0.4))
        #expect(terminal.written == csi("<64;1;1M"))
    }
}
