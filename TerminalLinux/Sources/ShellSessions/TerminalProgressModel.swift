//
//  TerminalProgressModel.swift
//  TerminalLinux
//

import Foundation
import TerminalPane

/// What an OSC 9;4 progress report shows: the state half of the macOS
/// `GhosttyTerminalProgressBarView`, without AppKit, so its rules can be
/// tested without a window. `TerminalProgressBar` draws it and runs its
/// expiry timer and animation.
public struct TerminalProgressModel: Equatable, Sendable {
    /// Seconds without a report after which the bar clears itself, so a
    /// program that dies mid-task does not leave it up for good.
    public static let expiry = 15.0
    /// Points: the bar's thickness at the pane's top edge.
    public static let height = 2.0
    /// Seconds: a determinate bar's width change, and one sweep of the
    /// indeterminate segment (it sweeps back in as long again).
    static let determinateDuration = 0.2
    static let indeterminateSweep = 1.2
    /// The indeterminate segment's share of the bar's width.
    static let indeterminateShare = 0.25
    /// The track behind the indeterminate segment, over the bar's colour.
    static let trackAlpha = 0.3

    public enum Tone: Equatable, Sendable {
        /// The accent colour: running, or waiting with no measure.
        case normal
        case error
        case paused
    }

    public enum Display: Equatable, Sendable {
        case hidden
        /// Filled from the left to `percent` of the width.
        case determinate(percent: Int, tone: Tone)
        /// A segment sweeping back and forth over a faint track.
        case indeterminate(tone: Tone)
    }

    public private(set) var display = Display.hidden
    /// The last percent shown, which an error or pause report without one
    /// keeps showing. Cleared with the bar.
    private var lastProgressValue: Int?

    public init() {}

    public var isVisible: Bool { display != .hidden }

    /// Takes a report. Returns whether the expiry timer must be (re)started:
    /// any report but a removal keeps the bar up for another 15 s.
    @discardableResult
    public mutating func apply(state: TerminalPaneProgressState, percent: Int?) -> Bool {
        let resolved: Int?
        switch state {
        case .remove:
            clear()
            return false
        case .set:
            resolved = percent ?? 0
        case .error:
            resolved = percent ?? lastProgressValue
        case .indeterminate:
            resolved = nil
        case .pause:
            resolved = percent ?? lastProgressValue ?? 100
        }
        let clamped = resolved.map { min(max($0, 0), 100) }
        if let clamped {
            lastProgressValue = clamped
        }

        let tone: Tone = switch state {
        case .error: .error
        case .pause: .paused
        default: .normal
        }
        if state == .indeterminate {
            display = .indeterminate(tone: tone)
        } else if let clamped {
            display = .determinate(percent: clamped, tone: tone)
        } else {
            // An error with no percent ever reported: macOS shows it as the
            // sweeping bar, in the error colour.
            display = .indeterminate(tone: tone)
        }
        return true
    }

    /// State 0, or the expiry timer firing.
    public mutating func clear() {
        lastProgressValue = nil
        display = .hidden
    }

    // MARK: - Geometry

    /// The filled width of a determinate bar `width` wide.
    public static func determinateWidth(percent: Int, width: Double) -> Double {
        width * Double(min(max(percent, 0), 100)) / 100
    }

    /// The indeterminate segment `elapsed` seconds into its animation, as an
    /// x and a width in a bar `width` wide: from the left edge to the right
    /// in 1.2 s, eased, and back again, over and over — the macOS
    /// `position.x` animation, which autoreverses.
    public static func indeterminateSegment(width: Double, elapsed: Double) -> (x: Double, width: Double) {
        let segment = width * indeterminateShare
        let travel = width - segment
        guard segment > 0, travel > 0 else { return (0, segment) }
        let cycle = 2 * indeterminateSweep
        let phase = max(elapsed, 0).truncatingRemainder(dividingBy: cycle) / indeterminateSweep
        let forward = phase <= 1 ? phase : 2 - phase
        return (travel * OverlayEasing.easeInOut(forward), segment)
    }
}
