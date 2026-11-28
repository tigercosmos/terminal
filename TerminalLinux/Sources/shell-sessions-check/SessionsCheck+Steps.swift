//
//  SessionsCheck+Steps.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellSessions
import SurfacePointer
import TerminalCore
import TerminalPane
import WorkspaceModel

extension SessionsCheck {
    func run() async {
        var context = Context()
        guard await step("startup", { try await startup(&context) }) else { return }
        await step("events reach the model") { try await modelEvents(context) }
        await step("text in and out") { try await textRoundTrip(context) }
        await step("find") { try await find(context) }
        await step("clipboard and links") { try await clipboardAndLinks(context) }
        await step("the pointer's joins and a link's prompt") { try await joins(context) }
        await step("a terminal never shown") { try await neverShown(&context) }
        await step("moving a running terminal") { try await reparenting(context) }
        await step("focus") { try await focus(context) }
        await step("a shell that could not start") { try await failedStart(context) }
        await step("notifications reveal their session") { try await reveal(context) }
        await step("appearance") { try await appearance(context) }
        await step("a shell exiting closes its pane") { try await shellExit(context) }
        await step("close ends the process") { try await closeEndsProcess(context) }
        await step("closing a pane spares another's job") { try await closingSparesAnotherPane() }
    }

    struct Context {
        var project: Project!
        var main: TerminalSession!
        var surface: TerminalSurface!
        var box: UnsafeMutablePointer<GtkWidget>!
        var split: TerminalSession?
    }

    // MARK: - Steps

    private func startup(_ context: inout Context) async throws {
        context.box = makeWindow("main")
        let project = workspace.newProject(directory: work)
        context.project = project
        guard let session = project.sessions.first else { throw CheckFailure("the new project has no session") }
        context.main = session
        let surface = try recordedSurface(of: session)
        context.surface = surface
        expect(surface.childPID == nil, "a terminal not yet laid out has no process")
        place(surface, in: context.box)
        try await waitForPrompt(surface, "the main terminal")
        expect(surface.childPID != nil, "the shell started on its first layout")
        expect(session.find != nil, "the session adopted the surface and created its find state")
        try await until("the find bar to bind") { surface.findBar.find === session.find }
        expect(true, "the find bar draws the session's find state")
    }

    private func modelEvents(_ context: Context) async throws {
        let session = context.main!, surface = context.surface!

        surface.sendText("printf '\\e]0;%s\\a' sessions-check-title\n")
        try await until("the title") { session.title == "sessions-check-title" }
        expect(true, "OSC 2 reaches the session's title")

        surface.sendText("cd \(work)/sub && printf '\\e]7;file://localhost%s\\a' \"$PWD\"\n")
        try await until("the working directory") { session.workingDirectory == "\(work)/sub" }
        expect(true, "OSC 7 reaches the session's working directory")

        surface.sendText("printf '\\e]133;A\\a'\n")
        try await until("the prompt mark") { session.commandLifecycle.phase == .prompt }
        surface.sendText("printf '\\e]133;D;3\\a'\n")
        try await until("the finished mark") { session.commandLifecycle.lastExitCode == 3 }
        expect(true, "OSC 133 marks reach the session's command lifecycle")

        let notificationsBefore = recorder.notifications.count
        surface.sendText("printf '\\a'\n")
        try await until("the bell") { recorder.bells > 0 }
        expect(events(of: surface).contains(.bell), "the bell is reported as an event")
        try await until("the bell's notification") { recorder.notifications.count > notificationsBefore }
        let bell = recorder.notifications.last!
        expect(bell.sessionID == session.id && bell.body == "Terminal bell" && bell.title == "Terminal",
               "a bell in an unfocused pane posts \"Terminal bell\" for its session")

        surface.sendText("printf '\\e]9;%s\\a' 'build finished'\n")
        try await until("the OSC 9 notification") { recorder.notifications.last?.body == "build finished" }
        expectEqual(recorder.notifications.last?.sessionID, session.id, "OSC 9 posts a notification for its session")
        expectEqual(recorder.notifications.last?.id, "session-\(session.id.uuidString)",
                    "a session's notifications replace one another")
    }

