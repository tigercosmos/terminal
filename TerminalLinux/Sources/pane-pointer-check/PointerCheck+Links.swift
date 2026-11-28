//
//  PointerCheck+Links.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import PanePointerGtk
import SurfacePointer
import TerminalPane

extension PointerCheck {
    /// `TERMINAL_CELL_UNDERLINE` from the bridge's header, which this target
    /// does not import.
    private var underlineFlag: UInt16 { 1 << 3 }

    func capture() async -> TerminalPaneCapture {
        await withCheckedContinuation { continuation in
            pane.captureNextFrame { continuation.resume(returning: $0) }
        }
    }

    /// Whether any device pixel of a cell differs between two frames.
    private func cellDiffers(_ first: TerminalPaneCapture, _ second: TerminalPaneCapture, line: Int, column: Int) -> Bool {
        let rect = first.pixelRect(line: line, column: column)
        for y in rect.y..<(rect.y + rect.height) {
            for x in rect.x..<(rect.x + rect.width) where first.pixel(x: x, y: y) != second.pixel(x: x, y: y) {
                return true
            }
        }
        return false
    }

    /// Moves onto a cell and waits until the controller has the pointer
    /// there.
    private func hover(line: Int, column: Int) async throws {
        let target = point(line: line, column: column)
        move(to: target)
        try await until("the pointer over (\(line),\(column))") { [self] in
            attachment.controller.pointerLocation.map {
                abs($0.x - target.x) <= 1 && abs($0.y - target.y) <= 1
            } == true
        }
    }

    // MARK: - Steps

    func linkHover() async throws {
        let url = "https://example.com/pointer-check"
        try await runClean("printf 'see \(url) here\\n'")
        guard let at = locate(url) else { throw CheckFailure("the URL did not print") }
        try await hover(line: at.line, column: at.column + 10)
        // The first capture's frame may be one GTK drew for the move; the
        // second is surely after it.
        _ = await capture()
        let plain = await capture()
        expect(pane.hoveredLink == nil, "without Ctrl, hovering a URL does nothing")

        input.key(Keysym.controlL, down: true)
        try await until("the link to light up") { [self] in pane.hoveredLink != nil }
        let link = pane.hoveredLink
        expect(link?.value == url, "pressing Ctrl over the URL hovers it, without moving: \(link?.value ?? "nil")")
        expect(
            link?.startLine == at.line && link?.startColumn == at.column
                && link?.endColumn == at.column + url.count - 1,
            "the hovered link spans the URL's cells"
        )
        try await until("the hand pointer") { [self] in cursorName(of: pane.drawingArea) == "pointer" }
        expect(true, "the pointer becomes the hand")

        let underlined = await capture()
        let linkColumns = at.column..<(at.column + url.count)
        let flagged = linkColumns.allSatisfy { ((underlined.grid?[at.line, $0].flags ?? 0) & underlineFlag) != 0 }
        let unflagged = (0..<at.column).allSatisfy { ((underlined.grid?[at.line, $0].flags ?? 0) & underlineFlag) == 0 }
        expect(flagged && unflagged, "the frame's grid underlines the link's cells and only those")
        let changed = linkColumns.filter { cellDiffers(plain, underlined, line: at.line, column: $0) }
        let others = (0..<geometry.columns).filter { !linkColumns.contains($0) }
            .filter { cellDiffers(plain, underlined, line: at.line, column: $0) }
        expect(
            changed.count == url.count && others.isEmpty,
            "the pane's framebuffer shows the underline: \(changed.count) of \(url.count) link cells "
                + "changed, \(others.count) other cells on the row changed"
        )

        input.key(Keysym.controlL, down: false)
        try await until("the link to go dark") { [self] in pane.hoveredLink == nil }
        try await until("the text pointer") { [self] in cursorName(of: pane.drawingArea) == "text" }
        expect(true, "releasing Ctrl drops the underline and the hand")
        try await nextFrame()
        let after = await capture()
        expect(
            linkColumns.allSatisfy { !cellDiffers(plain, after, line: at.line, column: $0) },
            "and the framebuffer is back to the plain frame"
        )
    }

