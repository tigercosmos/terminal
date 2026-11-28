//
//  ShellCheck+Overlays.swift
//  TerminalLinux
//

import CGtk
import Foundation
import ShellSessions
import TerminalPane
import WorkspaceModel

extension ShellCheck {
    /// What the macOS app draws over a terminal pane, in a real pane of the
    /// app: the OSC 9;4 progress bar and the overlay scrollbar, driven by a
    /// shell's output and by real pointer events, and read back both from
    /// the bars' state and from the pixels the server shows.
    func overlays() async throws {
        let session = workspace.selectedSession
        let surface = try unwrap(surface(session), "the first terminal")
        try await untilPrompt(session)
        // The first launch's few lines fit. (Not a cleared screen: the
        // shell's Ctrl+L pushes the screen into the scrollback.)
        try await until("the first report") { surface.pane.statistics.framesDrawn > 0 }
        expect(
            !surface.scrollbar.model.isActive && surface.scrollbar.thumbFrame == nil,
            "a screen that fits shows no scrollbar"
        )
        try await progressBar(surface, session)
        try await overlayScrollbar(surface, session)
        try await overlaysEndWithTheirPane(surface)
        surface.clear()
        try await untilPrompt(session, "a prompt on a cleared screen")
    }

    // MARK: - Progress

    private func progressBar(_ surface: TerminalSurface, _ session: TerminalSession?) async throws {
        let bar = surface.progressBar
        let area = surface.pane.drawingArea
        expect(bar.display == .hidden && !bar.hasExpiryTimer && !bar.isAnimating, "no progress bar before a report")

        surface.sendText("printf '\\033]9;4;1;42\\a'\n")
        try await until("the 42 % bar") { bar.display == .determinate(percent: 42, tone: .normal) }
        expect(bar.hasExpiryTimer, "OSC 9;4;1;42 shows a determinate bar, which expires unless reported again")
        await settle(0.3)
        let width = Double(gtk_widget_get_width(area))
        let background = Self.rgb(surface.pane.palette.background)
        let accent = Self.rgb(bar.color(for: .normal))
        expect(
            isColor(at: area, width * 0.4, 1, accent),
            "drawn along the pane's top edge in the accent colour, up to 42 % of its width (\(colorText(at: area, width * 0.4, 1)))"
        )
        expect(
            isColor(at: area, width * 0.44, 1, background) && isColor(at: area, width * 0.4, 3, background),
            "and no further, and 2 points tall (\(colorText(at: area, width * 0.44, 1)), \(colorText(at: area, width * 0.4, 3)))"
        )
        try await shoot("progress-determinate")

        surface.sendText("printf '\\033]9;4;2\\a'\n")
        try await until("the error bar") { bar.display == .determinate(percent: 42, tone: .error) }
        await settle(0.3)
        expect(
            isColor(at: area, width * 0.4, 1, Self.rgb(bar.color(for: .error))),
            "an error report keeps the last percent and turns the bar to the error colour (\(colorText(at: area, width * 0.4, 1)))"
        )
        try await shoot("progress-error")

        surface.sendText("printf '\\033]9;4;3\\a'\n")
        try await until("the indeterminate bar") { bar.display == .indeterminate(tone: .normal) }
        expect(bar.isAnimating, "an indeterminate report sweeps a segment, on the frame clock")
        await settle(0.3)
        let track = Self.blend(accent, over: background, alpha: 0.3)
        let samples = (1...9).map { Double($0) * width / 10 }
        let accentSamples = samples.filter { isColor(at: area, $0, 1, accent) }.count
        let trackSamples = samples.filter { isColor(at: area, $0, 1, track) }.count
        expect(
            // A sample may land on the segment's soft edge.
            accentSamples >= 1 && trackSamples >= 5 && accentSamples + trackSamples >= samples.count - 1,
            "over a faint track the whole width (\(accentSamples) segment, \(trackSamples) track of \(samples.count))"
        )
        try await shoot("progress-indeterminate")

        surface.sendText("printf '\\033]9;4;0\\a'\n")
        try await until("the bar to clear") { bar.display == .hidden }
        await settle(0.2)
        expect(
            !bar.isAnimating && !bar.hasExpiryTimer && isColor(at: area, width * 0.4, 1, background),
            "state 0 clears it, with nothing left running (\(colorText(at: area, width * 0.4, 1)))"
        )

        surface.sendText("printf '\\033]9;4;1;5\\a'\n")
        try await until("a bar to expire") { bar.display == .determinate(percent: 5, tone: .normal) }
        let reported = ContinuousClock.now
        try await until("the bar to clear itself", timeout: 20) { bar.display == .hidden }
        let elapsed = (ContinuousClock.now - reported).components
        let after = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        expect(after >= 14 && after <= 17 && !bar.hasExpiryTimer, "and it clears itself 15 s after the last report (\(after) s)")
    }

