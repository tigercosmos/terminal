//
//  PointerController.swift
//  TerminalLinux
//

import Foundation
import TerminalSurface

/// The pane's pointer behaviour: the decisions the macOS
/// `AlacrittyTerminalView` makes from `mouseDown` through `scrollWheel`, with
/// the toolkit taken out.
///
/// Events go in with what the emulator looks like right now; actions come
/// out for the GTK layer to carry out in order. Between events the controller
/// keeps only what the macOS view keeps itself — which button a program is
/// being told about, whether a selection drag is live, the scroll remainders,
/// the hovered link — and never caches emulator state, since output can move
/// the viewport between any two events.
///
/// `linkAt` answers `terminal_alacritty_url_at` for a viewport cell. It is
/// only called while the link modifier is held, as on macOS, where a lookup per
/// mouse move would run the URL regex over the row for nothing.
public nonisolated struct PointerController {
    public var configuration: PointerConfiguration

    /// The sub-row offset currently drawn, snapped to a device pixel. Also
    /// what pointer hit-testing undoes, so a click lands on the row under it.
    public private(set) var subrowOffset: CGFloat = 0
    public private(set) var hoveredLink: PointerLink?
    public private(set) var pointerShape: PointerShape = .terminal
    /// Nil while the pointer is outside the pane.
    public private(set) var pointerLocation: CGPoint?
    public private(set) var modifiers: PointerModifiers = []

    /// The same, unsnapped: the distance the next scroll measures from.
    private var exactSubrowOffset: CGFloat = 0
    /// Buttons whose press the program was told about, oldest first. Their
    /// drags and releases are reported even if Shift goes down midway, so the
    /// program never sees a press without its release.
    private var reportedButtons: [PointerButton] = []
    /// The last cell a motion report named. xterm reports motion only when it
    /// crosses into another cell; GTK delivers many events per cell.
    private var lastMotionCell: (line: Int, column: Int)?
    /// A primary press began a selection and has not been released.
    private var isSelecting = false
    /// The last cell the live selection was set to, so a drag within one half
    /// of one cell does not redraw.
    private var selectionCell: PointerCell?
    /// Whether the gesture can have selected text: a plain click leaves an
    /// empty anchor, which must not replace what PRIMARY holds.
    private var selectionMayHaveText = false
    /// Fractional rows for scrolls that are forwarded to the program as whole
    /// rows, so a touchpad's sub-row deltas add up instead of being dropped.
    /// Scrollback keeps its position in points instead, above.
    private var rowAccumulator: CGFloat = 0
    private var glide: Glide?

    /// A running glide and what it was started over. A flick through the
    /// scrollback must not carry on into whatever replaced it: a program
    /// that took the alternate screen or the mouse would be sent the rest of
    /// the flick as cursor keys or wheel reports, and a viewport that output
    /// or `clear` put back at the bottom would be pulled into history again.
    private struct Glide {
        /// The modes that decide what a scroll does: which screen, and
        /// whether it goes to a program.
        static let scrollModes: PointerTerminalMode = [.alternateScreen, .mouseReporting, .alternateScroll]

        var motion: KineticGlide
        var modes: PointerTerminalMode
        /// Where the glide itself left the viewport. Anything else that moves
        /// it toward the bottom ends the glide; see `stillHolds`.
        var displayOffset: Int

        init(_ motion: KineticGlide, in context: PointerContext) {
            self.motion = motion
            modes = context.mode.intersection(Self.scrollModes)
            displayOffset = context.displayOffset
        }

        mutating func stillHolds(in context: PointerContext) -> Bool {
            guard context.mode.intersection(Self.scrollModes) == modes else { return false }
            if context.displayOffset == displayOffset { return true }
            // Output arriving under a viewport that is scrolled back: the
            // emulator raises the offset by the new lines so the text on
            // screen stays where it is. That is the history growing, not the
            // viewport moving, and a flick through it carries on — otherwise
            // no glide would outlast the first line of a command that is
            // still printing. Only a move toward the bottom is someone else
            // taking the viewport.
            guard displayOffset > 0, context.displayOffset > displayOffset else { return false }
            displayOffset = context.displayOffset
            return true
        }
    }

    public init(configuration: PointerConfiguration = PointerConfiguration()) {
        self.configuration = configuration
    }

    /// The grid shift to draw this frame with: `SurfaceFrame.translation.y`.
    ///
    /// Call once per frame with the snapshot's display offset. Anything that
    /// jumps the viewport to the live bottom — typing, a shortcut, the
    /// scrollbar, a switch to the alternate screen — leaves no row below to
    /// reveal, so the sub-row shift cannot survive it.
    public mutating func frameTranslationY(displayOffset: Int) -> CGFloat {
        if displayOffset == 0, subrowOffset != 0 || exactSubrowOffset != 0 {
            subrowOffset = 0
            exactSubrowOffset = 0
        }
        return -subrowOffset
    }

    /// A keyboard jump or a scrollbar drag lands on a row boundary, so a
    /// sub-row shift left over from a touchpad gesture is discarded with it,
    /// and so is a glide that would carry on from it.
    public mutating func viewportJumped() -> [PointerAction] {
        subrowOffset = 0
        exactSubrowOffset = 0
        return stopGlide()
    }

    /// Output, scrollback and resizes move text without moving the pointer.
    /// Call before drawing a frame, so an underline never stays on cells that
    /// are no longer the link under the pointer.
    public mutating func revalidateHover(
        in context: PointerContext, linkAt: (PointerCell) -> PointerLink?
    ) -> [PointerAction] {
        guard reportedButtons.isEmpty, !isSelecting else { return [] }
        return updateHover(in: context, linkAt: linkAt)
    }

    public mutating func handle(
        _ event: PointerEvent, in context: PointerContext,
        linkAt: (PointerCell) -> PointerLink?
    ) -> [PointerAction] {
        switch event {
        case let .pressed(button, point, clickCount, modifiers):
            pointerLocation = point
            self.modifiers = modifiers
            return stopGlide() + press(
                button, at: point, clickCount: clickCount, in: context, linkAt: linkAt
            )
        case let .released(button, point, modifiers):
            pointerLocation = point
            self.modifiers = modifiers
            return release(button, at: point, in: context)
        case let .entered(point, modifiers):
            // Re-entering mid-drag is the drag's business, not the hover's.
            pointerLocation = point
            self.modifiers = modifiers
            return revalidateHover(in: context, linkAt: linkAt)
        case let .moved(point, modifiers):
            pointerLocation = point
            self.modifiers = modifiers
            return move(to: point, in: context, linkAt: linkAt)
        case .left:
            pointerLocation = nil
            lastMotionCell = nil
            return setHover(nil)
        case .modifiersChanged(let modifiers):
            self.modifiers = modifiers
            return revalidateHover(in: context, linkAt: linkAt)
        case .scrollBegan:
            return stopGlide()
        case let .scrolled(scroll, modifiers):
            self.modifiers = modifiers
            switch scroll {
            case .wheel(let notches):
                // A wheel takes over from a glide rather than adding to it.
                return stopGlide() + self.scroll(
                    olderLines: -notches * configuration.linesPerWheelNotch,
                    olderPoints: -notches * configuration.linesPerWheelNotch
                        * context.geometry.metrics.cellHeight,
                    in: context
                )
            case .smooth(let units):
                return smoothScroll(units: units, in: context)
            }
        case let .decelerate(velocity, time):
            let points = max(configuration.pointsPerSmoothUnit, 0.001)
            let candidate = KineticGlide(
                velocity: velocity, startTime: time,
                friction: configuration.kineticFriction,
                stopSpeed: configuration.kineticStopSpeed / points
            )
            guard candidate.isMoving else { return stopGlide() }
            let wasGliding = glide != nil
            glide = Glide(candidate, in: context)
            return wasGliding ? [] : [.startTicks]
        case .tick(let time):
            guard var running = glide else { return [.stopTicks] }
            // Checked on every tick rather than when the change happens:
            // nothing tells the controller about a mode switch or about
            // output moving the viewport until the next event reads them.
            guard running.stillHolds(in: context) else { return stopGlide() }
            let (units, finished) = running.motion.advance(to: time)
            let actions = units == 0 ? [] : smoothScroll(units: units, in: context)
            // `scrollViewport` is already clamped to where the emulator will
            // settle, so this is the offset the next tick should find.
            for case .scrollViewport(let lines) in actions { running.displayOffset += lines }
            glide = finished ? nil : running
            return finished ? actions + [.stopTicks] : actions
        }
    }

    // MARK: - Buttons

    private mutating func press(
        _ button: PointerButton, at point: CGPoint, clickCount: Int,
        in context: PointerContext, linkAt: (PointerCell) -> PointerLink?
    ) -> [PointerAction] {
        let cell = cell(at: point, in: context)
        var actions: [PointerAction] = [.grabFocus]

        if button == .primary, modifiers.contains(configuration.linkModifier),
           let link = linkAt(cell) {
            return actions + [.openLink(link)]
        }

        // Shift hands the pointer back to the user while a program tracks it:
        // the standard xterm escape hatch for selecting text in a TUI.
        if shouldReport(in: context) {
            if !reportedButtons.contains(button) { reportedButtons.append(button) }
            lastMotionCell = (cell.line, cell.column)
            return actions + report(code: button.reportCode, at: cell, released: false, in: context)
        }

        switch button {
        case .primary:
            let kind = SelectionKind(clickCount: clickCount)
            isSelecting = true
            selectionCell = cell
            // Shift-click grows the selection that is already there instead of
            // starting over, the way Alacritty and Ghostty do. The emulator
            // keeps the selection in grid coordinates, so the old end survives
            // however far the view scrolled between the two clicks. Only the
            // bridge knows whether there is one, so the fallback rides along.
            if modifiers.contains(.shift) {
                selectionMayHaveText = true
                actions.append(.extendSelection(cell, orStart: kind))
            } else {
                selectionMayHaveText = kind != .simple
                actions.append(.startSelection(cell, kind: kind))
            }
        case .middle:
            actions.append(.pastePrimarySelection)
        case .secondary:
            let link = modifiers.contains(configuration.linkModifier) ? linkAt(cell) : nil
            actions.append(.showContextMenu(at: point, link: link))
        }
        return actions
    }

    private mutating func release(
        _ button: PointerButton, at point: CGPoint, in context: PointerContext
    ) -> [PointerAction] {
        var actions: [PointerAction] = []
        if let index = reportedButtons.firstIndex(of: button) {
            reportedButtons.remove(at: index)
            actions += report(
                code: button.reportCode, at: cell(at: point, in: context),
                released: true, in: context
            )
        }
        if button == .primary, isSelecting {
            isSelecting = false
            selectionCell = nil
            // X11's convention, which every Linux terminal keeps: finishing a
            // selection offers it as PRIMARY, for a middle-click to paste.
            if selectionMayHaveText { actions.append(.publishPrimarySelection) }
            selectionMayHaveText = false
        }
        return actions
    }

    private mutating func move(
        to point: CGPoint, in context: PointerContext, linkAt: (PointerCell) -> PointerLink?
    ) -> [PointerAction] {
        if let button = reportedButtons.first {
            guard context.mode.contains(.mouseDrag) || context.mode.contains(.mouseMotion)
            else { return [] }
            return reportMotion(code: MouseReport.motionFlag + button.reportCode, at: point, in: context)
        }

        if isSelecting {
            // Past the top or bottom edge the cell clamps to the first or last
            // row, as on macOS; the view does not scroll to follow the drag.
            let cell = cell(at: point, in: context)
            guard cell != selectionCell else { return [] }
            selectionCell = cell
            selectionMayHaveText = true
            return [.updateSelection(cell)]
        }

        var actions = updateHover(in: context, linkAt: linkAt)
        if context.mode.contains(.mouseMotion), shouldReport(in: context) {
            actions += reportMotion(code: MouseReport.hoverMotion, at: point, in: context)
        }
        return actions
    }

    // MARK: - Reports

    private func shouldReport(in context: PointerContext) -> Bool {
        context.mode.contains(.mouseReporting) && !modifiers.contains(.shift)
    }

    private func report(
        code: Int, at cell: PointerCell, released: Bool, in context: PointerContext
    ) -> [PointerAction] {
        guard let bytes = MouseReport.encode(
            code: code, column: cell.column, row: cell.line,
            modifiers: MouseReport.modifierBits(modifiers), released: released,
            mode: context.mode
        ) else { return [] }
        return [.writeControl(bytes)]
    }

    private mutating func reportMotion(
        code: Int, at point: CGPoint, in context: PointerContext
    ) -> [PointerAction] {
        let cell = cell(at: point, in: context)
        if let last = lastMotionCell, last.line == cell.line, last.column == cell.column {
            return []
        }
        lastMotionCell = (cell.line, cell.column)
        return report(code: code, at: cell, released: false, in: context)
    }

    // MARK: - Links

    private mutating func updateHover(
        in context: PointerContext, linkAt: (PointerCell) -> PointerLink?
    ) -> [PointerAction] {
        guard let point = pointerLocation, modifiers.contains(configuration.linkModifier) else {
            return setHover(nil)
        }
        return setHover(linkAt(cell(at: point, in: context)))
    }

    private mutating func setHover(_ link: PointerLink?) -> [PointerAction] {
        var actions: [PointerAction] = []
        if link != hoveredLink {
            hoveredLink = link
            actions.append(.setHoveredLink(link))
        }
        let shape: PointerShape = link == nil ? .terminal : .link
        if shape != pointerShape {
            pointerShape = shape
            actions.append(.setPointerShape(shape))
        }
        return actions
    }

    // MARK: - Scrolling

    private mutating func smoothScroll(units: CGFloat, in context: PointerContext) -> [PointerAction] {
        let points = -units * configuration.pointsPerSmoothUnit
        let cellHeight = context.geometry.metrics.cellHeight
        return scroll(
            olderLines: cellHeight > 0 ? points / cellHeight : 0,
            olderPoints: points, in: context
        )
    }

    /// One scroll, both ways of measuring it, positive toward older output.
    private mutating func scroll(
        olderLines: CGFloat, olderPoints: CGFloat, in context: PointerContext
    ) -> [PointerAction] {
        let cellHeight = context.geometry.metrics.cellHeight
        guard cellHeight > 0 else { return [] }
        let mode = context.mode

        // A program reading the mouse, or a full-screen TUI being sent arrow
        // keys, can only be told about whole rows — there is nothing to glide.
        if mode.contains(.mouseReporting)
            || (mode.contains(.alternateScreen) && mode.contains(.alternateScroll)) {
            rowAccumulator += olderLines
            // Toward zero, so the remainder keeps the sign of the motion.
            let lines = Int(rowAccumulator)
            guard lines != 0 else { return [] }
            rowAccumulator -= CGFloat(lines)
            // A flick on a fast touchpad can add up to hundreds of rows; past
            // fifty the program learns nothing more and only falls behind.
            let count = min(abs(lines), 50)

            if mode.contains(.mouseReporting) {
                let code = lines > 0 ? MouseReport.wheelUp : MouseReport.wheelDown
                let cell = pointerLocation.map { self.cell(at: $0, in: context) }
                    ?? PointerCell(
                        line: context.geometry.rows / 2,
                        column: context.geometry.columns / 2, rightHalf: false
                    )
                let single = report(code: code, at: cell, released: false, in: context)
                guard case .writeControl(let bytes)? = single.first else { return [] }
                return [.writeControl(Array(repeating: bytes, count: count).flatMap { $0 })]
            }
            return [.sendCursorKeys(up: lines > 0, count: count)]
        }

        guard olderPoints != 0 else { return [] }
        let step = SubrowScroll.step(
            points: olderPoints, displayOffset: context.displayOffset,
            subrowOffset: exactSubrowOffset, scrollbackLines: context.scrollbackLines,
            cellHeight: cellHeight
        )
        exactSubrowOffset = step.subrowOffset
        let drawn = SubrowScroll.snapped(
            step.subrowOffset, cellHeight: cellHeight, scale: context.geometry.metrics.scale
        )

        var actions: [PointerAction] = []
        if step.lines != 0 { actions.append(.scrollViewport(lines: step.lines)) }
        if drawn != subrowOffset {
            subrowOffset = drawn
            actions.append(.setSubrowOffset(drawn))
        }
        return actions
    }

    private mutating func stopGlide() -> [PointerAction] {
        guard glide != nil else { return [] }
        glide = nil
        return [.stopTicks]
    }

    // MARK: - Geometry

    /// The viewport cell under `point`. Smooth scrolling draws the grid above
    /// its row-aligned position, so the shift is undone to land on the row the
    /// pointer is actually over.
    private func cell(at point: CGPoint, in context: PointerContext) -> PointerCell {
        let hit = context.geometry.cell(at: point, scrollOffset: -subrowOffset)
        return PointerCell(line: hit.line, column: hit.column, rightHalf: hit.rightHalf)
    }
}
