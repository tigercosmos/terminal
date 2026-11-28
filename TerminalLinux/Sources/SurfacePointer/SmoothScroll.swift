//
//  SmoothScroll.swift
//  TerminalLinux
//

import Foundation

/// Pixel-smooth scrolling through the scrollback, as arithmetic.
///
/// The emulator only ever scrolls whole rows. What makes a touchpad glide
/// instead of stepping row to row is a sub-row offset: the remainder that has
/// not yet added up to a row is paid out in points by drawing the grid that far
/// above its row-aligned position, with the row below the viewport filling the
/// strip that opens. The offset is measured from the row-aligned position
/// toward newer output, so at the live bottom — where there is no row below to
/// reveal — it stays 0.
public nonisolated enum SubrowScroll {
    /// One scroll step: the whole rows to move the emulator by, already clamped
    /// to the scrollback, and the new exact sub-row offset.
    public struct Step: Equatable, Sendable {
        public var lines: Int
        public var subrowOffset: CGFloat
    }

    /// Moves the viewport by `points`, positive toward older output.
    ///
    /// `subrowOffset` is the exact remainder from the previous step, not the
    /// pixel-snapped one that was drawn. The macOS view measures from the
    /// snapped offset, which throws away up to half a device pixel every
    /// event; that is invisible with AppKit's deltas but would swallow GTK's
    /// small touchpad steps whole, so here the snap is for drawing only.
    public static func step(
        points: CGFloat, displayOffset: Int, subrowOffset: CGFloat,
        scrollbackLines: Int, cellHeight: CGFloat
    ) -> Step {
        // Where the viewport sits now, in points above the live bottom, and
        // where this event wants it.
        let current = CGFloat(displayOffset) * cellHeight - subrowOffset
        let target = max(current + points, 0)
        // Round the row up so the leftover is always a shift toward newer
        // output, which is the direction the overscan row can cover.
        let row = Int((target / cellHeight).rounded(.up))
        // The emulator clamps at both ends of the scrollback; settle where it
        // will, rather than where the gesture asked.
        let settled = min(max(row, 0), max(scrollbackLines, 0))
        // At the live bottom there is no row below the viewport to reveal, so
        // the grid has to stay row-aligned there. At the top, the target lies
        // above the oldest row and the difference goes negative: clamp it to
        // nothing, so overscrolling never banks distance to pay back later.
        let offset = settled == 0
            ? 0 : min(max(CGFloat(settled) * cellHeight - target, 0), cellHeight)
        return Step(lines: settled - displayOffset, subrowOffset: offset)
    }

    /// Rounds a sub-row shift to a whole device pixel, within one row. Glyphs
    /// are rasterized at whole pixels, so a fractional shift would resample
    /// every one of them and the text would go soft while scrolling.
    public static func snapped(_ offset: CGFloat, cellHeight: CGFloat, scale: CGFloat) -> CGFloat {
        let scale = max(scale, 1)
        let clamped = min(max(offset, 0), cellHeight)
        return (clamped * scale).rounded() / scale
    }
}

/// The glide after a touchpad swipe, which on macOS the system sends as
/// momentum-phase scroll events. GTK 4.6 only reports the release velocity
/// (`decelerate`), so the pane runs the deceleration itself, on frame ticks.
///
/// Exponential decay: the speed falls as `e^(-friction·t)`, so the total
/// distance is `velocity / friction` — the curve GtkScrolledWindow's own
/// kinetic scrolling follows.
public nonisolated struct KineticGlide: Equatable, Sendable {
    /// Scroll units per second at release, GTK-signed.
    public let velocity: CGFloat
    public let startTime: TimeInterval
    public let friction: CGFloat
    /// Below this speed, in scroll units per second, the glide is over.
    public let stopSpeed: CGFloat
    private var lastTime: TimeInterval

    public init(velocity: CGFloat, startTime: TimeInterval, friction: CGFloat, stopSpeed: CGFloat) {
        self.velocity = velocity
        self.startTime = startTime
        self.friction = max(friction, 0.001)
        self.stopSpeed = stopSpeed
        lastTime = startTime
    }

    /// Whether a release this fast glides at all.
    public var isMoving: Bool { abs(velocity) > stopSpeed }

    /// The distance covered since the previous tick, in scroll units, and
    /// whether the glide has now finished. A tick that is not later than the
    /// last one moves nothing; frame clocks can repeat a timestamp.
    public mutating func advance(to time: TimeInterval) -> (units: CGFloat, finished: Bool) {
        guard time > lastTime else { return (0, speed(at: lastTime) <= stopSpeed) }
        let delta = position(at: time) - position(at: lastTime)
        lastTime = time
        return (delta, speed(at: time) <= stopSpeed)
    }

    private func speed(at time: TimeInterval) -> CGFloat {
        abs(velocity) * CGFloat(exp(-Double(friction) * max(time - startTime, 0)))
    }

    private func position(at time: TimeInterval) -> CGFloat {
        let elapsed = max(time - startTime, 0)
        return velocity / friction * CGFloat(1 - exp(-Double(friction) * elapsed))
    }
}