    func linkHoverFollowsGrid() async throws {
        let url = "https://example.com/moving"
        // Output that arrives while Ctrl is held: three lines and a prompt
        // push the URL up under a pointer that does not move.
        run("clear; seq 1 80; printf 'see \(url) here\\n'; sleep 1.5; seq 1 3")
        try await until("the URL") { [self] in locate(url) != nil }
        guard let at = locate(url) else { throw CheckFailure("the URL did not print") }
        try await hover(line: at.line, column: at.column + 5)
        input.key(Keysym.controlL, down: true)
        try await until("the link to light up") { [self] in pane.hoveredLink?.value == url }
        try await untilPrompt()
        try await until("the hover to follow the output") { [self] in pane.hoveredLink == nil }
        expect(
            locate(url)?.line != at.line,
            "output moved the URL off the still pointer and the underline went with it (a wakeup, no motion)"
        )
        expect(cursorName(of: pane.drawingArea) == "text", "and the hand went back to the text pointer")

        // Onto the URL's new place, then scroll it away and back by wheel.
        guard let moved = locate(url) else { throw CheckFailure("the URL scrolled off") }
        try await hover(line: moved.line, column: moved.column + 5)
        try await until("the moved link to light up") { [self] in pane.hoveredLink?.value == url }
        input.click(4)
        try await until("a notch into the scrollback") { [self] in session.displayOffset == 3 }
        try await until("the hover to follow the scroll") { [self] in pane.hoveredLink == nil }
        expect(true, "scrolling the URL out from under the pointer drops the underline")
        input.click(5)
        try await until("back at the bottom") { [self] in session.displayOffset == 0 }
        try await until("the hover to come back") { [self] in pane.hoveredLink?.value == url }
        expect(true, "scrolling it back under the pointer lights it again")
        input.key(Keysym.controlL, down: false)
        try await until("the link to go dark") { [self] in pane.hoveredLink == nil }
    }