    // MARK: - Scrollbar

    private func overlayScrollbar(_ surface: TerminalSurface, _ session: TerminalSession?) async throws {
        let bar = surface.scrollbar
        let pane = surface.pane
        let area = pane.drawingArea
        let terminal = try unwrap(pane.session, "the pane's session")
        let input = try unwrap(input, "the injector")
        let width = Double(gtk_widget_get_width(area))
        let height = Double(gtk_widget_get_height(area))
        let background = Self.rgb(pane.palette.background)
        let away = try unwrap(rootPoint(area, width / 2, height / 2), "the pane's centre")
        input.move(toRootX: away.x, y: away.y)

        // Output streaming at the bottom: the thumb sits at the bottom and
        // shortens as the scrollback grows.
        surface.sendText("for i in $(seq 1 160); do echo stream $i; sleep 0.05; done\n")
        try await until("the bar during streaming output") { bar.model.isActive && bar.model.isShown }
        try await until("a second report while streaming") { bar.model.proportion < 0.95 }
        let streamingProportion = bar.model.proportion
        await settle(0.5)
        expect(
            bar.model.position == 1 && bar.model.proportion < streamingProportion && bar.model.isShown,
            "while output streams the thumb stays at the bottom, shortening (\(streamingProportion) → \(bar.model.proportion))"
        )
        try await shoot("scrollbar-streaming")
        try await untilPrompt(session, "the stream's end", timeout: 15)

        surface.sendText("seq 1 600\n")
        try await until("the long output's end") { [self] in text(session).hasSuffix("\n600\n$") }
        var counts = (0, 0)
        try await until("the bar to show the long output") {
            counts = terminal.withSnapshot { ($0.total_lines, $0.screen_lines) } ?? (0, 0)
            return bar.model.isActive && bar.model.position == 1 && bar.model.isShown
                && abs(bar.model.proportion - Double(counts.1) / Double(counts.0)) < 1e-9
        }
        let revealed = ContinuousClock.now
        expect(counts.0 > 600, "its length is the viewport's share of the content (\(counts.1) of \(counts.0) rows)")
        let thumb = try unwrap(bar.thumbFrame, "the thumb")
        let length = max(24, (height - 6) * Double(counts.1) / Double(counts.0))
        expect(
            abs(thumb.height - length) < 0.01 && abs(thumb.maxY - (height - 3)) < 0.01
                && thumb.maxX == width - 3 && thumb.width == 5,
            "a 5-point thumb at the right edge, at the bottom of the track (\(thumb))"
        )
        await settle(0.2)
        let foreground = Self.rgb(pane.palette.foreground)
        expect(
            isColor(at: area, thumb.midX, thumb.midY, Self.blend(foreground, over: background, alpha: 0.35)),
            "drawn in the pane's foreground at 35 % (\(colorText(at: area, thumb.midX, thumb.midY)))"
        )
        try await until("the bar to fade when idle", timeout: 4) {
            !bar.model.isShown && bar.opacity == 0 && !bar.isAnimating
        }
        let idle = (ContinuousClock.now - revealed).components
        let faded = Double(idle.seconds) + Double(idle.attoseconds) / 1e18
        expect(faded >= 1.3 && faded < 2.5, "it fades out 1.1 s after the last change, over 0.4 s (\(faded) s)")
        await settle(0.1)
        expect(isColor(at: area, thumb.midX, thumb.midY, background), "and is gone from the screen")

        // Faded, the strip is the pane's: a selection can start in it, and
        // is dragged left over a row's text.
        let row = height - 8 - (Double(pane.geometry?.metrics.cellHeight ?? 16) * 3.5)
        let stripStart = try unwrap(rootPoint(area, width - 6, row), "a point in the strip")
        let leftward = try unwrap(rootPoint(area, 2, row), "the row's start")
        input.move(toRootX: stripStart.x, y: stripStart.y)
        await settle(0.1)
        input.button(1, down: true)
        await settle(0.05)
        for step in 1...6 {
            input.move(toRootX: stripStart.x + (leftward.x - stripStart.x) * step / 6, y: stripStart.y)
            await settle(0.03)
        }
        input.button(1, down: false)
        try await until("a selection from the strip") { terminal.hasSelection }
        let selected = terminal.selectionText() ?? ""
        expect(
            selected.contains("59") && terminal.displayOffset == 0 && !bar.model.isDragging && !bar.model.isShown,
            "a press in the strip while the bar is faded out goes to the pane: it starts a selection (\(selected.trimmingCharacters(in: .whitespaces))), and scrolls nothing"
        )
        terminal.clearSelection()
        pane.requestRedraw(fullDamage: true)

        // Scrolled back with the wheel, the bar shows; on it, it widens and
        // stays.
        input.move(toRootX: away.x, y: away.y)
        await settle(0.1)
        for _ in 0..<3 {
            input.click(4)
            await settle(0.03)
        }
        try await until("the wheel to scroll back") { terminal.displayOffset > 0 }
        try await until("the bar to show the scrolled-back viewport") {
            bar.model.isShown && bar.model.position < 1
        }
        let shownThumb = try unwrap(bar.thumbFrame, "the thumb")
        let onThumb = try unwrap(rootPoint(area, width - 5, shownThumb.midY), "the thumb's centre")
        input.move(toRootX: onThumb.x, y: onThumb.y)
        try await until("the hover") { bar.model.isHovering }
        expect(
            bar.thumbFrame?.width == 8 && !bar.hasFadeTimer,
            "the wheel shows it; hovered, the thumb widens to 8 points and stays up"
        )
        await settle(1.6)
        expect(bar.model.isShown && bar.opacity == 1, "for as long as the pointer is on it")
        if let widened = bar.thumbFrame {
            expect(
                isColor(at: area, widened.midX, widened.midY, Self.blend(foreground, over: background, alpha: 0.5)),
                "at 50 % (\(colorText(at: area, widened.midX, widened.midY)))"
            )
        }
        try await shoot("scrollbar-hovered")

        // A click in the empty track jumps there, centring the thumb.
        let history = counts.0 - counts.1
        let thumbLength = bar.model.thumbLength(height: height)
        let travel = height - 6 - thumbLength
        let trackY = 3 + thumbLength / 2 + travel * 0.2
        let trackPoint = try unwrap(rootPoint(area, width - 5, trackY), "a point on the track")
        input.move(toRootX: trackPoint.x, y: trackPoint.y)
        await settle(0.08)
        input.click(1)
        try await until("the jump") { !bar.model.isDragging && abs(bar.model.position - 0.2) < 0.01 }
        let jumped = history - Int((Double(history) * bar.model.position).rounded())
        try await until("the viewport to follow the jump") { terminal.displayOffset == jumped }
        expect(
            !terminal.hasSelection,
            "a click on the track jumps the viewport there (offset \(terminal.displayOffset) of \(history)), and the pane never sees it"
        )

        // Dragging the thumb scrolls with it, past the end to the bottom.
        try await until("the thumb at the jump") { bar.thumbFrame.map { abs($0.midY - trackY) < 1 } ?? false }
        let grab = try unwrap(rootPoint(area, width - 5, trackY + 5), "a point on the thumb")
        input.move(toRootX: grab.x, y: grab.y)
        await settle(0.08)
        input.button(1, down: true)
        await settle(0.05)
        let distance = Int(travel * 0.3)
        for step in 1...6 {
            input.move(toRootX: grab.x, y: grab.y + distance * step / 6)
            await settle(0.03)
        }
        try await until("the drag to move the thumb") { abs(bar.model.position - (0.2 + Double(distance) / travel)) < 0.01 }
        let dragged = history - Int((Double(history) * bar.model.position).rounded())
        try await until("the viewport to follow the drag") { terminal.displayOffset == dragged }
        expect(bar.model.isDragging, "a drag on the thumb scrolls the viewport with it (offset \(dragged))")
        input.move(toRootX: grab.x, y: grab.y + Int(height))
        try await until("the drag past the end") { terminal.displayOffset == 0 && bar.model.position == 1 }
        input.button(1, down: false)
        try await until("the drag to end") { !bar.model.isDragging }
        expect(!terminal.hasSelection, "dragged past the end, it reaches the live bottom; the pane never saw the drag")

        // Scrolled back while output arrives: the viewport stays on its rows
        // and the thumb moves up as the scrollback grows below it.
        input.move(toRootX: away.x, y: away.y)
        surface.sendText("sleep 1; seq 1 300 | sed 's/^/later /'\n")
        await settle(0.2)
        for _ in 0..<5 {
            input.click(4)
            await settle(0.03)
        }
        try await until("scrolled back before the output") { terminal.displayOffset > 0 }
        await settle(0.1)
        let before = (lines: terminal.visibleLines(), offset: terminal.displayOffset, position: bar.model.position)
        try await until("the later output", timeout: 5) {
            terminal.displayOffset >= before.offset + 300
        }
        try await until("the bar to catch up") { bar.model.position < before.position }
        let snapshot = try unwrap(
            terminal.withSnapshot { ($0.total_lines, $0.screen_lines, Int($0.display_offset)) }, "the counts"
        )
        let expected = TerminalPaneScrollPosition(
            totalLines: snapshot.0, screenLines: snapshot.1, displayOffset: snapshot.2
        )
        expect(
            terminal.visibleLines() == before.lines
                && abs(bar.model.position - Double(expected.topRow) / Double(expected.totalRows - expected.viewportRows)) < 1e-9,
            "output while scrolled back keeps the viewport on its rows, and the thumb moves up to match (\(before.position) → \(bar.model.position))"
        )
        surface.sendText("\n")
        try await until("back at the bottom") { terminal.displayOffset == 0 && bar.model.position == 1 }

        // A full-screen program's alternate screen keeps no scrollback.
        surface.sendText("printf '\\033[?1049h'; read; printf '\\033[?1049l'\n")
        try await until("the alternate screen") { !bar.model.isActive }
        expect(bar.thumbFrame == nil && !bar.hasFadeTimer, "on the alternate screen, with no scrollback, the bar is hidden")
        let strip = try unwrap(rootPoint(area, width - 5, height / 2), "the strip")
        input.move(toRootX: strip.x, y: strip.y)
        await settle(0.1)
        expect(!bar.model.isHovering, "and the strip is the program's")
        input.move(toRootX: away.x, y: away.y)
        surface.sendText("\n")
        try await until("the primary screen again") { bar.model.isActive && bar.model.position == 1 }
        expect(true, "and back on the primary screen it returns")
    }

