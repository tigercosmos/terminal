//
//  PaneOverlayModelTests.swift
//  TerminalLinux
//

import Foundation
import TerminalPane
import Testing

@testable import ShellSessions

/// The overlay scrollbar's and the progress bar's geometry and rules — what
/// the macOS `OverlayScrollbarView` and `GhosttyTerminalProgressBarView`
/// decide — without a window. The drawing and the pointer through GTK are
/// the shell check's (`--shell-check`, "the overlay scrollbar and the
/// progress bar").
struct OverlayScrollbarModelTests {
    /// A strip 406 points tall: a 400-point track between the 3-point insets.
    private let height = 406.0

    private func shown(position: Double, proportion: Double) -> OverlayScrollbarModel {
        var model = OverlayScrollbarModel()
        _ = model.update(position: position, proportion: proportion, active: true)
        model.reveal()
        return model
    }

    // MARK: - Updates

    @Test func aMoveRevealsAndNothingToScrollHides() {
        var model = OverlayScrollbarModel()
        let moved = model.update(position: 1, proportion: 0.5, active: true)
        #expect(moved == .reveal)
        model.reveal()
        let repeated = model.update(position: 1, proportion: 0.5, active: true)
        #expect(repeated == .none, "the same report again")
        #expect(model.isShown)
        let emptied = model.update(position: 1, proportion: 1, active: false)
        #expect(emptied == .hide)
        #expect(!model.isShown && !model.isActive && !model.takesPointer(at: CGPoint(x: 395, y: 10), paneWidth: 400, paneHeight: 400, opacity: 1))
    }

    @Test func positionAndProportionAreClamped() {
        var model = OverlayScrollbarModel()
        _ = model.update(position: 1.7, proportion: 0, active: true)
        #expect(model.position == 1)
        #expect(model.proportion == 0.01)
        _ = model.update(position: -3, proportion: 4, active: true)
        #expect(model.position == 0 && model.proportion == 1)
    }

    /// The pane's echoes of a drag land on whole rows; taken while dragging
    /// they would pull the thumb away from the pointer.
    @Test func whileDraggingThePaneDoesNotMoveTheThumb() {
        var model = shown(position: 1, proportion: 0.25)
        _ = model.press(atY: height / 2, height: height)
        let dragged = model.position
        _ = model.update(position: 0.9, proportion: 0.2, active: true)
        #expect(model.position == dragged)
        #expect(model.proportion == 0.2, "the length still follows the scrollback")
        model.release()
        _ = model.update(position: 0.9, proportion: 0.2, active: true)
        #expect(model.position == 0.9)
    }

    // MARK: - Geometry

    @Test func thumbLengthFollowsTheProportionWithinItsBounds() {
        #expect(shown(position: 0, proportion: 0.25).thumbLength(height: height) == 100)
        #expect(shown(position: 0, proportion: 0.01).thumbLength(height: height) == 24, "never under 24 points")
        // A strip shorter than the minimum: the thumb is the whole track.
        #expect(shown(position: 0, proportion: 0.01).thumbLength(height: 20) == 14)
        #expect(OverlayScrollbarModel.trackLength(height: 4) == 0)
    }

    @Test func thumbSitsAtItsPositionInsetFromTheRightEdge() {
        let top = shown(position: 0, proportion: 0.25).thumbRect(height: height)
        #expect(top == CGRect(x: 6, y: 3, width: 5, height: 100))
        let bottom = shown(position: 1, proportion: 0.25).thumbRect(height: height)
        #expect(bottom.minY == 303 && bottom.maxY == 403, "one inset above the bottom edge")
        let middle = shown(position: 0.5, proportion: 0.25).thumbRect(height: height)
        #expect(middle.minY == 153)
    }

    @Test func hoverWidensAndDarkensTheThumb() {
        var model = shown(position: 0, proportion: 0.25)
        #expect(model.thumbAlpha == 0.35)
        let entered = model.pointerMoved(inStrip: true)
        #expect(entered)
        #expect(model.isHovering)
        #expect(model.thumbRect(height: height) == CGRect(x: 3, y: 3, width: 8, height: 100))
        #expect(model.thumbAlpha == 0.5)
        let stayed = model.pointerMoved(inStrip: true)
        #expect(!stayed, "no change while it stays")
        let left = model.pointerMoved(inStrip: false)
        #expect(left)
        #expect(model.thumbRect(height: height).width == 5)
    }

    /// As macOS's `mouseEntered` asks: hover starts only on a bar that is up.
    @Test func hoverDoesNotStartOnAFadedBar() {
        var model = OverlayScrollbarModel()
        _ = model.update(position: 0, proportion: 0.25, active: true)
        let entered = model.pointerMoved(inStrip: true)
        #expect(!entered)
        #expect(!model.isHovering)
    }

    // MARK: - The pointer's area