    func linkOpen() async throws {
        let url = "https://example.com/pointer-check"
        try await runClean("printf 'see \(url) here\\n'")
        guard let at = locate(url) else { throw CheckFailure("the URL did not print") }
        session.clearSelection()
        let openedBefore = openedLinks.count
        let publishedBefore = published.count
        await clickGap()
        try await hover(line: at.line, column: at.column + 3)
        input.key(Keysym.controlL, down: true)
        try await until("the link to light up") { [self] in pane.hoveredLink != nil }
        input.click(1)
        input.key(Keysym.controlL, down: false)
        try await until("the open closure") { [self] in openedLinks.count > openedBefore }
        expect(
            openedLinks.last?.value == url,
            "Ctrl-click hands the URL to the open closure: \(openedLinks.last?.value ?? "")"
        )
        try await settle()
        expect(selection() == nil && published.count == publishedBefore, "and selects nothing")

        // The default policy, through `followLink`, with every outlet a
        // recorder: nothing here can reach a browser.
        let file = (workDirectory as NSString).appendingPathComponent("notes.txt")
        try "notes\n".write(toFile: file, atomically: true, encoding: .utf8)
        func follow(_ value: String) {
            attachment.followLink(PointerLink(value: value, startLine: 0, startColumn: 0, endLine: 0, endColumn: 0))
        }
        let counts = { [self] in (openedURLs.count, confirmedURLs.count, openedFiles.count) }
        follow("https://example.com/a")
        follow("mailto:someone@example.com")
        expect(openedURLs.map(\.absoluteString) == ["https://example.com/a", "mailto:someone@example.com"],
               "http, https and mailto open without asking")
        follow("ssh://evil.example/")
        follow("javascript:alert(1)")
        expect(confirmedURLs.map(\.absoluteString) == ["ssh://evil.example/", "javascript:alert(1)"],
               "any other scheme goes to the confirmation closure")
        follow("./notes.txt:12:3")
        follow("file://\(file)")
        // A bare `name.ext:12` also parses as a URL whose scheme is
        // `name.ext`; it is tried as the path a compiler meant first.
        follow("notes.txt:12")
        let realFile = URL(fileURLWithPath: file).resolvingSymlinksInPath().path
        expect(
            openedFiles.count == 3 && openedFiles.allSatisfy { $0.resolvingSymlinksInPath().path == realFile },
            "a relative path with :line:column, a bare notes.txt:12 and a file URL resolve to the file, "
                + "against the shell's directory: \(openedFiles.map(\.path))"
        )
        let before = counts()
        follow("missing.txt")
        follow("file:///nonexistent/pointer-check")
        follow("not a link")
        expect(counts() == before, "a path that does not exist and text with no scheme open nothing")

        // Inside ssh the app resolves on the host (`TerminalSurface`): a
        // path is the host's, never revealed here — even one this machine
        // has beside the shell — and goes to `openHostFile`.
        var hostFiles: [String] = []
        attachment.openHostFile = { hostFiles.append($0) }
        attachment.linkTarget = { PaneLinkTarget(resolvingOnHost: $0, relativeTo: "/srv/far") }
        let beforeHost = counts()
        follow("only-there.txt:4")
        follow("./notes.txt")
        follow("https://example.com/b")
        expect(
            hostFiles == ["/srv/far/only-there.txt", "/srv/far/notes.txt"]
                && openedFiles.count == beforeHost.2 && openedURLs.last?.absoluteString == "https://example.com/b",
            "with the app's host resolution a path goes to openHostFile, resolved on the host, and nothing "
                + "of this machine is revealed; a URL still opens (\(hostFiles))"
        )
        attachment.linkTarget = nil
        attachment.openHostFile = { _ in }
        follow("./notes.txt")
        expect(openedFiles.count == beforeHost.2 + 1 && hostFiles.count == 2,
               "and without it a path that exists here is revealed, as before")

        // The same policy from a real click: an OSC 8 link whose text reads
        // as a web address but whose target is not one.
        attachment.openLink = { [weak attachment] link in attachment?.followLink(link) }
        try await runClean("printf '\\e]8;;ssh://evil.example/x\\e\\\\https://example.com\\e]8;;\\e\\\\\\n'")
        guard let deceptive = locate("https://example.com") else { throw CheckFailure("the OSC 8 link did not print") }
        let confirmedBefore = confirmedURLs.count
        let openedURLsBefore = openedURLs.count
        await clickGap()
        try await hover(line: deceptive.line, column: deceptive.column + 2)
        input.key(Keysym.controlL, down: true)
        try await until("the OSC 8 link to light up") { [self] in pane.hoveredLink != nil }
        input.click(1)
        input.key(Keysym.controlL, down: false)
        try await until("the confirmation closure") { [self] in confirmedURLs.count > confirmedBefore }
        expect(
            confirmedURLs.last?.absoluteString == "ssh://evil.example/x" && openedURLs.count == openedURLsBefore,
            "Ctrl-clicking text that reads https://example.com asks about its real target, "
                + "\(confirmedURLs.last?.absoluteString ?? "nil"), and opens nothing"
        )
        attachment.openLink = { [weak self] link in self?.openedLinks.append(link) }
    }

    func otherButtons() async throws {
        let url = "https://example.com/pointer-check"
        try await runClean("printf 'see \(url) here\\n'")
        guard let at = locate(url) else { throw CheckFailure("the URL did not print") }
        let pastes = primaryPastes
        await clickGap()
        move(line: at.line + 3, column: 5)
        input.click(2)
        try await until("the PRIMARY paste closure") { [self] in primaryPastes > pastes }
        expect(true, "a middle click asks for PRIMARY to be pasted")

        let menusBefore = menus.count
        await clickGap()
        let menuPoint = point(line: at.line + 3, column: 8)
        move(to: menuPoint)
        input.click(3)
        try await until("the context menu closure") { [self] in menus.count > menusBefore }
        let shown = menus.last
        expect(
            shown.map { abs($0.point.x - menuPoint.x) <= 1 && abs($0.point.y - menuPoint.y) <= 1 && $0.link == nil }
                == true,
            "a right click asks for the menu at the pointer, with no link: \(String(describing: shown?.point))"
        )
        await clickGap()
        try await hover(line: at.line, column: at.column + 4)
        input.key(Keysym.controlL, down: true)
        try await until("the link to light up") { [self] in pane.hoveredLink != nil }
        input.click(3)
        input.key(Keysym.controlL, down: false)
        try await until("the context menu with a link") { [self] in menus.count > menusBefore + 1 }
        expect(menus.last?.link?.value == url, "Ctrl+right click passes the link to the menu")
        try await until("the hover to clear") { [self] in pane.hoveredLink == nil }
    }