    private func textRoundTrip(_ context: Context) async throws {
        let surface = context.surface!, session = context.main!
        try await run("echo id=$TERMINAL_SESSION_ID", in: surface, expecting: "id=\(session.id.uuidString)")
        expect(true, "the shell runs the session's launch plan, named by its session ID")
        expectEqual(session.shellPID, surface.childPID, "the session knows its shell's PID")
        try await run("echo round-trip-$((6*7))", in: surface, expecting: "round-trip-42")
        expect(true, "sendText runs a line and readVisibleText reads its output")
        let bounded = surface.readVisibleText(maxLines: 2, maxColumns: 4) ?? ""
        expect(bounded.split(separator: "\n").count <= 2 && bounded.split(separator: "\n").allSatisfy { $0.count <= 4 },
               "readVisibleText keeps to its bounds")

        surface.sendPaste("echo pasted-$((1+1))")
        try await until("the paste on the command line") { visibleLines(surface).last?.hasSuffix("pasted-$((1+1))") == true }
        try await run("", in: surface, expecting: "pasted-2")
        expect(true, "sendPaste delivers text that Return then runs")

        expect(surface.exportScrollback(maxLines: 1000)?.contains("round-trip-42") == true,
               "exportScrollback holds what the terminal printed")
        // Cut at newline bytes: the dump ends rows with CR LF, one Swift
        // `Character`, so counting `Character` "\n" would find none and pass
        // a dump that was never cut.
        let capped = Array((surface.exportScrollback(maxLines: 3) ?? "").utf8)
            .split(separator: 0x0A, omittingEmptySubsequences: false)
            .map {
                // As each row reads: the palette's colours left out.
                String(decoding: $0, as: UTF8.self)
                    .replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            }
        expect(capped.count == 3 && capped[1].hasPrefix("pasted-2") && capped[2].hasPrefix("$"),
               "exportScrollback keeps to its line cap: the last three rows, not the blank ones below them (\(capped))")
        // What `pane.read` reads: the dump's newest lines, cut at newline
        // bytes by the bridge — the end of the whole dump, byte for byte.
        let whole = surface.pane.session?.bufferText(scrollbackOnly: false) ?? []
        let pieces = whole.split(separator: 0x0A, omittingEmptySubsequences: false)
        let recent = surface.exportRecentLines(5).map { Array($0.utf8) }
        expect(recent == Array(pieces.suffix(5).joined(separator: [0x0A])) && pieces.count > 5,
               "exportRecentLines is the export's last lines (\(recent?.count ?? -1) of \(whole.count) bytes)")

        Command.named(.clearTerminal)!.run(in: workspace)
        try await until("the screen to clear") { visibleLines(surface).filter { !$0.isEmpty } == ["$"] }
        expect(true, "Clear Terminal clears the focused terminal and redraws the prompt")
    }