    // MARK: - Lifetime

    /// No timer or animation outlives its pane, and an unmapped bar stops
    /// sweeping until it shows again.
    private func overlaysEndWithTheirPane(_ first: TerminalSurface) async throws {
        let project = try unwrap(workspace.selectedProject, "the project")
        first.sendText("printf '\\033]9;4;3\\a'\n")
        try await until("the first bar sweeping") { first.progressBar.isAnimating }

        activate("new-session")
        try await until("a second tab") { project.tabs.count == 2 }
        let session = project.selectedSession
        try await untilPrompt(session, "the second tab's prompt")
        try await until("the first pane to be hidden") { gtk_widget_get_mapped(first.pane.drawingArea) == 0 }
        expect(
            !first.progressBar.isAnimating && first.progressBar.display == .indeterminate(tone: .normal),
            "a pane's bar stops sweeping while the pane is not shown, and keeps its report"
        )

        let closing = try unwrap(surface(session), "the second terminal")
        closing.sendText("seq 1 300; printf '\\033]9;4;3\\a'\n")
        try await until("the second bars") {
            closing.progressBar.isAnimating && closing.scrollbar.hasFadeTimer
        }
        activate("close-pane")
        try await until("the second tab to close") { project.tabs.count == 1 }
        expect(
            closing.isClosed && !closing.progressBar.isAnimating && !closing.progressBar.hasExpiryTimer
                && !closing.scrollbar.hasFadeTimer && !closing.scrollbar.isAnimating,
            "closing a pane stops its bars' timers and animations with it"
        )

        try await until("the first pane again") { gtk_widget_get_mapped(first.pane.drawingArea) != 0 }
        try await until("its bar sweeping again") { first.progressBar.isAnimating }
        expect(true, "shown again, the first pane's bar sweeps again")
        first.sendText("printf '\\033]9;4;0\\a'\n")
        try await until("the first bar to clear") { first.progressBar.display == .hidden }
    }