    func pointerShape() async throws {
        run("printf '\\e]22;crosshair\\a'")
        try await until("the crosshair") { [self] in cursorName(of: pane.drawingArea) == "crosshair" }
        expect(true, "OSC 22 crosshair sets the pane's pointer")

        let url = "https://example.com/pointer-check"
        try await runClean("printf 'see \(url) here\\n'")
        guard let at = locate(url) else { throw CheckFailure("the URL did not print") }
        try await hover(line: at.line, column: at.column + 4)
        input.key(Keysym.controlL, down: true)
        try await until("the hand") { [self] in cursorName(of: pane.drawingArea) == "pointer" }
        input.key(Keysym.controlL, down: false)
        try await until("the crosshair again") { [self] in cursorName(of: pane.drawingArea) == "crosshair" }
        expect(true, "a hovered link takes the hand, and leaving it restores the program's shape")

        run("printf '\\e]22;no-such-shape\\a'")
        try await untilPrompt()
        try await nextFrame()
        expect(cursorName(of: pane.drawingArea) == "crosshair", "an unknown shape name leaves the pointer alone")
        run("printf '\\e]22;text\\a'")
        try await until("the text pointer") { [self] in cursorName(of: pane.drawingArea) == "text" }
        expect(true, "OSC 22 text puts the beam back")
    }

