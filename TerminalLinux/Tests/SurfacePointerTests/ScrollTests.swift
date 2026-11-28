//
//  ScrollTests.swift
//  TerminalLinux
//

import Foundation
import SurfacePointer
import TerminalSurface
import Testing

/// Scrolls a primary screen with `scrollback` lines of history, starting
/// `offset` lines back, through `deltas` touchpad steps.
private func glide(
    _ deltas: [CGFloat], scrollback: Int = 100, offset: Int = 0
) -> FakeTerminal {
    var terminal = FakeTerminal()
    terminal.scrollbackLines = scrollback
    terminal.displayOffset = offset
    for delta in deltas { terminal.scroll(.smooth(units: delta)) }
    return terminal
}

struct ScrollbackTests {
    @Test func wheelNotchScrollsThreeRows() {
        var terminal = FakeTerminal()
        terminal.scrollbackLines = 100
        #expect(terminal.send(.scrolled(.wheel(notches: -1), modifiers: [])) == [.scrollViewport(lines: 3)])
        #expect(terminal.send(.scrolled(.wheel(notches: 1), modifiers: [])) == [.scrollViewport(lines: -3)])
        #expect(terminal.displayOffset == 0)
        // At the live bottom, down goes nowhere.
        #expect(terminal.send(.scrolled(.wheel(notches: 1), modifiers: [])) == [])
    }

    @Test func aPartRowUpFromTheBottomRevealsTheRowBelow() {
        var terminal = FakeTerminal()
        terminal.scrollbackLines = 100
        // 0.5 units is 5 points: one row back, drawn 11 points high, so the
        // net movement is the 5 asked for.
        #expect(terminal.send(.scrolled(.smooth(units: -0.5), modifiers: []))
            == [.scrollViewport(lines: 1), .setSubrowOffset(11)])
        #expect(terminal.controller.frameTranslationY(displayOffset: 1) == -11)
        // Back down by the same amount lands exactly on the live bottom.
        #expect(terminal.send(.scrolled(.smooth(units: 0.5), modifiers: []))
            == [.scrollViewport(lines: -1), .setSubrowOffset(0)])
    }

    @Test func manySmallStepsEqualOneLargeOne() {
        let up = glide(Array(repeating: -0.03, count: 100))
        let upOnce = glide([-3])
        #expect(up.displayOffset == upOnce.displayOffset)
        #expect(up.controller.subrowOffset == upOnce.controller.subrowOffset)
        // 30 points is one row and 14 points: two rows back, drawn 2 high.
        #expect(upOnce.displayOffset == 2)
        #expect(upOnce.controller.subrowOffset == 2)

        let down = glide(Array(repeating: 0.13, count: 37), offset: 50)
        let downOnce = glide([4.81], offset: 50)
        #expect(down.displayOffset == downOnce.displayOffset)
        #expect(down.controller.subrowOffset == downOnce.controller.subrowOffset)
        // 48.1 points from row 50 is 3.006 rows: the viewport moves to row 47
        // and stays drawn 0.1 point high — under half a pixel at scale 2.
        #expect(downOnce.displayOffset == 47)
        #expect(downOnce.controller.subrowOffset == 0)
    }

    @Test func stepsBelowHalfAPixelStillAddUp() {
        // 1/64 unit is 0.15625 points, under half a pixel at scale 2, and
        // exact in binary. Measured from the snapped offset, as on macOS, each
        // step would round away; the exact remainder keeps all 128: 20 points,
        // two rows back drawn 12 high.
        let terminal = glide(Array(repeating: -1.0 / 64, count: 128))
        #expect(terminal.displayOffset == 2)
        #expect(terminal.controller.subrowOffset == 12)
    }

    @Test func theTopClampsWithoutBankingDistance() {
        var terminal = glide([-100], scrollback: 5)
        #expect(terminal.displayOffset == 5)
        #expect(terminal.controller.subrowOffset == 0)
        // The 920 points asked past the top are gone: 4 points down moves 4.
        #expect(terminal.send(.scrolled(.smooth(units: 0.4), modifiers: [])) == [.setSubrowOffset(4)])
        #expect(terminal.displayOffset == 5)
    }

    @Test func theBottomStaysRowAligned() {
        var terminal = glide([], offset: 1)
        terminal.scrollbackLines = 100
        #expect(terminal.send(.scrolled(.smooth(units: 10), modifiers: [])) == [.scrollViewport(lines: -1)])
        #expect(terminal.controller.subrowOffset == 0)
        #expect(terminal.send(.scrolled(.smooth(units: 10), modifiers: [])) == [])
    }

    @Test func noScrollbackNoMotion() {
        var terminal = FakeTerminal()
        #expect(terminal.send(.scrolled(.smooth(units: -0.5), modifiers: [])) == [])
        #expect(terminal.send(.scrolled(.wheel(notches: -1), modifiers: [])) == [])
    }

    @Test func jumpingToTheBottomDropsTheShift() {
        var terminal = glide([-0.5])
        #expect(terminal.controller.subrowOffset == 11)
        // Typing scrolled the emulator to the bottom behind the pointer's back.
        #expect(terminal.controller.frameTranslationY(displayOffset: 0) == 0)
        #expect(terminal.controller.subrowOffset == 0)

        var jumped = glide([-0.5], offset: 10)
        _ = jumped.controller.viewportJumped()
        #expect(jumped.controller.frameTranslationY(displayOffset: 30) == 0)
    }

    @Test func theShiftSnapsToDevicePixels() {
        #expect(SubrowScroll.snapped(5.3, cellHeight: 16, scale: 2) == 5.5)
        #expect(SubrowScroll.snapped(5.3, cellHeight: 16, scale: 1) == 5)
        #expect(SubrowScroll.snapped(-1, cellHeight: 16, scale: 2) == 0)
        #expect(SubrowScroll.snapped(17, cellHeight: 16, scale: 2) == 16)
    }

    @Test func aClickDuringAShiftLandsOnTheRowUnderIt() {
        var terminal = glide([-0.6], offset: 10)
        // 6 points up from row 10: row 11, drawn 10 points high.
        #expect(terminal.displayOffset == 11)
        #expect(terminal.controller.subrowOffset == 10)
        // Without the shift this point is the bottom half of row 3; drawn 10
        // points higher, row 4 is what is under it.
        let pressed = CGPoint(x: point(line: 3, column: 2).x, y: 8 + 3 * 16 + 8)
        terminal.send(.pressed(.primary, at: pressed, clickCount: 1, modifiers: []))
        #expect(terminal.selection?.anchor == cell(4, 2))
    }
}