    private func find(_ context: Context) async throws {
        let session = context.main!, surface = context.surface!
        let bar = surface.findBar
        try await run("for i in 1 2 3; do echo nee''dle-$i; done", in: surface, expecting: "needle-3")

        Command.named(.find)!.run(in: workspace)
        guard let find = session.find else { throw CheckFailure("no find state") }
        try await until("the find bar to show") { gtk_widget_get_visible(bar.widget) != 0 }
        expect(find.isPresented, "Find opens the focused terminal's find bar")

        gtk_editable_set_text(terminal_gtk_editable(bar.entry), "needle")
        try await until("three matches, the first revealed") { find.total == 3 && find.selected != nil }
        try await until("the tally") { label(bar.countLabel).hasSuffix("/3") }
        expectEqual(find.query, "needle", "typing in the field searches")
        expectEqual(surface.selectionText(), "needle", "the revealed match is selected in the grid")
        let first = find.selected!
        expectEqual(label(bar.countLabel), "\(first + 1)/3", "the tally shows the match and the count")

        expect(Widgets.activateAction(bar.entry, "\(TerminalFindBar.actionPrefix).\(CommandID.findBarNext.rawValue)"),
               "the field has the Find Next action")
        try await until("the next match") { find.selected != first }
        let second = find.selected!
        try await until("the tally to follow") { label(bar.countLabel) == "\(second + 1)/3" }
        Widgets.activateAction(bar.entry, "\(TerminalFindBar.actionPrefix).\(CommandID.findBarPrevious.rawValue)")
        try await until("the previous match") { find.selected == first }
        expect(true, "Find Next and Find Previous step through the matches")

        // A click leaves the keyboard with the field, and a button reached
        // with Tab still has the bar's keys.
        expect([bar.previousButton, bar.nextButton, bar.closeButton].allSatisfy { gtk_widget_get_focus_on_click($0) == 0 },
               "the bar's buttons take no focus when clicked")
        expect(Widgets.activateAction(bar.nextButton, "\(TerminalFindBar.actionPrefix).\(CommandID.findBarNext.rawValue)"),
               "a button of the bar has its keys too")
        try await until("the next match again") { find.selected == second }
        Widgets.activateAction(bar.entry, "\(TerminalFindBar.actionPrefix).\(CommandID.findBarPrevious.rawValue)")
        try await until("the previous match again") { find.selected == first }

        gtk_editable_set_text(terminal_gtk_editable(bar.entry), "zzqq-nothing")
        try await until("no matches") { find.total == 0 }
        try await until("the empty tally") { label(bar.countLabel) == "0/0" }
        expect(gtk_widget_has_css_class(bar.countLabel, "error") != 0, "an empty tally is shown as an error")
        expect(gtk_widget_get_sensitive(bar.nextButton) == 0, "next and previous are off without matches")

        Widgets.activateAction(bar.entry, "\(TerminalFindBar.actionPrefix).\(CommandID.findBarClose.rawValue)")
        try await until("the bar to close") { !find.isPresented && gtk_widget_get_visible(bar.widget) == 0 }
        expect(true, "Close find bar hides it")

        // Seeded from the selection: Ctrl+Shift+F with text selected.
        guard let row = line(showing: "needle-2", in: surface), let terminal = surface.pane.session else {
            throw CheckFailure("needle-2 is not on screen")
        }
        terminal.startSelection(line: row, column: 0, kind: .simple, rightHalf: false)
        terminal.updateSelection(line: row, column: 5, rightHalf: true)
        Command.named(.find)!.run(in: workspace)
        try await until("a find for the selection") { find.isPresented && find.query == "needle" && find.total == 3 }
        try await until("the field to show it") { fieldText(bar.entry) == "needle" }
        expect(true, "Find with a selection searches for it")
        Command.named(.findBarClose)!.run(in: workspace)
        try await until("the bar to close") { gtk_widget_get_visible(bar.widget) == 0 }
    }