    /// XTest's pointer has no scroll valuators, so the nested server can only
    /// produce wheel detents: these events are fed to the attachment directly,
    /// past GTK, to show the sub-row offset and the glide reach the frame.
    func smoothScrolling() async throws {
        try await runClean("seq 1 300")
        move(to: CGPoint(x: geometry.viewSize.width / 2, y: geometry.viewSize.height / 2))
        let cellHeight = geometry.metrics.cellHeight
        let points = attachment.configuration.pointsPerSmoothUnit

        attachment.handle(.scrolled(.smooth(units: -0.6), modifiers: []))
        try await until("a sub-row scroll") { [self] in session.displayOffset == 1 }
        let expected = ((cellHeight - 0.6 * points) * CGFloat(scale)).rounded() / CGFloat(scale)
        expect(
            attachment.controller.subrowOffset == expected,
            "0.6 units back is one row up and \(expected) pt drawn below it: \(attachment.controller.subrowOffset)"
        )
        let shifted = await capture()
        expect(
            shifted.translation == -expected,
            "the frame draws the grid shifted by the sub-row offset: translation \(shifted.translation)"
        )
        attachment.handle(.scrolled(.smooth(units: 0.6), modifiers: []))
        try await until("back to the bottom") { [self] in session.displayOffset == 0 }
        let settled = await capture()
        expect(settled.translation == 0 && attachment.controller.subrowOffset == 0, "and back to row-aligned")

        let ticksBefore = actionLog.count { $0 == .stopTicks }
        let clock = gtk_widget_get_frame_clock(pane.drawingArea)
        let now = clock.map { Double(gdk_frame_clock_get_frame_time($0)) / 1_000_000 } ?? 0
        attachment.handle(.decelerate(velocity: -30, time: now))
        expect(actionLog.last == .startTicks, "a release velocity starts frame ticks")
        try await until("the glide to finish", timeout: 10) { [self] in
            actionLog.count { $0 == .stopTicks } > ticksBefore
        }
        expect(
            session.displayOffset > 0,
            "the glide ran on the frame clock and stopped by itself, \(session.displayOffset) rows back"
        )
        pane.scrollToBottom()
        try await nextFrame()

        // Typing returns the view to the live bottom, and must end a glide
        // that would otherwise go on pulling it back into history. A fast
        // flick glides for well over a second.
        let restarted = clock.map { Double(gdk_frame_clock_get_frame_time($0)) / 1_000_000 } ?? 0
        attachment.handle(.decelerate(velocity: -1000, time: restarted))
        try await until("the second glide to move the view") { [self] in session.displayOffset > 0 }
        let stopsBefore = actionLog.count { $0 == .stopTicks }
        expect(stopsBefore == ticksBefore + 1, "the second glide is still running when a key is typed")
        pane.commitText("x")
        expect(actionLog.count { $0 == .stopTicks } == stopsBefore + 1, "typing during a glide stops its ticks")
        try await nextFrame()
        try await nextFrame()
        expect(session.displayOffset == 0, "and the view stays at the live bottom (\(session.displayOffset) rows back)")
        pane.commitText("\u{7f}")
        try await nextFrame()

        // A program that takes the alternate screen while a flick is still
        // gliding — no key typed, so nothing jumps the viewport for it —
        // must not be sent the rest of the flick as arrow keys. The reader
        // waits for a flag file, so the switch lands mid-glide.
        let flag = (workDirectory as NSString).appendingPathComponent("glide-go")
        unlink(flag)
        // Alternate scroll is Alacritty's default, so the reader only asks
        // for the screen; its Ctrl-C trap then turns off only that.
        run("while [ ! -e glide-go ]; do sleep 0.02; done; bash reader.sh 1049")
        try await until("the waiting command to start") { [self] in
            session.foregroundPID != nil && session.foregroundPID != session.childPID
        }
        try await nextFrame()
        await pause(milliseconds: 100)
        let stopsBeforeSwitch = actionLog.count { $0 == .stopTicks }
        let flickedAt = Date()
        // About two seconds of glide at the default friction.
        let flicked = clock.map { Double(gdk_frame_clock_get_frame_time($0)) / 1_000_000 } ?? 0
        attachment.handle(.decelerate(velocity: -5000, time: flicked))
        try await until("the third glide to move the view") { [self] in session.displayOffset > 0 }
        let logBeforeSwitch = actionLog.count
        try "".write(toFile: flag, atomically: true, encoding: .utf8)
        try await until("the program to take the alternate screen") { [self] in
            PointerTerminalMode(rawValue: session.mode).contains(.alternateScreen)
                && lines.contains { $0.hasPrefix("RX<") }
        }
        let switchedAfter = Date().timeIntervalSince(flickedAt)
        expect(
            switchedAfter < 1.2,
            "the glide was still running when the program switched screens (\(switchedAfter) s in)"
        )
        expect(
            PointerTerminalMode(rawValue: session.mode).contains(.alternateScroll),
            "with alternate scroll on, so a glide that ran on would send arrow keys"
        )
        await pause(milliseconds: 400)
        let afterSwitch = actionLog.dropFirst(logBeforeSwitch)
        expect(
            actionLog.count { $0 == .stopTicks } == stopsBeforeSwitch + 1,
            "the switch stopped the glide's ticks"
        )
        expect(
            received().isEmpty && !afterSwitch.contains { action in
                switch action {
                case .sendCursorKeys, .writeControl: true
                default: false
                }
            },
            "a glide in progress when a program takes the alternate screen sends it nothing: "
                + String.visible(Array(received().prefix(24)))
        )
        promptMark = prompts
        pane.commitText("\u{03}")
        // The primary screen comes back where the glide left it: Ctrl-C
        // went to the alternate screen, and only that one jumped to the
        // bottom.
        try await until("the program to give the screen back") { [self] in
            !PointerTerminalMode(rawValue: session.mode).contains(.alternateScreen)
        }
        pane.scrollToBottom()
        try await untilPrompt()
        unlink(flag)
    }
}