struct AlternateScreenScrollTests {
    @Test func alternateScrollSendsCursorKeys() {
        var terminal = FakeTerminal()
        terminal.mode = [.alternateScreen, .alternateScroll]
        #expect(terminal.send(.scrolled(.wheel(notches: 1), modifiers: []))
            == [.sendCursorKeys(up: false, count: 3)])
        #expect(terminal.send(.scrolled(.wheel(notches: -1), modifiers: []))
            == [.sendCursorKeys(up: true, count: 3)])
    }

    @Test func touchpadAccumulatesToWholeKeys() {
        var terminal = FakeTerminal()
        terminal.mode = [.alternateScreen, .alternateScroll]
        // Six points a step is three eighths of a row.
        var keys: [PointerAction] = []
        for _ in 0..<8 { keys += terminal.send(.scrolled(.smooth(units: -0.6), modifiers: [])) }
        #expect(keys == [.sendCursorKeys(up: true, count: 1), .sendCursorKeys(up: true, count: 1),
                         .sendCursorKeys(up: true, count: 1)])
        // Reversing by under a row sends nothing yet.
        #expect(terminal.send(.scrolled(.smooth(units: 0.6), modifiers: [])) == [])
    }

    @Test func aFlickIsCappedAtFifty() {
        var terminal = FakeTerminal()
        terminal.mode = [.alternateScreen, .alternateScroll]
        #expect(terminal.send(.scrolled(.wheel(notches: -20), modifiers: []))
            == [.sendCursorKeys(up: true, count: 50)])
    }

    @Test func withoutAlternateScrollTheAltScreenStaysPut() {
        var terminal = FakeTerminal()
        terminal.mode = [.alternateScreen]
        #expect(terminal.send(.scrolled(.wheel(notches: -1), modifiers: [])) == [])
        #expect(terminal.send(.scrolled(.smooth(units: -3), modifiers: [])) == [])
    }

    @Test func mouseTrackingWinsOverAlternateScroll() {
        var terminal = FakeTerminal()
        terminal.mode = [.alternateScreen, .alternateScroll, .mouseReporting, .mouseClick, .sgrMouse]
        terminal.send(.moved(to: point(line: 0, column: 0), modifiers: []))
        terminal.scroll(.wheel(notches: 1))
        #expect(terminal.cursorKeys.isEmpty)
        #expect(terminal.written == csi("<65;1;1M") + csi("<65;1;1M") + csi("<65;1;1M"))
    }
}