    private func clipboardAndLinks(_ context: Context) async throws {
        let session = context.main!, surface = context.surface!, project = context.project!
        guard let row = line(showing: "needle-1", in: surface), let terminal = surface.pane.session else {
            throw CheckFailure("needle-1 is not on screen")
        }
        terminal.startSelection(line: row, column: 0, kind: .simple, rightHalf: false)
        terminal.updateSelection(line: row, column: 7, rightHalf: true)
        Command.named(.copy)!.run(in: workspace)
        expectEqual(localClipboardText(surface), "needle-1", "Copy puts the selection on this display's CLIPBOARD")

        if let clipboard = gtk_widget_get_clipboard(surface.pane.drawingArea) {
            gdk_clipboard_set_text(clipboard, "echo from-clip-$((2+3))")
        }
        Command.named(.paste)!.run(in: workspace)
        try await until("the paste") { visibleLines(surface).last?.hasSuffix("from-clip-$((2+3))") == true }
        try await run("", in: surface, expecting: "from-clip-5")
        expect(true, "Paste writes CLIPBOARD to the terminal")

        func link(_ value: String) -> PointerLink {
            PointerLink(value: value, startLine: 0, startColumn: 0, endLine: 0, endColumn: value.count - 1)
        }
        surface.pointer.followLink(link("https://example.com/sessions"))
        expectEqual(recorder.openedURLs.map(\.absoluteString), ["https://example.com/sessions"],
                    "an https link opens without asking, through the effects")
        surface.pointer.followLink(link("ssh://example.com"))
        expectEqual(recorder.confirmedURLs.map(\.absoluteString), ["ssh://example.com"], "an ssh link is confirmed first")
        recorder.pendingConfirmation?()
        expectEqual(recorder.openedURLs.last?.absoluteString, "ssh://example.com", "agreeing opens it the same way")
        FileManager.default.createFile(atPath: "\(work)/sub/notes.txt", contents: Data())
        surface.pointer.followLink(link("notes.txt"))
        expectEqual(recorder.revealedFiles.map(\.path), ["\(work)/sub/notes.txt"],
                    "a relative path resolves against the reported directory and is revealed, not opened")

        let tab = project.selectedTab!
        surface.clipboard.onSplit?(.right)
        try await until("the split") { tab.allContents.count == 2 }
        expectEqual(events(of: surface).filter { if case .requestedSplit(.right) = $0 { true } else { false } }.count, 1,
                    "the context menu's Split Right is reported as a split request")
        _ = session
    }

    /// How the surface joins its pane's pointer handling to its clipboard —
    /// the selection a gesture ends is offered as PRIMARY, a middle click
    /// pastes it, a right click raises the menu — and a link outside the
    /// browser asked about with the app's own prompt, showing where it
    /// really leads. The requests are made as the pointer handling makes
    /// them; real events reaching it are `pane-pointer-check`'s to show.
    private func joins(_ context: Context) async throws {
        let surface = context.surface!
        guard let window = surface.window else { throw CheckFailure("the main terminal is in no window") }
        let area = surface.pane.drawingArea
        try await run("echo WIRED-selection", in: surface, expecting: "WIRED-selection")
        try await waitForPrompt(surface, "the main terminal")

        surface.clipboard.selectAll()
        surface.pointer.publishPrimarySelection("")
        expect(NestedDisplay.ownedText(gtk_widget_get_primary_clipboard(area))?.contains("WIRED-selection") == true,
               "a finished selection is offered as PRIMARY")
        surface.pane.session?.clearSelection()

        // Bash brackets the paste, so the text waits on the prompt until Return.
        gdk_clipboard_set_text(gtk_widget_get_primary_clipboard(area), "echo WIRED-$((20+3))")
        surface.pointer.pastePrimarySelection()
        try await until("the pasted text on the prompt") { visibleLines(surface).contains("$ echo WIRED-$((20+3))") }
        try await run("", in: surface, expecting: "WIRED-23")
        expect(true, "a middle click pastes PRIMARY into the shell")

        surface.pointer.showContextMenu(CGPoint(x: 40, y: 30), nil)
        let popover = surface.clipboard.contextMenuPopover
        expect(popover.map { gtk_widget_get_visible($0) != 0 } == true, "a right click shows the context menu")
        if let popover { gtk_popover_popdown(terminal_gtk_popover(popover)) }

        recorder.asksTheUser = true
        defer { recorder.asksTheUser = false }
        let opened = recorder.openedURLs.count
        let link = PointerLink(value: "ssh://example.invalid/", startLine: 0, startColumn: 0, endLine: 0, endColumn: 0)
        surface.pointer.followLink(link)
        guard let dialog = NestedDisplay.dialog(over: window) else {
            throw CheckFailure("no prompt for a link outside the browser")
        }
        expect(NestedDisplay.labels(in: dialog).contains("ssh://example.invalid/"),
               "a link outside the browser is asked about, showing its real destination")
        gtk_dialog_response(terminal_gtk_dialog(dialog), GTK_RESPONSE_CANCEL.rawValue)
        expect(NestedDisplay.dialog(over: window) == nil && recorder.openedURLs.count == opened,
               "refusing the prompt closes it and opens nothing")
        surface.pointer.followLink(link)
        guard let second = NestedDisplay.dialog(over: window) else { throw CheckFailure("no second prompt") }
        gtk_dialog_response(terminal_gtk_dialog(second), GTK_RESPONSE_ACCEPT.rawValue)
        expect(NestedDisplay.dialog(over: window) == nil
            && recorder.openedURLs.last?.absoluteString == "ssh://example.invalid/" && recorder.openedURLs.count == opened + 1,
               "accepting the prompt closes it and opens that URL")
    }