    /// The strip along the right edge, full height, while the bar is up —
    /// and nowhere at all while it is faded out or has nothing to scroll.
    @Test func onlyTheStripTakesThePointerAndOnlyWhileShown() {
        var model = shown(position: 0.5, proportion: 0.25)
        let width = 600.0
        #expect(model.takesPointer(at: CGPoint(x: 586, y: 0), paneWidth: width, paneHeight: 400, opacity: 1))
        #expect(model.takesPointer(at: CGPoint(x: 600, y: 400), paneWidth: width, paneHeight: 400, opacity: 1))
        #expect(!model.takesPointer(at: CGPoint(x: 585.9, y: 200), paneWidth: width, paneHeight: 400, opacity: 1))
        #expect(!model.takesPointer(at: CGPoint(x: 590, y: 400.5), paneWidth: width, paneHeight: 400, opacity: 1))
        let faded = model.fadeOut()
        #expect(faded)
        #expect(!model.takesPointer(at: CGPoint(x: 595, y: 200), paneWidth: width, paneHeight: 400, opacity: 1))
    }

    /// Shown is not yet seen: the fade in starts from nothing, and a click
    /// at the edge just after a scroll belongs to the pane until the thumb
    /// is there to see — a quarter of its opacity, where macOS asks for
    /// more than 0.01.
    @Test func aBarFadingInFromNothingLeavesThePointerToThePane() {
        let model = shown(position: 0.5, proportion: 0.25)
        let point = CGPoint(x: 595, y: 200)
        for opacity in [0, 0.005, 0.02, 0.2, 0.249] {
            #expect(!model.takesPointer(at: point, paneWidth: 600, paneHeight: 400, opacity: opacity), "at \(opacity)")
        }
        #expect(OverlayScrollbarModel.pointerOpacity == 0.25)
        for opacity in [0.25, 0.6, 1] {
            #expect(model.takesPointer(at: point, paneWidth: 600, paneHeight: 400, opacity: opacity), "at \(opacity)")
        }
        // Where the fade in passes it: about a third of the way through.
        let fade = OverlayFade(from: 0, to: 1, start: 0, duration: OverlayScrollbarModel.revealDuration)
        #expect(fade.value(at: 0.025) < OverlayScrollbarModel.pointerOpacity)
        #expect(fade.value(at: 0.04) > OverlayScrollbarModel.pointerOpacity)
    }

    // MARK: - Dragging

    @Test func grabbingTheThumbKeepsTheGrabPoint() {
        var model = shown(position: 0, proportion: 0.25)
        // 10 points into the thumb, which runs 3…103: no jump.
        let grabbed = model.press(atY: 13, height: height)
        #expect(grabbed == 0)
        #expect(model.isDragging)
        // Travel is 400 − 100 = 300 points; 150 down is halfway.
        let halfway = model.drag(toY: 163, height: height)
        #expect(halfway == 0.5)
        let pastBottom = model.drag(toY: 1000, height: height)
        #expect(pastBottom == 1, "clamped at the bottom")
        let pastTop = model.drag(toY: -50, height: height)
        #expect(pastTop == 0, "and at the top")
        model.release()
        let afterRelease = model.drag(toY: 163, height: height)
        #expect(afterRelease == nil, "no drag after release")
    }

    @Test func clickingTheTrackCentresTheThumbOnThePointer() {
        var model = shown(position: 0, proportion: 0.25)
        // The thumb is 100 long: centred on 203 its top is at 153, halfway.
        let jumped = model.press(atY: 203, height: height)
        #expect(jumped == 0.5)
        #expect(model.thumbRect(height: height).midY == 203)
        let dragged = model.drag(toY: 233, height: height)
        #expect(dragged == 0.6, "and the drag goes on from there")
    }

    @Test func withNoTravelAPressScrollsNowhere() {
        var model = shown(position: 0, proportion: 1)
        let pressed = model.press(atY: 100, height: height)
        #expect(pressed == nil)
        #expect(model.isDragging)
    }

    // MARK: - Fading

    @Test func hoverAndDragHoldTheFadeOff() {
        var model = shown(position: 0, proportion: 0.5)
        #expect(model.wantsFadeTimer)
        _ = model.pointerMoved(inStrip: true)
        #expect(!model.wantsFadeTimer)
        let fadedWhileHovered = model.fadeOut()
        #expect(!fadedWhileHovered, "a timer set before the hover finds the bar held")
        #expect(model.isShown)
        _ = model.pointerMoved(inStrip: false)
        _ = model.press(atY: 10, height: height)
        let fadedWhileDragged = model.fadeOut()
        #expect(!fadedWhileDragged)
        model.release()
        #expect(model.wantsFadeTimer)
        let faded = model.fadeOut()
        #expect(faded)
        #expect(!model.isShown && !model.wantsFadeTimer)
    }

    @Test func fadesEaseFromOneValueToAnother() {
        let fade = OverlayFade(from: 1, to: 0, start: 10, duration: 0.4)
        #expect(fade.value(at: 9) == 1)
        #expect(abs(fade.value(at: 10.2) - 0.5) < 1e-6, "halfway at half time: the curve is symmetric")
        #expect(fade.value(at: 10.4) == 0)
        #expect(fade.value(at: 11) == 0)
        #expect(!fade.isFinished(at: 10.39) && fade.isFinished(at: 10.4))
        #expect(OverlayFade(from: 0, to: 1, start: 0, duration: 0).value(at: -1) == 1)
    }