struct KineticGlideTests {
    @Test func theGlideCoversVelocityOverFriction() {
        var glide = KineticGlide(velocity: 50, startTime: 10, friction: 4, stopSpeed: 1)
        var total: CGFloat = 0
        var time = 10.0
        var finished = false
        while !finished, time < 20 {
            time += 1.0 / 60
            let step = glide.advance(to: time)
            total += step.units
            finished = step.finished
        }
        #expect(finished)
        // 50 / 4 = 12.5, less the tail below the stop speed (1 / 4).
        #expect(abs(total - 12.25) < 0.05)
        let repeated = glide.advance(to: time)
        #expect(repeated.units == 0 && repeated.finished)
    }

    @Test func decelerateRunsOnTicksUntilItStops() {
        var terminal = FakeTerminal()
        terminal.scrollbackLines = 1_000
        #expect(terminal.send(.decelerate(velocity: -50, time: 0)) == [.startTicks])
        var time = 0.0
        var stopped = false
        while !stopped, time < 10 {
            time += 1.0 / 60
            stopped = terminal.send(.tick(time: time)).contains(.stopTicks)
        }
        #expect(stopped)
        // About 122 points back at 16 a row.
        #expect(terminal.displayOffset == 8)
    }

    @Test func aPressOrFingersStopTheGlide() {
        var terminal = FakeTerminal()
        terminal.scrollbackLines = 1_000
        terminal.send(.decelerate(velocity: -50, time: 0))
        #expect(terminal.send(.scrollBegan) == [.stopTicks])
        terminal.send(.decelerate(velocity: -50, time: 1))
        #expect(terminal.send(.pressed(.primary, at: point(line: 0, column: 0), clickCount: 1, modifiers: []))
            .first == .stopTicks)
        #expect(terminal.send(.tick(time: 2)) == [.stopTicks])
    }

    @Test func aSlowReleaseDoesNotGlide() {
        var terminal = FakeTerminal()
        #expect(terminal.send(.decelerate(velocity: 0.5, time: 0)) == [])
    }

    /// A flick into history that is still gliding, a few rows back.
    private func glidingTerminal() -> FakeTerminal {
        var terminal = FakeTerminal()
        terminal.scrollbackLines = 1_000
        terminal.send(.decelerate(velocity: -1_000, time: 0))
        terminal.send(.tick(time: 0.05))
        #expect(terminal.displayOffset > 0)
        return terminal
    }

    @Test func aProgramTakingTheAlternateScreenEndsTheGlide() {
        var terminal = glidingTerminal()
        // What a full-screen program switching in leaves behind: its own
        // screen, no history, and the wheel turned into arrow keys for it.
        terminal.mode = [.alternateScreen, .alternateScroll]
        terminal.displayOffset = 0
        terminal.scrollbackLines = 0
        #expect(terminal.send(.tick(time: 0.1)) == [.stopTicks])
        #expect(terminal.send(.tick(time: 0.15)) == [.stopTicks])
        #expect(terminal.cursorKeys.isEmpty && terminal.written.isEmpty)
    }

    @Test func aProgramTakingTheMouseEndsTheGlide() {
        var terminal = glidingTerminal()
        let offset = terminal.displayOffset
        terminal.mode = [.mouseReporting, .mouseClick, .sgrMouse]
        #expect(terminal.send(.tick(time: 0.1)) == [.stopTicks])
        #expect(terminal.written.isEmpty && terminal.displayOffset == offset)
    }

    @Test func aViewportMovedByAnythingElseEndsTheGlide() {
        // Output or `clear` put it back at the bottom, already row-aligned.
        var reset = glidingTerminal()
        reset.displayOffset = 0
        #expect(reset.send(.tick(time: 0.1)) == [.stopTicks])
        #expect(reset.displayOffset == 0)

        // Or moved it toward the bottom within the scrollback.
        var moved = glidingTerminal()
        moved.displayOffset -= 1
        let offset = moved.displayOffset
        #expect(moved.send(.tick(time: 0.1)) == [.stopTicks])
        #expect(moved.displayOffset == offset)
    }

    @Test func outputUnderAScrolledBackViewportDoesNotEndTheGlide() {
        var terminal = glidingTerminal()
        // Three new lines from a command that is still printing: the emulator
        // keeps the text on screen still by raising the offset under it.
        terminal.displayOffset += 3
        let before = terminal.displayOffset
        #expect(!terminal.send(.tick(time: 0.1)).contains(.stopTicks))
        #expect(terminal.displayOffset >= before)
        // And the glide then follows from where the output left it.
        #expect(!terminal.send(.tick(time: 0.12)).contains(.stopTicks))
    }

    @Test func theGlideOwnMotionDoesNotEndIt() {
        var terminal = glidingTerminal()
        var time = 0.05
        var offsets: [Int] = []
        while time < 0.5 {
            time += 1.0 / 60
            #expect(!terminal.send(.tick(time: time)).contains(.stopTicks))
            offsets.append(terminal.displayOffset)
        }
        // Still going, and every tick moved it further back.
        #expect(offsets == offsets.sorted() && offsets.last! > offsets.first!)
    }

    @Test func aGlideOnTheAlternateScreenStaysThere() {
        // Started over a program that takes arrow keys, it keeps sending
        // them; the viewport never moves, so that is no reason to stop.
        var terminal = FakeTerminal()
        terminal.mode = [.alternateScreen, .alternateScroll]
        terminal.send(.decelerate(velocity: -100, time: 0))
        var time = 0.0
        for _ in 0..<10 {
            time += 1.0 / 60
            #expect(!terminal.send(.tick(time: time)).contains(.stopTicks))
        }
        #expect(!terminal.cursorKeys.isEmpty)
        // And ends when the program hands the primary screen back.
        terminal.mode = []
        terminal.scrollbackLines = 1_000
        let keys = terminal.cursorKeys.count
        #expect(terminal.send(.tick(time: time + 0.1)) == [.stopTicks])
        #expect(terminal.cursorKeys.count == keys && terminal.displayOffset == 0)
    }
}