    private func neverShown(_ context: inout Context) async throws {
        let project = context.project!
        guard let split = project.selectedTab?.sessions.first(where: { $0.id != context.main.id }) else {
            throw CheckFailure("the split made no session")
        }
        context.split = split
        let surface = try recordedSurface(of: split)
        await pause(milliseconds: 600)
        expect(surface.childPID == nil && surface.pane.session == nil,
               "a terminal never laid out has not started, and nothing went wrong")
        place(surface, in: context.box)
        try await waitForPrompt(surface, "the split")
        expect(true, "it starts when first shown")

        // The seam for terminals that must start while hidden.
        factory.startUnshown = { [weak self] pane in self?.unshownStarts.append(ObjectIdentifier(pane)) }
        let hidden = project.newSession()
        let hiddenSurface = try recordedSurface(of: hidden)
        try await until("the hidden terminal to be offered a start") {
            unshownStarts.contains(ObjectIdentifier(hiddenSurface.pane))
        }
        expect(!unshownStarts.contains(ObjectIdentifier(surface.pane)), "a shown terminal is never started unshown")
        expect(true, "a terminal not on screen is handed to startUnshown")
        factory.startUnshown = nil
        project.closeContent(.session(hidden))
        expect(hiddenSurface.isClosed, "closing a terminal that never started closes its surface")
        try await until("the tab to go") { !project.sessions.contains { $0 === hidden } }
    }

    private func reparenting(_ context: Context) async throws {
        let surface = context.surface!
        let pid = surface.childPID

        // Out of the tree for a while, then back in another container of the
        // same window.
        gtk_box_remove(terminal_gtk_box(context.box), surface.widget)
        await pause(milliseconds: 300)
        let sameWindow = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_box_append(terminal_gtk_box(context.box), sameWindow)
        place(surface, in: sameWindow)
        try await run("echo same-window-$((2*4))", in: surface, expecting: "same-window-8")
        expect(true, "a terminal unparented and placed elsewhere in its window keeps answering")

        let other = makeWindow("second")
        place(surface, in: other)
        try await until("the terminal realized in the second window") {
            gtk_widget_get_realized(surface.pane.drawingArea) != 0 && surface.window == windows.last
        }
        try await run("echo in-window-b-$((3*3))", in: surface, expecting: "in-window-b-9")
        expectEqual(surface.childPID, pid, "the same shell answers from a second window")

        place(surface, in: sameWindow)
        try await until("the terminal back in the first window") { surface.window == windows.first }
        try await run("echo back-in-a-$((4*4))", in: surface, expecting: "back-in-a-16")
        expectEqual(surface.childPID, pid, "and again back in the first")

        // The second window goes; the terminal, no longer in it, must not.
        let second = windows.removeLast()
        gtk_window_destroy(second)
        await pause(milliseconds: 200)
        try await run("echo survives-$((5*5))", in: surface, expecting: "survives-25")
        expect(!surface.pane.isClosed, "destroying a window the terminal has left does not end it")

        // Taken out of a window and kept out, with that window destroyed in
        // the same turn: the pane must have stopped watching it the moment
        // it left, not a turn later.
        let thirdBox = makeWindow("third")
        place(surface, in: thirdBox)
        try await until("the terminal realized in the third window") {
            gtk_widget_get_realized(surface.pane.drawingArea) != 0 && surface.window == windows.last
        }
        let third = windows.removeLast()
        gtk_box_remove(terminal_gtk_box(thirdBox), surface.widget)
        gtk_window_destroy(third)
        await pause(milliseconds: 300)
        let exits = events(of: surface).filter { if case .exited = $0 { true } else { false } }
        expect(!surface.pane.isClosed && exits.isEmpty,
               "a terminal taken out of a window destroyed in the same turn is not ended")
        place(surface, in: sameWindow)
        try await run("echo detached-$((6*6))", in: surface, expecting: "detached-36")
        expectEqual(surface.childPID, pid, "and its shell answers once it is placed again")
    }

