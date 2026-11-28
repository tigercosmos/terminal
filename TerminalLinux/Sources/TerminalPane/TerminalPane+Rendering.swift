//
//  TerminalPane+Rendering.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import CTerminalAlacritty
import Foundation
import GtkInterop
import SurfacePointer
import TerminalSurface

/// What one drawn frame was, for `frameObserver`.
public struct TerminalPaneFrameReport: Sendable {
    public enum Kind: Sendable, Equatable {
        /// Built from a fresh snapshot. `rebuiltRows` is nil when every row
        /// was rebuilt, else how many the damage named.
        case built(rebuiltRows: Int?)
        /// The previous frame again: a synchronized update was still open.
        case heldForSynchronizedUpdate
        /// No session yet, or closed: the background alone.
        case empty
    }

    public var kind: Kind
    /// CPU time from the start of the render signal to the end of the draw
    /// calls: snapshot, instance building, atlas and instance upload. The GPU
    /// runs on after it.
    public var cpuTime: Duration
    public var instanceCount: Int
    public var displayOffset: Int
    /// The grid this frame drew, while `keepsFrameGrid` is on.
    public var grid: TerminalPaneGrid?
}

extension TerminalPane {
    // MARK: - Wakeups

    /// Output was parsed. A wakeup only means bytes arrived — a heartbeat or
    /// a cursor query moves nothing — so damage is asked for before a frame
    /// is: an empty answer with nothing else pending draws nothing.
    func outputDidArrive() {
        // A program may have just switched focus reporting on; it gets the
        // current state at once, as on macOS.
        updateFocusReport()
        // Output must not restart the blink: animated programs wake the PTY
        // many times a second while the user is idle.
        collectDamage()
    }

    /// Moves the emulator's damage into the pane's and asks for a frame if
    /// any is pending. During a synchronized update the damage stays in the
    /// emulator, to be taken once the update ends.
    func collectDamage() {
        guard let session, !session.isClosed, !isClosed else { return }
        if session.isInSynchronizedUpdate {
            isFrameDeferred = true
            scheduleSynchronizedUpdateRetry()
            return
        }
        isFrameDeferred = false
        if let rows = session.takeDamage() {
            pendingDamage.formUnion(rows)
        } else {
            needsFullRedraw = true
        }
        guard needsFullRedraw || !pendingDamage.isEmpty else {
            statistics.wakeupsWithoutDamage += 1
            return
        }
        queueRender()
    }

    /// Full-screen programs use DEC mode 2026 to replace a screen atomically,
    /// and the half-built grid must never be shown. The wakeup that would
    /// normally redraw never comes if a program leaves the update open and
    /// waits for input; the bridge expires such an update after a timeout,
    /// so the pane comes back to look — the macOS view's retry, 0.2 s.
    ///
    /// The retry only collects while a frame is still owed: when the update
    /// ended normally, its wakeup already did. That matters here more than on
    /// macOS because the emulator reports the cursor's row as damaged on
    /// every call, so a needless collection always costs a frame.
    func scheduleSynchronizedUpdateRetry() {
        guard synchronizedUpdateRetry == nil, !isClosed else { return }
        synchronizedUpdateRetry = GLibTimeout.once(after: 200) { [weak self] in
            guard let self else { return }
            synchronizedUpdateRetry = nil
            guard isFrameDeferred else { return }
            statistics.synchronizedUpdateRetries += 1
            collectDamage()
        }
    }

    // MARK: - Frames