struct GeometryEdgeTests {
    @Test func paddingClampsToTheNearestCell() {
        var terminal = FakeTerminal()
        terminal.send(.pressed(.primary, at: .zero, clickCount: 1, modifiers: []))
        #expect(terminal.selection?.anchor == cell(0, 0))
        terminal.send(.pressed(.primary, at: CGPoint(x: 660, y: 400), clickCount: 1, modifiers: []))
        #expect(terminal.selection?.anchor == cell(23, 79, right: true))
    }

    @Test func aOneCellGrid() {
        var terminal = FakeTerminal()
        terminal.geometry = PaneGeometry(viewSize: CGSize(width: 12, height: 10), metrics: standardMetrics)
        #expect(terminal.geometry.rows == 1 && terminal.geometry.columns == 1)
        terminal.mode = [.mouseReporting, .mouseClick]
        terminal.send(.pressed(.primary, at: CGPoint(x: 300, y: -300), clickCount: 1, modifiers: []))
        #expect(terminal.written == [0x1b, 0x5b, 0x4d, 0x20, 0x21, 0x21])
        // The wheel's fallback cell, with no pointer known, is the same one.
        var fresh = FakeTerminal()
        fresh.geometry = terminal.geometry
        fresh.mode = [.mouseReporting, .mouseClick, .sgrMouse]
        fresh.controller.configuration.linesPerWheelNotch = 1
        fresh.scroll(.wheel(notches: -1))
        #expect(fresh.written == csi("<64;1;1M"))
    }

    @Test func zeroCellHeightScrollsNothing() {
        var terminal = FakeTerminal()
        terminal.scrollbackLines = 10
        terminal.geometry.metrics.cellHeight = 0
        #expect(terminal.send(.scrolled(.wheel(notches: -1), modifiers: [])) == [])
    }
}