    private func focus(_ context: Context) async throws {
        let main = context.surface!, project = context.project!
        guard let split = context.split, let splitSurface = split.surface as? TerminalSurface else {
            throw CheckFailure("no split surface")
        }
        splitSurface.focus()
        try await until("focus to reach the split") { events(of: splitSurface).contains(.focusChanged(true)) }
        try await until("the model to follow") {
            if case .session(let focused)? = project.focusedContent { return focused === split }
            return false
        }
        expect(true, "focus entering a terminal makes it the focused pane of its tab")
        main.focus()
        try await until("focus to come back") {
            if case .session(let focused)? = project.focusedContent { return focused === context.main }
            return false
        }
        expect(events(of: splitSurface).contains(.focusChanged(false)), "focus leaving is reported")
        expect(!main.hasFocus, "hasFocus needs the window to be active as well")
    }

    private func failedStart(_ context: Context) async throws {
        let project = context.project!
        let session = project.newSession()
        let surface = try recordedSurface(of: session)
        struct LaunchFailure: Error, CustomStringConvertible {
            var description: String { "/no/such/shell: No such file or directory" }
        }
        surface.terminalPane(surface.pane, didFailToStart: LaunchFailure())
        expectEqual(session.launchFailure, "/no/such/shell: No such file or directory",
                    "the failure reaches the session")
        expect(surface.statusPage.map { gtk_widget_get_parent($0) == surface.widget } == true,
               "a status page takes the pane's place")
        project.closeContent(.session(session))
        try await until("its tab to close") { !project.sessions.contains { $0 === session } }
    }

    private func reveal(_ context: Context) async throws {
        let project = context.project!, session = context.main!, surface = context.surface!
        let other = project.newSession()
        _ = try recordedSurface(of: other)
        expect(project.selectedTab?.sessions.contains { $0 === session } == false, "another tab is selected")

        let before = recorder.notifications.count
        surface.sendText("printf '\\a'\n")
        try await until("the bell's notification") { recorder.notifications.count > before }
        guard let notification = recorder.notifications.last else { return }
        expectEqual(notification.sessionID, session.id, "the notification names the session that rang")

        let action = g_action_map_lookup_action(
            terminal_g_action_map(UnsafeMutableRawPointer(application)), SessionAlerts.revealActionName
        )
        expect(action != nil, "app.reveal-session is installed")
        if let action { g_action_activate(action, g_variant_new_string(notification.sessionID.uuidString)) }
        expect(project.selectedTab?.sessions.contains { $0 === session } == true,
               "activating it selects the session's tab")
        if case .session(let focused)? = project.focusedContent {
            expect(focused === session, "and focuses its pane")
        } else {
            fail("no session is focused after the reveal")
        }
        expect(!alerts.reveal(sessionID: UUID()), "a session that is gone reveals nothing")
        project.closeContent(.session(other))
        try await until("the other tab to close") { !project.sessions.contains { $0 === other } }
    }

    private func appearance(_ context: Context) async throws {
        let surface = context.surface!
        let original = factory.appearance
        var swapped = original
        swapped.darkPalette = TerminalPalette.light
        swapped.lightPalette = TerminalPalette.dark
        swapped.pasteProtection = true
        factory.appearance = swapped
        let expected = factory.isDark ? TerminalPalette.light : TerminalPalette.dark
        expectEqual(surface.pane.palette.background, expected.background, "a new palette reaches every live terminal")
        expect(surface.clipboard.pasteProtection, "so does paste protection")
        factory.appearance = original
        expect(!surface.clipboard.pasteProtection, "and back")
        try await run("echo after-appearance", in: surface, expecting: "after-appearance")
    }