    /// `GtkGLArea::render`. GTK hands the area a texture from a pool and
    /// shows whatever is drawn into it, so every call draws a whole frame:
    /// skipping is decided before a render is asked for, never here.
    func render() -> Bool {
        guard renderer.isPrepared else { return false }
        let started = ContinuousClock.now
        geometryDidChange(duringSnapshot: true)
        guard let geometry else { return false }
        let scale = Int(geometry.metrics.scale)
        let pixelWidth = Int(geometry.viewSize.width) * scale
        let pixelHeight = Int(geometry.viewSize.height) * scale

        var kind = TerminalPaneFrameReport.Kind.empty
        var displayOffset = 0
        var frame = SurfaceFrame(
            instances: [], clearColor: palette.background, viewportSize: geometry.viewSize
        )
        var grid: TerminalPaneGrid?
        var cursorBlinks: Bool?
        if let session, !session.isClosed {
            if session.isInSynchronizedUpdate, var held = lastFrame {
                // GTK asked for a frame (a resize) while a program
                // is mid-update: show the last complete screen again.
                held.viewportSize = geometry.viewSize
                frame = held
                grid = lastFrameGrid
                kind = .heldForSynchronizedUpdate
                statistics.framesHeldForSynchronizedUpdate += 1
                isFrameDeferred = true
                scheduleSynchronizedUpdateRetry()
            } else if let built = buildFrame(session: session, geometry: geometry) {
                frame = built.frame
                grid = built.grid
                displayOffset = built.displayOffset
                cursorBlinks = built.cursorBlinks
                kind = .built(rebuiltRows: built.rebuiltRows)
            }
        }
        if kind == .empty { imageLayout.removeAll() }

        do {
            try renderer.draw(frame, atlas: atlas, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        } catch {
            reportRenderingFailure("a frame failed to draw: \(error)")
            return false
        }
        if kind != .heldForSynchronizedUpdate {
            lastFrame = frame
            lastFrameGrid = grid
        }
        statistics.framesDrawn += 1
        if !isRenderRequested { statistics.framesDrawnUnrequested += 1 }
        isRenderRequested = false
        let cpuTime = ContinuousClock.now - started

        if !captureRequests.isEmpty {
            let capture = TerminalPaneCapture(
                pixelWidth: pixelWidth, pixelHeight: pixelHeight, scale: scale,
                geometry: geometry, translation: frame.translation.y, grid: grid,
                wasHeldForSynchronizedUpdate: kind == .heldForSynchronizedUpdate,
                hasFocus: hasEffectiveFocus, cursorVisible: !cursorBlinking || cursorVisible
            )
            let requests = captureRequests
            captureRequests.removeAll()
            DispatchQueue.main.async { requests.forEach { $0(capture) } }
        }

        let report = TerminalPaneFrameReport(
            kind: kind, cpuTime: cpuTime, instanceCount: frame.instances.count,
            displayOffset: displayOffset, grid: keepsFrameGrid ? grid : nil
        )
        // Out of GTK's snapshot before anything that may touch widgets or
        // call an owner: the input method's cursor, the composition overlay,
        // the scroll report, the blink timer.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let cursorBlinks { updateCursorBlinking(cursorBlinks) }
            frameDidDraw(report)
        }
        return true
    }

    private struct BuiltFrame {
        var frame: SurfaceFrame
        var grid: TerminalPaneGrid?
        var displayOffset: Int
        var rebuiltRows: Int?
        var cursorBlinks: Bool
        var columns: Int
        var rows: Int
        var hasOverscan: Bool
    }

