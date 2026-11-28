//
//  OverlayScrollbarModel.swift
//  TerminalLinux
//

import Foundation

/// What the overlay scrollbar shows and how the pointer moves it: the macOS
/// `OverlayScrollbarView` with AppKit taken out, so its geometry and its
/// rules can be tested without a window. `TerminalOverlayScrollbar` draws it
/// and runs its timers and animations.
///
/// The bar is a slim rounded thumb floating over the pane's right edge, with
/// no track. It appears on scroll activity, fades away when idle, widens
/// while hovered or dragged, and can be dragged, or clicked anywhere in its
/// strip to jump there. Coordinates are the strip's own, y growing downward
/// from the pane's top, as on macOS (`isFlipped`).
public struct OverlayScrollbarModel: Equatable, Sendable {
    // The macOS view's numbers, kept identical.

    /// Width of the strip along the pane's right edge that the bar draws in,
    /// and — only while the bar is shown — takes the pointer in.
    public static let stripWidth = 14.0
    static let edgeInset = 3.0
    static let minThumbLength = 24.0
    static let thinWidth = 5.0
    static let wideWidth = 8.0
    /// The thumb's opacity over the pane's foreground colour, idle and
    /// hovered or dragged: macOS fills `labelColor` at these alphas.
    static let idleAlpha = 0.35
    static let highlightedAlpha = 0.5
    /// Seconds: the fade in, the idle time before fading out, the fade out.
    static let revealDuration = 0.1
    static let fadeDelay = 1.1
    static let fadeDuration = 0.4

    /// 0 at the top of the scrollback, 1 at the live bottom.
    public private(set) var position = 0.0
    /// Viewport height over content height: the thumb's share of the track.
    public private(set) var proportion = 1.0
    /// Whether there is anything to scroll. False on the alternate screen,
    /// which keeps no scrollback, and while everything fits.
    public private(set) var isActive = false
    public private(set) var isHovering = false
    public private(set) var isDragging = false
    /// Revealed and not yet fading out. The strip takes the pointer only
    /// while this and `isActive` hold, as the macOS `hitTest` does.
    public private(set) var isShown = false
    /// Where in the thumb the drag took hold, so the thumb does not jump to
    /// centre itself under the pointer.
    private var dragOffset = 0.0

    public init() {}

    // MARK: - State pushed from the pane

    /// What `update` asks of the view.
    public enum UpdateEffect: Equatable, Sendable {
        /// Nothing changed that shows.
        case none
        /// Nothing to scroll: hide at once, with no fade, and stop the timer.
        case hide
        /// Moved or resized: redraw, fade in, and restart the idle timer.
        case reveal
    }

    /// A scroll report from the pane. While dragging, the bar is the source
    /// of truth for the position: echoes from the pane, snapped to whole
    /// rows, would make the thumb jitter under the pointer.
    public mutating func update(position: Double, proportion: Double, active: Bool) -> UpdateEffect {
        let oldPosition = self.position
        let oldProportion = self.proportion
        if !isDragging {
            self.position = min(max(position, 0), 1)
        }
        self.proportion = min(max(proportion, 0.01), 1)
        isActive = active

        guard active else {
            isShown = false
            isHovering = false
            return .hide
        }
        return self.position != oldPosition || self.proportion != oldProportion ? .reveal : .none
    }

    // MARK: - Visibility

    /// Fading in. The idle timer starts only when `wantsFadeTimer` says so.
    public mutating func reveal() {
        isShown = true
    }

    /// Hover and drag keep the bar up; the timer is restarted when they end.
    public var wantsFadeTimer: Bool {
        isShown && !isHovering && !isDragging
    }

    /// The idle timer fired. False when the bar must stay — the pointer came
    /// onto it, or a drag started, since the timer was set.
    public mutating func fadeOut() -> Bool {
        guard !isHovering, !isDragging else { return false }
        isShown = false
        return true
    }

    // MARK: - Geometry

    public static func trackLength(height: Double) -> Double {
        max(height - 2 * edgeInset, 0)
    }

    public func thumbLength(height: Double) -> Double {
        let track = Self.trackLength(height: height)
        return min(max(Self.minThumbLength, track * proportion), track)
    }

    /// The thumb, in the strip's coordinates (`stripWidth` wide, `height`
    /// tall), right-aligned one inset in from the pane's edge.
    public func thumbRect(height: Double) -> CGRect {
        let width = isHovering || isDragging ? Self.wideWidth : Self.thinWidth
        let length = thumbLength(height: height)
        let top = Self.edgeInset + (Self.trackLength(height: height) - length) * position
        return CGRect(x: Self.stripWidth - width - Self.edgeInset, y: top, width: width, height: length)
    }

    /// The thumb's fill opacity before the fade is applied.
    public var thumbAlpha: Double {
        isHovering || isDragging ? Self.highlightedAlpha : Self.idleAlpha
    }