    /// Core Animation's ease-in-ease-out: slow at both ends — a tenth of the
    /// way in, it has covered about 2 % of the distance.
    @Test func easingIsCoreAnimationsCurve() {
        #expect(OverlayEasing.easeInOut(0) == 0)
        #expect(OverlayEasing.easeInOut(1) == 1)
        #expect(abs(OverlayEasing.easeInOut(0.1) - 0.0198) < 0.001)
        #expect(abs(OverlayEasing.easeInOut(0.25) - 0.1291) < 0.001)
        #expect(abs(OverlayEasing.easeInOut(0.75) - 0.8709) < 0.001)
        #expect(OverlayEasing.easeInOut(-1) == 0 && OverlayEasing.easeInOut(2) == 1)
    }
}

struct TerminalProgressModelTests {
    @Test func setShowsItsPercentClamped() {
        var model = TerminalProgressModel()
        let restartsExpiry = model.apply(state: .set, percent: 42)
        #expect(restartsExpiry)
        #expect(model.display == .determinate(percent: 42, tone: .normal))
        model.apply(state: .set, percent: 250)
        #expect(model.display == .determinate(percent: 100, tone: .normal))
        model.apply(state: .set, percent: nil)
        #expect(model.display == .determinate(percent: 0, tone: .normal), "a set with no percent is 0")
    }

    @Test func errorAndPauseKeepTheLastPercent() {
        var model = TerminalProgressModel()
        model.apply(state: .set, percent: 60)
        model.apply(state: .error, percent: nil)
        #expect(model.display == .determinate(percent: 60, tone: .error))
        model.apply(state: .pause, percent: nil)
        #expect(model.display == .determinate(percent: 60, tone: .paused))
        model.apply(state: .error, percent: 30)
        #expect(model.display == .determinate(percent: 30, tone: .error))
    }

    @Test func errorWithNoPercentEverSweepsAndPauseFillsTheBar() {
        var model = TerminalProgressModel()
        model.apply(state: .error, percent: nil)
        #expect(model.display == .indeterminate(tone: .error))
        model.clear()
        model.apply(state: .pause, percent: nil)
        #expect(model.display == .determinate(percent: 100, tone: .paused))
    }

    @Test func indeterminateSweepsAndKeepsThePercentForLater() {
        var model = TerminalProgressModel()
        model.apply(state: .set, percent: 70)
        let restartsExpiry = model.apply(state: .indeterminate, percent: 10)
        #expect(restartsExpiry)
        #expect(model.display == .indeterminate(tone: .normal))
        model.apply(state: .error, percent: nil)
        #expect(model.display == .determinate(percent: 70, tone: .error), "an indeterminate percent is ignored")
    }

    @Test func removeClearsEverythingAndStopsTheExpiry() {
        var model = TerminalProgressModel()
        model.apply(state: .set, percent: 80)
        let restartsExpiry = model.apply(state: .remove, percent: nil)
        #expect(!restartsExpiry, "no expiry to restart")
        #expect(model.display == .hidden && !model.isVisible)
        model.apply(state: .error, percent: nil)
        #expect(model.display == .indeterminate(tone: .error), "the old percent went with it")
    }

    @Test func everyOtherReportRestartsTheExpiry() {
        var model = TerminalProgressModel()
        for state in [TerminalPaneProgressState.set, .error, .indeterminate, .pause] {
            let restartsExpiry = model.apply(state: state, percent: 5)
            #expect(restartsExpiry, "\(state)")
        }
        #expect(TerminalProgressModel.expiry == 15)
    }

    @Test func determinateWidthIsItsShareOfTheBar() {
        #expect(TerminalProgressModel.determinateWidth(percent: 42, width: 500) == 210)
        #expect(TerminalProgressModel.determinateWidth(percent: 140, width: 500) == 500)
        #expect(TerminalProgressModel.determinateWidth(percent: -5, width: 500) == 0)
    }

    /// A quarter-width segment, left edge to right edge in 1.2 s and back.
    @Test func theIndeterminateSegmentSweepsBackAndForth() {
        let width = 400.0
        let start = TerminalProgressModel.indeterminateSegment(width: width, elapsed: 0)
        #expect(start.x == 0 && start.width == 100)
        let halfway = TerminalProgressModel.indeterminateSegment(width: width, elapsed: 0.6)
        #expect(abs(halfway.x - 150) < 1e-6)
        let right = TerminalProgressModel.indeterminateSegment(width: width, elapsed: 1.2)
        #expect(abs(right.x - 300) < 1e-6, "its right edge on the bar's")
        let back = TerminalProgressModel.indeterminateSegment(width: width, elapsed: 1.8)
        #expect(abs(back.x - 150) < 1e-6)
        let again = TerminalProgressModel.indeterminateSegment(width: width, elapsed: 2.4 + 0.3)
        let first = TerminalProgressModel.indeterminateSegment(width: width, elapsed: 0.3)
        #expect(abs(again.x - first.x) < 1e-6, "and over again")
        #expect(TerminalProgressModel.indeterminateSegment(width: 0, elapsed: 1).width == 0)
    }
}