    /// The per-frame recipe: take the damage, snapshot, shift for a smooth
    /// scroll with the row below the viewport, underline the hovered link,
    /// build, then lay out the Kitty images over the grid just built.
    private func buildFrame(session: AlacrittySession, geometry: PaneGeometry) -> BuiltFrame? {
        // nil rebuilds every row: a full-damage frame, or a change the
        // emulator never saw — resize, palette, selection, hovered link.
        // Taken even when everything is rebuilt anyway, so damage this frame
        // already covers does not ask for another frame at the next wakeup.
        let emulatorDamage = session.takeDamage()
        var damage: [Int]?
        if !needsFullRedraw, let emulatorDamage {
            damage = Array(pendingDamage.union(emulatorDamage))
        }
        needsFullRedraw = false
        pendingDamage.removeAll()

        let hoveredLink = hoveredLink
        let hasFocus = hasEffectiveFocus
        let cursorVisible = !cursorBlinking || self.cursorVisible
        let translationY = frameTranslationY
        let copiesGrid = keepsFrameGrid || !captureRequests.isEmpty
        var scrollPosition: TerminalPaneScrollPosition?

        var built = session.withFrameSnapshot { snapshot, overscanRow -> BuiltFrame in
            var snapshot = snapshot
            let displayOffset = Int(snapshot.display_offset)
            // Anything that jumps the viewport to the live bottom — typing,
            // a shortcut — leaves no row below to reveal; the provider resets
            // its sub-row shift when it sees offset 0.
            let translation = translationY?(displayOffset) ?? 0
            if let hoveredLink {
                Self.underline(hoveredLink, in: &snapshot)
            }
            let overscan = translation != 0 ? overscanRow() : nil
            scrollPosition = TerminalPaneScrollPosition(
                totalLines: snapshot.total_lines, screenLines: snapshot.screen_lines,
                displayOffset: displayOffset
            )
            let frame = builder.frame(
                snapshot: snapshot,
                overscanRow: overscan,
                geometry: geometry,
                atlas: atlas,
                damagedRows: damage,
                cursorVisible: cursorVisible,
                hasFocus: hasFocus,
                scrollOffset: translation
            )
            return BuiltFrame(
                frame: frame,
                grid: copiesGrid
                    ? TerminalPaneGrid(snapshot: snapshot, cursorVisible: cursorVisible, hasFocus: hasFocus)
                    : nil,
                displayOffset: displayOffset,
                rebuiltRows: damage?.count,
                cursorBlinks: snapshot.cursor_blinking,
                columns: snapshot.columns,
                rows: snapshot.rows,
                hasOverscan: overscan != nil
            )
        }
        // Images are taken every frame, not only when the damage says the
        // screen changed: a placement moves with every line of output that
        // scrolls it, and the bridge reports an image added or deleted as
        // full damage, so whichever frame follows draws what is there now.
        // A separate call from the grid's, as on macOS: output parsed in
        // between can put the images a line off the text for one frame, and
        // the damage it leaves asks for the frame that puts them back.
        if let grid = built {
            built?.frame.images = session.withKittySnapshot { snapshot in
                imageLayout.images(
                    from: snapshot, geometry: geometry, columns: grid.columns, rows: grid.rows,
                    scrollOffset: grid.frame.translation.y, hasOverscan: grid.hasOverscan
                )
            } ?? .none
        }
        if let scrollPosition {
            lastScrollbackLines = scrollPosition.totalRows - scrollPosition.viewportRows
            if scrollPosition != lastScrollPosition {
                lastScrollPosition = scrollPosition
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    delegate?.terminalPane(self, didScroll: scrollPosition)
                }
            }
        }
        return built
    }

    /// Snapshot cells are rebuilt by the bridge for every snapshot, so the
    /// transient hover underline added here cannot leak into terminal state —
    /// the macOS view marks the same cells the same way.
    static func underline(_ link: PointerLink, in snapshot: inout TerminalSnapshot) {
        guard snapshot.columns > 0, snapshot.rows > 0, let cells = snapshot.cells else { return }
        let mutableCells = UnsafeMutablePointer(mutating: cells)
        let firstRow = max(link.startLine, 0)
        let lastRow = min(link.endLine, snapshot.rows - 1)
        guard firstRow <= lastRow else { return }
        for row in firstRow...lastRow {
            let firstColumn = row == link.startLine ? link.startColumn : 0
            let lastColumn = row == link.endLine ? link.endColumn : snapshot.columns - 1
            let clampedFirst = max(firstColumn, 0)
            let clampedLast = min(lastColumn, snapshot.columns - 1)
            guard clampedFirst <= clampedLast else { continue }
            for column in clampedFirst...clampedLast {
                mutableCells[row * snapshot.columns + column].flags |= UInt16(TERMINAL_CELL_UNDERLINE)
            }
        }
    }

    private func frameDidDraw(_ report: TerminalPaneFrameReport) {
        updatePreeditOverlay()
        frameObserver?(report)
    }

    // MARK: - Capture

    /// Kitty placements the last frame drew. For checks: an image is decoded
    /// off the main thread, so the frame that first shows it draws without
    /// it, and a check that judges the image waits for this.
    public var drawnImageCount: Int { renderer.lastFrame.drawnImages }
    /// Images being decoded, or decoded and waiting for a frame to upload.
    public var pendingImageCount: Int { renderer.pendingImageCount }
    /// Bytes of Kitty image textures the pane holds.
    public var imageTextureBytes: Int { renderer.imageTextureBytes }

    /// The GL context the renderer prepared in, for logs: nil before realize.
    public var rendererDescription: String? {
        guard let info = renderer.contextInfo else { return nil }
        return "\(info.versionString) — \(info.renderer) — instancing: \(info.instancing)"
    }

    /// Draws a frame and hands back what it put in the framebuffer, read with
    /// `glReadPixels` before GTK takes the texture, along with the grid the
    /// frame was built from. For checks and bug reports; costs a full read of
    /// the framebuffer.
    public func captureNextFrame(_ completion: @escaping @MainActor (TerminalPaneCapture) -> Void) {
        captureRequests.append(completion)
        guard !isClosed else { return }
        queueRender()
    }

    // MARK: - Cursor blink

    /// The snapshot says whether the cursor blinks — the configured default,
    /// or what a program chose with DECSCUSR.
    func updateCursorBlinking(_ blinking: Bool) {
        if blinking != cursorBlinking {
            cursorBlinking = blinking
            cursorVisible = true
        }
        updateCursorTimer()
    }

    /// Blinks only where it is seen and can be typed into: a focused pane,
    /// with a shell. Otherwise the cursor stays solid and the pane idles.
    func updateCursorTimer() {
        let shouldBlink = cursorBlinking && hasEffectiveFocus && !isClosed
            && session?.hasExited == false
        guard shouldBlink else {
            blinkTimer?.cancel()
            blinkTimer = nil
            if !cursorVisible {
                cursorVisible = true
                requestRedraw(fullDamage: false)
            }
            return
        }
        guard blinkTimer == nil else { return }
        blinkTimer = GLibTimeout(milliseconds: 500) { [weak self] in
            guard let self, cursorBlinking else { return false }
            cursorVisible.toggle()
            requestRedraw(fullDamage: false)
            return true
        }
    }

    /// Typing shows the cursor at once and restarts its phase.
    func resetCursorBlink() {
        guard cursorBlinking else { return }
        blinkTimer?.cancel()
        blinkTimer = nil
        cursorVisible = true
        updateCursorTimer()
        requestRedraw(fullDamage: false)
    }
}