    /// The bar's opacity, as drawn, from which it takes the pointer. macOS
    /// asks for more than 0.01, which its fade passes in the first frame or
    /// two; here a quarter, where the idle thumb is a 9 % tint over the
    /// pane — faint, but there to see — reached about 35 ms into the 0.1 s
    /// fade-in. A click that lands sooner is the pane's, as it would be on
    /// a bar nobody can see yet.
    public static let pointerOpacity = 0.25

    /// Whether a point in the pane, `paneWidth` × `paneHeight`, is the bar's
    /// to take: in the strip, while there is something to scroll and the bar
    /// is up and drawn at `pointerOpacity` at least. Everywhere else, and
    /// always while it is faded out or still fading in from nothing, the
    /// pointer belongs to the pane — selection, links, mouse reporting.
    ///
    /// - Parameter opacity: the bar's opacity as drawn, 0 to 1, which the
    ///   view animates and the model never sees.
    public func takesPointer(at point: CGPoint, paneWidth: Double, paneHeight: Double, opacity: Double) -> Bool {
        guard isActive, isShown, opacity >= Self.pointerOpacity else { return false }
        return point.x >= paneWidth - Self.stripWidth && point.x <= paneWidth
            && point.y >= 0 && point.y <= paneHeight
    }

    // MARK: - Hover

    /// The pointer moved over the pane; `inStrip` says whether it is in the
    /// strip. Returns whether the thumb changed width. Hover starts only on
    /// a bar that is up, as macOS's `mouseEntered` asks, and ends on leaving
    /// the strip.
    public mutating func pointerMoved(inStrip: Bool) -> Bool {
        let hovering = inStrip && (isHovering || (isActive && isShown))
        guard hovering != isHovering else { return false }
        isHovering = hovering
        return true
    }

    // MARK: - Dragging

    /// Primary button down at `y` in a strip `height` tall. On the thumb, the
    /// drag holds it where it was grabbed; on the empty track, the thumb
    /// jumps to centre on the pointer and the drag goes on from there.
    /// Returns the position to scroll to, nil when there is no travel.
    public mutating func press(atY y: Double, height: Double) -> Double? {
        let thumb = thumbRect(height: height)
        if y >= thumb.minY && y <= thumb.maxY {
            dragOffset = y - thumb.minY
        } else {
            dragOffset = thumbLength(height: height) / 2
        }
        isDragging = true
        return moveThumb(toPointerY: y, height: height)
    }

    /// The pointer moved to `y` with the button held.
    public mutating func drag(toY y: Double, height: Double) -> Double? {
        guard isDragging else { return nil }
        return moveThumb(toPointerY: y, height: height)
    }

    /// The button came up, or GTK cancelled the drag.
    public mutating func release() {
        isDragging = false
    }

    private mutating func moveThumb(toPointerY y: Double, height: Double) -> Double? {
        let travel = Self.trackLength(height: height) - thumbLength(height: height)
        guard travel > 0 else { return nil }
        position = min(max((y - dragOffset - Self.edgeInset) / travel, 0), 1)
        return position
    }
}

/// One opacity animation: from a value to another over a duration, eased in
/// and out as AppKit's default animation curve is.
public struct OverlayFade: Equatable, Sendable {
    public var from: Double
    public var to: Double
    /// Seconds on the monotonic clock, the frame clock's.
    public var start: Double
    public var duration: Double

    public init(from: Double, to: Double, start: Double, duration: Double) {
        self.from = from
        self.to = to
        self.start = start
        self.duration = duration
    }

    public func value(at time: Double) -> Double {
        guard duration > 0 else { return to }
        let progress = OverlayEasing.easeInOut((time - start) / duration)
        return from + (to - from) * progress
    }

    public func isFinished(at time: Double) -> Bool {
        time >= start + duration
    }
}

public enum OverlayEasing {
    /// Core Animation's `easeInEaseOut`, the cubic Bézier through (0.42, 0)
    /// and (0.58, 1), which the macOS bars animate with. Clamped to 0…1
    /// outside the animation.
    public static func easeInOut(_ progress: Double) -> Double {
        guard progress > 0 else { return 0 }
        guard progress < 1 else { return 1 }
        let time = progress
        // The curve is given as x(s), y(s); find the s whose x is `time` by
        // bisection — x is monotonic — then read y there.
        func coordinate(_ s: Double, _ first: Double, _ second: Double) -> Double {
            let inverse = 1 - s
            return 3 * inverse * inverse * s * first + 3 * inverse * s * s * second + s * s * s
        }
        var low = 0.0
        var high = 1.0
        for _ in 0..<30 {
            let middle = (low + high) / 2
            if coordinate(middle, 0.42, 0.58) < time { low = middle } else { high = middle }
        }
        return coordinate((low + high) / 2, 0, 1)
    }
}