    private func shellExit(_ context: Context) async throws {
        let project = context.project!
        let session = project.newSession()
        let surface = try recordedSurface(of: session)
        place(surface, in: context.box)
        try await waitForPrompt(surface, "the exiting terminal")
        surface.sendText("exit\n")
        try await until("the pane to close") { !project.sessions.contains { $0 === session } }
        expect(session.hasExited, "the session knows its shell exited")
        expectEqual(events(of: surface).filter { if case .exited = $0 { true } else { false } },
                    [.exited(processAlive: false)], "the exit is reported once as an event")
        expect(surface.isClosed, "the surface let go of its pane")
        gtk_box_remove(terminal_gtk_box(context.box), surface.widget)
    }

    private func closeEndsProcess(_ context: Context) async throws {
        let project = context.project!, session = context.main!, surface = context.surface!
        guard let pid = surface.childPID else { throw CheckFailure("the main terminal has no process") }
        project.closeContent(.session(session))
        expect(surface.isClosed, "closing the pane closes its surface")
        try await until("the shell to be gone", timeout: 3) { kill(pid, 0) != 0 && errno == ESRCH }
        expect(true, "close() ends the shell")

        let count = events(of: surface).count
        surface.terminalPane(surface.pane, didChangeTitle: "too late")
        expectEqual(events(of: surface).count, count, "a closed surface reports nothing")
        surface.close()
        expect(surface.isClosed, "close() again is harmless")

        if let split = context.split, let splitSurface = split.surface as? TerminalSurface,
           let splitPID = splitSurface.childPID {
            project.closeContent(.session(split))
            try await until("the split's shell to be gone", timeout: 3) { kill(splitPID, 0) != 0 && errno == ESRCH }
            expect(true, "and the split's")
        }
    }

    /// A pane whose shell has exited, closed before the exit has reached
    /// the main queue: the bridge has closed its PTY by then, and a pane
    /// opened meanwhile very likely took the master's descriptor number.
    /// Teardown asked that number for the foreground group, got the new
    /// pane's, and hung it up and killed it. Each round blocks the main
    /// thread while the first shell exits, so its exit is still queued.
    private func closingSparesAnotherPane() async throws {
        func isRunning(_ pid: Int32) -> Bool {
            guard let state = LinuxProcessTable().status(of: pid)?.state else { return false }
            return state != "Z" && state != "X"
        }
        var spared = 0
        let rounds = 10
        for _ in 0..<rounds {
            let exiting = TerminalPane(launch: TerminalPaneLaunch(workingDirectory: work, command: ["/bin/sh", "-c", "exit 0"]))
            exiting.startShell()
            usleep(300_000)
            let survivor = TerminalPane(launch: TerminalPaneLaunch(workingDirectory: work, command: ["/bin/sleep", "600"]))
            survivor.startShell()
            guard let job = survivor.session?.childPID else { throw CheckFailure("the second pane has no process") }
            // Still without a turn of the main loop, which would deliver the
            // first exit: time for the job to take its terminal.
            usleep(300_000)
            exiting.close()
            try await until("the second pane's job to have started") {
                (try? String(contentsOfFile: "/proc/\(job)/comm", encoding: .utf8)) == "sleep\n" || !isRunning(job)
            }
            // Past the grace period, when a job that ignored the hangup is
            // killed.
            await pause(milliseconds: 400)
            if isRunning(job) { spared += 1 }
            survivor.close()
        }
        expectEqual(spared, rounds, "closing a pane whose exit is still on its way leaves another pane's job running")
    }

    // MARK: - Reading widgets

    private func label(_ widget: UnsafeMutablePointer<GtkWidget>) -> String {
        gtk_label_get_text(terminal_gtk_label(widget)).map { String(cString: $0) } ?? ""
    }

    private func fieldText(_ widget: UnsafeMutablePointer<GtkWidget>) -> String {
        gtk_editable_get_text(terminal_gtk_editable(widget)).map { String(cString: $0) } ?? ""
    }
}