    // MARK: - Pixels

    typealias RGB = (red: Double, green: Double, blue: Double)

    /// A point of `widget` on the nested server's root window.
    func rootPoint(_ widget: UnsafeMutablePointer<GtkWidget>, _ x: Double, _ y: Double) -> (x: Int, y: Int)? {
        guard let native = gtk_widget_get_native(widget), let input else { return nil }
        let nativeWidget = terminal_gtk_widget(UnsafeMutableRawPointer(native))!
        var nativeX = 0.0
        var nativeY = 0.0
        guard gtk_widget_translate_coordinates(widget, nativeWidget, x, y, &nativeX, &nativeY) != 0 else { return nil }
        var dx = 0.0
        var dy = 0.0
        gtk_native_get_surface_transform(native, &dx, &dy)
        guard let surface = gtk_native_get_surface(native), terminal_gdk_surface_is_x11(surface) != 0 else { return nil }
        let origin = input.rootPosition(of: gdk_x11_surface_get_xid(surface))
        return (origin.x + Int(nativeX + dx), origin.y + Int(nativeY + dy))
    }

    private func pixel(at widget: UnsafeMutablePointer<GtkWidget>, _ x: Double, _ y: Double) -> (red: Int, green: Int, blue: Int)? {
        guard let point = rootPoint(widget, x, y) else { return nil }
        return screen?.pixel(x: point.x, y: point.y)
    }

    /// Within a few levels of `color` on each channel: what blending and the
    /// server's 8 bits leave of an exact match.
    private func isColor(at widget: UnsafeMutablePointer<GtkWidget>, _ x: Double, _ y: Double, _ color: RGB) -> Bool {
        guard let pixel = pixel(at: widget, x, y) else { return false }
        return abs(Double(pixel.red) - color.red) <= 6 && abs(Double(pixel.green) - color.green) <= 6
            && abs(Double(pixel.blue) - color.blue) <= 6
    }

    private func colorText(at widget: UnsafeMutablePointer<GtkWidget>, _ x: Double, _ y: Double) -> String {
        guard let pixel = pixel(at: widget, x, y) else { return "no pixel" }
        return String(format: "#%02x%02x%02x", pixel.red, pixel.green, pixel.blue)
    }

    static func rgb(_ value: UInt32) -> RGB {
        (Double((value >> 16) & 0xff), Double((value >> 8) & 0xff), Double(value & 0xff))
    }

    static func rgb(_ color: GdkRGBA) -> RGB {
        (Double(color.red) * 255, Double(color.green) * 255, Double(color.blue) * 255)
    }

    static func blend(_ color: RGB, over background: RGB, alpha: Double) -> RGB {
        (
            background.red + (color.red - background.red) * alpha,
            background.green + (color.green - background.green) * alpha,
            background.blue + (color.blue - background.blue) * alpha
        )
    }
}
