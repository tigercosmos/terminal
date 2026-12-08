//
//  ClipboardCheck+Steps.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import PaneClipboardGtk
import SurfacePointer
import TerminalPane

extension ClipboardCheck {
    // MARK: - Startup

    func startup() async throws {
        print("[gtk] GTK \(gtk_get_major_version()).\(gtk_get_minor_version()).\(gtk_get_micro_version()) "
            + "on \(String(cString: gdk_display_get_name(gdk_display_get_default()!)))")
        main = try await openPane("main")
        expect(main.pane.shortcuts.contains { $0.trigger == .key(.insert, .shift) }, "Shift+Insert is in the table")
        expect(main.pane.shortcuts.contains { $0.trigger == .key(.insert, .control) }, "Ctrl+Insert is in the table")
        try "plain".write(toFile: "\(work)/plain.txt", atomically: true, encoding: .utf8)
        try "quoted".write(toFile: "\(work)/it's a file.txt", atomically: true, encoding: .utf8)
    }

    /// The two paths every file test uses, and how the shell must see them.
    var filePaths: [String] { ["\(work)/plain.txt", "\(work)/it's a file.txt"] }
    var quotedFilePaths: String { "\(work)/plain.txt '\(work)/it'\\''s a file.txt'" }

    // MARK: - Copy

    func copy() async throws {
        type("printf 'alpha beta\\n'")
        let line = try await line(showing: "alpha beta")
        select(line: line, columns: 0...9)
        expectEqual(main.pane.selectionText(), "alpha beta", "the session selects \"alpha beta\"")

        press(GDK_KEY_c, alt)
        expect(gdk_clipboard_is_local(main.selectionClipboard) != 0, "Alt+C makes this process own CLIPBOARD")
        expectEqual(try await readFromOtherProcess(), "alpha beta", "another process reads exactly the selection")

        select(line: line, columns: 6...9)
        press(GDK_KEY_Insert, control)
        expectEqual(try await readFromOtherProcess(), "beta", "Ctrl+Insert copies too")

        // The Linux terminals' key, beside the Mac's.
        select(line: line, columns: 0...4)
        press(GDK_KEY_C, control | shift)
        expectEqual(try await readFromOtherProcess(), "alpha", "Ctrl+Shift+C copies too")
        select(line: line, columns: 6...9)
        press(GDK_KEY_Insert, control)
        expectEqual(try await readFromOtherProcess(), "beta", "and Ctrl+Insert after it")

        main.session?.clearSelection()
        press(GDK_KEY_c, alt)
        expectEqual(try await readFromOtherProcess(), "beta", "copying with nothing selected leaves CLIPBOARD alone")

        // The clipboard is the display's, not the window's.
        let closing = try await openPane("copied from, then closed")
        type("printf 'outlives its window\\n'", in: closing)
        let closingLine = try await self.line(showing: "outlives its window", in: closing)
        select(line: closingLine, columns: 0...18, in: closing)
        closing.clipboard.copy()
        closing.clipboard.detach()
        gtk_window_destroy(closing.window)
        expectEqual(
            try await readFromOtherProcess(), "outlives its window",
            "a copy stays on CLIPBOARD after its pane's window is destroyed"
        )
    }

    // MARK: - Paste

    func paste() async throws {
        let owner = try await own("clipboard", text: "hello world")
        var capture = try await startCapture(bracketed: false)
        press(GDK_KEY_v, alt)
        try await expectCapture(capture, equals: "hello world", "Alt+V pastes another process's text plain")

        capture = try await startCapture(bracketed: false)
        press(GDK_KEY_V, control | shift)
        try await expectCapture(capture, equals: "hello world", "Ctrl+Shift+V pastes it too")

        capture = try await startCapture(bracketed: true)
        main.clipboard.paste()
        try await expectCapture(
            capture, equals: "^[[200~hello world^[[201~", "the same paste is bracketed when the program asked"
        )
        await release(owner)
    }

    /// The shell starts on the pane's first allocation; a paste read before
    /// then waits for it rather than being dropped.
    func pasteBeforeShell() async throws {
        let owner = try await own("clipboard", text: "echo EARLY-$((40+2))")
        let early = try await openPane("early", presented: false)
        early.clipboard.paste()
        try await until("the early paste's read") { early.clipboard.pendingReadCount == 0 }
        expect(early.session == nil && early.clipboard.queuedPasteCount == 1,
               "a paste read before the shell exists is held (\(early.clipboard.queuedPasteCount) queued)")
        gtk_window_present(early.window)
        try await until("the prompt in early") { atPrompt(early) }
        try await until("the held paste to be written") { early.clipboard.queuedPasteCount == 0 }
        type("", in: early)
        _ = try await line(showing: "EARLY-42", in: early)
        expect(true, "and is written once the shell is there")
        gtk_window_destroy(early.window)
        await release(owner)
    }

    /// A shell that cannot be spawned never starts, so a paste held for it
    /// is dropped rather than waiting, with the close watch ticking, until
    /// the window goes.
    func pasteFailedShell() async throws {
        let owner = try await own("clipboard", text: "echo NEVER")
        let failing = try await openPane("failed to start", presented: false)
        failing.clipboard.paste()
        try await until("the held paste's read") { failing.clipboard.pendingReadCount == 0 }
        expectEqual(failing.clipboard.queuedPasteCount, 1, "a paste read before the shell starts is held")
        failToStart(failing)
        expect(failing.pane.hasFailedToStart && failing.session == nil, "the shell fails to start")
        try await until("the held paste to be dropped", timeout: 2) { failing.clipboard.queuedPasteCount == 0 }
        expect(true, "and the held paste is dropped")

        failing.clipboard.paste()
        try await until("a later paste to end", timeout: 2) {
            failing.clipboard.pendingReadCount == 0 && failing.clipboard.queuedPasteCount == 0
        }
        expect(true, "a later paste is dropped too")
        var text = stringValue("dropped")
        defer { g_value_unset(&text) }
        expect(try !emitDrop(&text, on: failing), "a drop is not taken")
        gtk_window_present(failing.window)
        await pause(milliseconds: 500)
        expect(failing.session == nil, "and the pane does not try again once it has a size")
        failing.clipboard.detach()
        gtk_window_destroy(failing.window)
        await release(owner)
    }

    /// Starts `pane`'s shell with no file descriptor to spare, so `openpty`
    /// fails: a spawn failure the check can bring about. The limit is back
    /// before anything else on the main loop runs.
    func failToStart(_ pane: CheckPane) {
        let resource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        var limit = rlimit()
        getrlimit(resource, &limit)
        var none = limit
        none.rlim_cur = 0
        setrlimit(resource, &none)
        pane.pane.startShell()
        setrlimit(resource, &limit)
    }

    // MARK: - Paste protection

    func pasteProtection() async throws {
        expect(!main.clipboard.pasteProtection, "paste protection is off by default, as on macOS")
        var owner = try await own("clipboard", text: "line1\nline2")
        let shownBefore = main.prompts.count
        var capture = try await startCapture(bracketed: true)
        main.clipboard.paste()
        try await expectCapture(
            capture, equals: "^[[200~line1^Mline2^[[201~", "with protection off a multi-line paste goes straight in"
        )
        expectEqual(main.prompts.count, shownBefore, "and nothing asked")

        main.clipboard.pasteProtection = true
        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        var prompt = try await nextPrompt(after: main.prompts.count)
        expect(prompt.kind == .unsafePaste, "with protection on the multi-line paste asks first")
        expectEqual(
            dialogContents(prompt),
            DialogContents(
                title: "Warning: Potentially Unsafe Paste",
                message: "Pasting this text to the terminal may be dangerous because it looks like one or more "
                    + "commands may execute.",
                approve: "Paste", refuse: "Cancel", preview: "line1\nline2", isModal: true, isTransientForPane: true,
                returnPresses: "Cancel"
            ),
            "the prompt says what macOS says, over the pane's window, and Return cancels: it can appear late"
        )
        await screenshot("unsafe-paste-prompt", of: prompt.dialog)
        let contentsBefore = contents(capture)
        expectEqual(contentsBefore, "", "nothing is written while the prompt is open")
        respond(prompt, approve: true)
        expect(prompt.dialog == nil && main.clipboard.presentedPrompt == nil, "Paste closes the dialog")
        try await expectCapture(capture, equals: "line1^Mline2", "Paste writes it, line feeds as returns")

        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        prompt = try await nextPrompt(after: main.prompts.count)
        respond(prompt, approve: false)
        try await until("the refused paste to leave the queue") { main.clipboard.queuedPasteCount == 0 }
        try await expectCapture(capture, equals: "", "Cancel writes nothing")

        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        prompt = try await nextPrompt(after: main.prompts.count)
        dismiss(prompt)
        try await until("the dismissed paste to leave the queue") { main.clipboard.queuedPasteCount == 0 }
        expect(prompt.dialog == nil, "closing the dialog takes it away")
        try await expectCapture(capture, equals: "", "closing the dialog writes nothing")
        await release(owner)

        owner = try await own("clipboard", text: "one line")
        let countBefore = main.prompts.count
        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        try await expectCapture(capture, equals: "one line", "with protection on a single line still goes straight in")
        expectEqual(main.prompts.count, countBefore, "and nothing asked")
        await release(owner)
        main.clipboard.pasteProtection = false
    }

    /// A paste carrying the end-of-paste marker, a bell and Ctrl-C, but no
    /// line break: the marker alone is enough to ask, and every control —
    /// the marker's ESC included — arrives as its Control Picture, bracketed
    /// or not, as VTE pastes them.
    func hostilePaste() async throws {
        let hostile = "safe\u{1b}[201~rm -rf x\u{07}\u{03}"
        let owner = try await own("clipboard", text: hostile)
        main.clipboard.pasteProtection = true

        var capture = try await startCapture(bracketed: true)
        main.clipboard.paste()
        var prompt = try await nextPrompt(after: main.prompts.count)
        expectEqual(
            dialogContents(prompt).preview, "safe\u{241b}[201~rm -rf x\u{2407}\u{2403}",
            "the preview shows ESC, BEL and ETX as pictures"
        )
        await screenshot("hostile-paste-prompt", of: prompt.dialog)
        respond(prompt, approve: true)
        try await expectCapture(
            capture, equals: "^[[200~safeM-bM-^PM-^[[201~rm -rf xM-bM-^PM-^GM-bM-^PM-^C^[[201~",
            "approved and bracketed, the marker's ESC arrives as a picture and the paste closes once"
        )

        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        prompt = try await nextPrompt(after: main.prompts.count)
        respond(prompt, approve: true)
        try await expectCapture(
            capture, equals: "safeM-bM-^PM-^[[201~rm -rf xM-bM-^PM-^GM-bM-^PM-^C",
            "approved and unbracketed, control characters arrive as pictures"
        )

        capture = try await startCapture(bracketed: true)
        main.clipboard.paste()
        prompt = try await nextPrompt(after: main.prompts.count)
        respond(prompt, approve: false)
        try await until("the refused paste to leave the queue") { main.clipboard.queuedPasteCount == 0 }
        try await expectCapture(capture, equals: "", "refused, nothing")

        main.clipboard.pasteProtection = false
        capture = try await startCapture(bracketed: true)
        main.clipboard.paste()
        try await expectCapture(
            capture, equals: "^[[200~safeM-bM-^PM-^[[201~rm -rf xM-bM-^PM-^GM-bM-^PM-^C^[[201~",
            "with protection off it is pasted without asking, controls still as pictures"
        )
        await release(owner)
    }

    /// Approving sends everything, so a preview cut short says how much it
    /// left out; and characters that draw as nothing or reorder the line are
    /// shown by code point, so the preview reads in the order it is sent.
    func previewLimits() async throws {
        main.clipboard.pasteProtection = true
        let limit = PaneClipboardPolicy.previewLimit
        var owner = try await own("clipboard", text: String(repeating: "a", count: limit) + "\nrm -rf ~/secret")
        main.clipboard.paste()
        var prompt = try await nextPrompt(after: main.prompts.count)
        var shown = dialogContents(prompt)
        expect(shown.preview == String(repeating: "a", count: limit),
               "a long paste previews its first \(limit) characters (\(shown.preview.count) shown)")
        expectEqual(shown.note, "16 more characters are not shown. They are included too.",
                    "and says how many more it would paste")
        respond(prompt, approve: false)
        try await until("the refused paste to leave the queue") { main.clipboard.queuedPasteCount == 0 }
        await release(owner)

        owner = try await own("clipboard", text: "echo \u{202E}txt.exe\u{202C} \u{2066}x\u{2069}\u{200B}\u{FEFF}\u{E0041}\nls")
        main.clipboard.paste()
        prompt = try await nextPrompt(after: main.prompts.count)
        shown = dialogContents(prompt)
        expectEqual(
            shown.preview, "echo <U+202E>txt.exe<U+202C> <U+2066>x<U+2069><U+200B><U+FEFF><U+E0041>\nls",
            "bidirectional, zero-width and tag characters show as code points"
        )
        expectEqual(shown.note, "", "a preview that shows everything adds no note")
        respond(prompt, approve: false)
        try await until("the refused paste to leave the queue") { main.clipboard.queuedPasteCount == 0 }
        main.clipboard.pasteProtection = false
        await release(owner)
    }

    // MARK: - Image-only and files

    func imageOnly() async throws {
        let owner = try await own("clipboard", image: true, expecting: "image/png")
        expect(menuEnabled("paste", link: nil), "Paste is enabled for an image-only clipboard")
        let capture = try await startCapture(bracketed: true)
        main.clipboard.paste()
        try await expectCapture(
            capture, equals: "^V", "an image-only clipboard sends Ctrl-V, unbracketed, for the program to fetch"
        )
        let primaryOwner = try await own("primary", image: true, expecting: "image/png")
        let primaryCapture = try await startCapture(bracketed: false)
        main.clipboard.pastePrimarySelection()
        try await until("the PRIMARY read to finish") { main.clipboard.queuedPasteCount == 0 }
        try await expectCapture(primaryCapture, equals: "", "an image on PRIMARY sends nothing")
        await release(primaryOwner)
        await release(owner)
    }

    func filesOnClipboard() async throws {
        var uris: [String] = []
        for path in filePaths {
            guard let uri = g_filename_to_uri(path, nil, nil) else { throw CheckFailure("no URI for \(path)") }
            uris.append(String(cString: uri))
            g_free(uri)
        }
        // A file manager's copy: the URIs, and text beside them that must lose.
        let owner = try await own(
            "clipboard", text: "decoy", uriList: uris.joined(separator: "\r\n") + "\r\n", expecting: "text/uri-list"
        )
        var capture = try await startCapture(bracketed: true)
        main.clipboard.paste()
        try await expectCapture(
            capture, equals: "^[[200~\(quotedFilePaths)^[[201~",
            "copied files paste as shell-quoted paths, space-separated, ahead of the text beside them"
        )
        await release(owner)

        let webOwner = try await own(
            "clipboard", text: "https://example.com/", uriList: "https://example.com/\r\n", expecting: "text/uri-list"
        )
        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        try await expectCapture(capture, equals: "https://example.com/", "a URI list with no local file pastes the text")
        await release(webOwner)
    }

    // MARK: - OSC 52

    func programWrite() async throws {
        let text = "osc store ✓ 52"
        let promptsBefore = main.prompts.count
        type("printf '\\e]52;c;\(Data(text.utf8).base64EncodedString())\\a'")
        try await until("the program's text to land on CLIPBOARD") {
            gdk_clipboard_is_local(main.selectionClipboard) != 0
        }
        expectEqual(try await readFromOtherProcess(), text, "OSC 52 store reaches CLIPBOARD without asking")

        let primaryText = "for p"
        type("printf '\\e]52;p;\(Data(primaryText.utf8).base64EncodedString())\\a'")
        try await until("the program's second text") { (try? currentClipboardText()) == primaryText }
        expectEqual(
            try await readFromOtherProcess(), primaryText,
            "OSC 52 naming PRIMARY lands on CLIPBOARD too: the bridge does not say which was named"
        )
        expectEqual(main.prompts.count, promptsBefore, "no prompt for a program's write")
    }

    /// This process's own view of CLIPBOARD, for waiting on a local change.
    func currentClipboardText() throws -> String? {
        guard gdk_clipboard_is_local(main.selectionClipboard) != 0,
              let provider = gdk_clipboard_get_content(main.selectionClipboard)
        else { return nil }
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        defer { g_value_unset(&value) }
        var error: UnsafeMutablePointer<GError>?
        guard gdk_content_provider_get_value(provider, &value, &error) != 0 else {
            if let error { g_error_free(error) }
            return nil
        }
        return g_value_get_string(&value).map { String(cString: $0) }
    }

    func programRead() async throws {
        let secret = "secret value"
        let owner = try await own("clipboard", text: secret)
        let reply = "^[]52;c;\(Data(secret.utf8).base64EncodedString())^G"
        let request = "printf '\\e]52;c;?\\a'; "

        // Counted before the capture starts: the request is sent as soon as
        // the tty is raw, and its prompt can appear before the wait returns.
        var shown = main.prompts.count
        var capture = try await startCapture(bracketed: false, prelude: request)
        var prompt = try await nextPrompt(after: shown)
        expect(prompt.kind == .programRead && prompt.contents == secret, "a program's read asks, showing the clipboard")
        expectEqual(
            dialogContents(prompt),
            DialogContents(
                title: "Authorize Clipboard Access",
                message: "A program is attempting to read from the clipboard. The current clipboard contents are "
                    + "shown below.",
                approve: "Allow", refuse: "Deny", preview: secret, isModal: true, isTransientForPane: true,
                returnPresses: "Deny"
            ),
            "the prompt says what macOS says, and Return denies"
        )
        await screenshot("program-read-prompt", of: prompt.dialog)
        respond(prompt, approve: true)
        try await expectCapture(capture, equals: reply, "Allow sends the program what was shown")
        expectEqual(main.programReadAnswers, [true], "answered once, approved")

        shown = main.prompts.count
        capture = try await startCapture(bracketed: false, prelude: request)
        prompt = try await nextPrompt(after: shown)
        respond(prompt, approve: false)
        try await expectCapture(capture, equals: "", "Deny sends nothing")
        expectEqual(main.programReadAnswers, [true, false], "answered once, refused")

        shown = main.prompts.count
        capture = try await startCapture(bracketed: false, prelude: request)
        prompt = try await nextPrompt(after: shown)
        dismiss(prompt)
        try await expectCapture(capture, equals: "", "closing the dialog sends nothing")
        expectEqual(main.programReadAnswers, [true, false, false], "answered once, refused")

        // Nothing arrives late: the answers stay as they are.
        await pause(milliseconds: 500)
        expectEqual(main.programReadAnswers.count, 3, "no request was answered twice")
        await release(owner)
    }

    // Each way a pane can go with a read's prompt open is a step of its own,
    // so one that regresses cannot hide another.

    private var readRequest: String { "printf '\\e]52;c;?\\a'" }

    func programReadWindowDestroyed() async throws {
        let pane = try await openPane("closed by its window")
        type(readRequest, in: pane)
        let prompt = try await nextPrompt(after: 0, in: pane)
        gtk_window_destroy(pane.window)
        expectEqual(pane.programReadAnswers, [false], "the window going refuses the open read")
        expect(prompt.dialog == nil && pane.pane.isClosed, "and its dialog went with it")
        await pause(milliseconds: 500)
        expectEqual(pane.programReadAnswers.count, 1, "answered exactly once")
    }

    func programReadPaneClosed() async throws {
        let pane = try await openPane("closed by close()")
        type(readRequest, in: pane)
        let prompt = try await nextPrompt(after: 0, in: pane)
        pane.pane.close()
        try await until("the closed pane's read to be refused", timeout: 2) { !pane.programReadAnswers.isEmpty }
        expectEqual(pane.programReadAnswers, [false], "close() alone refuses the open read")
        expect(prompt.dialog == nil && !pane.isWindowDestroyed, "and closes the dialog, not the window")
        pane.clipboard.detach()
        gtk_window_destroy(pane.window)
        await pause(milliseconds: 500)
        expectEqual(pane.programReadAnswers.count, 1, "answered exactly once")
    }

    func programReadShellExits() async throws {
        let pane = try await openPane("whose shell exits")
        type("\(readRequest); sleep 0.5; exit", in: pane)
        let prompt = try await nextPrompt(after: 0, in: pane)
        try await until("the exited shell's read to be refused", timeout: 4) { !pane.programReadAnswers.isEmpty }
        expectEqual(pane.programReadAnswers, [false], "the shell exiting refuses the open read")
        expect(prompt.dialog == nil, "and closes the dialog")
        pane.clipboard.detach()
        gtk_window_destroy(pane.window)
        await pause(milliseconds: 500)
        expectEqual(pane.programReadAnswers.count, 1, "answered exactly once")
    }

    func programReadDetached() async throws {
        let pane = try await openPane("detached")
        type(readRequest, in: pane)
        let prompt = try await nextPrompt(after: 0, in: pane)
        pane.clipboard.detach()
        expectEqual(pane.programReadAnswers, [false], "detaching refuses the open read")
        expect(prompt.dialog == nil, "and closes the dialog")
        gtk_window_destroy(pane.window)
        await pause(milliseconds: 500)
        expectEqual(pane.programReadAnswers.count, 1, "answered exactly once")
    }

    /// A program asking far faster than anyone answers. The bridge keeps 16
    /// requests, dropping the oldest; so does the pane, refusing the oldest
    /// at once: never more than 16 open, every request answered exactly
    /// once, and every prompt left asks about a request the bridge still
    /// holds — approving all of them sends all of them.
    func programReadBurst() async throws {
        let secret = "burst"
        let owner = try await own("clipboard", text: secret)
        let reply = "^[]52;c;\(Data(secret.utf8).base64EncodedString())^G"
        let answers = main.programReadAnswers.count
        var mostOpen = 0
        let capture = try await startCapture(
            bracketed: false, prelude: "for i in $(seq 40); do printf '\\e]52;c;?\\a'; done; "
        )
        try await until("the 24 oldest to be refused and a prompt to show") {
            mostOpen = max(mostOpen, main.clipboard.openProgramReadCount)
            return main.programReadAnswers.count - answers >= 24 && main.clipboard.presentedPrompt != nil
        }
        expectEqual(main.programReadAnswers.count - answers, 24, "the 24 oldest of 40 are refused at once")
        expectEqual(main.clipboard.openProgramReadCount, 16, "16 stay open, as the bridge keeps")
        for index in 0..<16 {
            try await until("prompt \(index + 1) of 16") { main.clipboard.presentedPrompt?.isAnswered == false }
            mostOpen = max(mostOpen, main.clipboard.openProgramReadCount)
            respond(main.clipboard.presentedPrompt!, approve: true)
        }
        expect(mostOpen <= 16, "never more than 16 open (\(mostOpen) at most)")
        try await expectCapture(
            capture, equals: String(repeating: reply, count: 16),
            "approving the 16 prompts left sends 16 replies: none asked about a dropped request"
        )
        let burst = Array(main.programReadAnswers[answers...])
        expect(burst.count == 40 && burst.filter { $0 }.count == 16,
               "40 requests, 40 answers, 16 of them approvals (\(burst.count), \(burst.filter { $0 }.count))")
        await pause(milliseconds: 500)
        expectEqual(main.programReadAnswers.count - answers, 40, "none answered twice")
        expectEqual(main.clipboard.openProgramReadCount, 0, "and none left open")
        await release(owner)
    }

    // MARK: - PRIMARY

    func primary() async throws {
        type("printf 'gamma delta\\n'")
        let line = try await line(showing: "gamma delta")
        select(line: line, columns: 0...10)
        main.clipboard.publishPrimarySelection()
        expectEqual(try await readFromOtherProcess("primary"), "gamma delta", "the selection is published as PRIMARY")

        let owner = try await own("primary", text: "other primary")
        main.session?.clearSelection()
        main.clipboard.publishPrimarySelection()
        expect(gdk_clipboard_is_local(main.primarySelection) == 0, "an empty selection does not take PRIMARY")
        expectEqual(try await readFromOtherProcess("primary"), "other primary", "and the other owner keeps it")

        var capture = try await startCapture(bracketed: false)
        main.clipboard.pastePrimarySelection()
        try await expectCapture(capture, equals: "other primary", "PRIMARY pastes from the other process")
        capture = try await startCapture(bracketed: true)
        press(GDK_KEY_Insert, shift)
        try await expectCapture(capture, equals: "^[[200~other primary^[[201~", "Shift+Insert pastes PRIMARY, bracketed")
        await release(owner)
    }

    // MARK: - Context menu

    /// The menu's sections as (label, action) pairs.
    func menuSections(link: PointerLink?) -> [[String]] {
        let model = main.clipboard.contextMenuModel(link: link)
        defer { g_object_unref(UnsafeMutableRawPointer(model)) }
        var sections: [[String]] = []
        for index in 0..<g_menu_model_get_n_items(model) {
            guard let section = g_menu_model_get_item_link(model, index, G_MENU_LINK_SECTION) else { continue }
            defer { g_object_unref(UnsafeMutableRawPointer(section)) }
            var items: [String] = []
            for item in 0..<g_menu_model_get_n_items(section) {
                let label = terminal_menu_item_dup_string(section, item, G_MENU_ATTRIBUTE_LABEL)
                let action = terminal_menu_item_dup_string(section, item, G_MENU_ATTRIBUTE_ACTION)
                items.append("\(label.map { String(cString: $0) } ?? "?")=\(action.map { String(cString: $0) } ?? "?")")
                g_free(label)
                g_free(action)
            }
            sections.append(items)
        }
        return sections
    }

    func menuEnabled(_ action: String, link: PointerLink?) -> Bool {
        let model = main.clipboard.contextMenuModel(link: link)
        g_object_unref(UnsafeMutableRawPointer(model))
        return g_action_group_get_action_enabled(main.clipboard.menuActionGroup, action) != 0
    }

    func contextMenu() async throws {
        let base = [
            ["Copy=terminal-pane.copy", "Paste=terminal-pane.paste"],
            ["Select All=terminal-pane.select-all", "Clear Terminal=terminal-pane.clear"],
        ]
        type("printf 'menu words\\n'")
        let line = try await line(showing: "menu words")
        select(line: line, columns: 0...3)
        main.clipboard.copy()
        main.session?.clearSelection()

        expectEqual(menuSections(link: nil), base, "without a link or app items: Copy, Paste | Select All, Clear")
        expect(!menuEnabled("copy", link: nil), "Copy is disabled with nothing selected")
        expect(menuEnabled("paste", link: nil), "Paste is enabled with text on the clipboard")
        expect(menuEnabled("select-all", link: nil) && menuEnabled("clear", link: nil), "Select All and Clear are enabled")
        select(line: line, columns: 0...3)
        expect(menuEnabled("copy", link: nil), "Copy is enabled with a selection")

        var splits: [PaneSplitDirection] = []
        main.clipboard.onSplit = { splits.append($0) }
        let splitSection = [
            "Split Right=terminal-pane.split-right", "Split Left=terminal-pane.split-left",
            "Split Up=terminal-pane.split-up", "Split Down=terminal-pane.split-down",
        ]
        expectEqual(menuSections(link: nil), base + [splitSection], "the app's split closure adds the splits")

        let web = PointerLink(value: "https://example.com/docs", startLine: 0, startColumn: 0, endLine: 0, endColumn: 1)
        expectEqual(menuSections(link: web), base + [splitSection], "a link with no app closures adds nothing")
        var opened: [String] = []
        main.clipboard.onNewBrowserTab = { opened.append("tab \($0)") }
        main.clipboard.onNewBrowserPane = { opened.append("pane \($0)") }
        expectEqual(
            menuSections(link: web),
            base + [["New Browser Tab=terminal-pane.new-browser-tab", "New Browser Pane=terminal-pane.new-browser-pane"],
                    splitSection],
            "a URL adds the browser items"
        )
        g_action_group_activate_action(main.clipboard.menuActionGroup, "new-browser-pane", nil)
        g_action_group_activate_action(main.clipboard.menuActionGroup, "split-down", nil)
        expectEqual(opened, ["pane https://example.com/docs"], "New Browser Pane hands the app the URL")
        expectEqual(splits, [.down], "Split Down hands the app the direction")
        main.clipboard.onNewBrowserTab = nil
        expectEqual(
            menuSections(link: web), base + [["New Browser Pane=terminal-pane.new-browser-pane"], splitSection],
            "an item whose closure is unset is left out"
        )
        main.clipboard.onSplit = nil

        var files: [String] = []
        main.clipboard.onNewFileTab = { files.append("tab \($0)") }
        main.clipboard.onNewFilePane = { files.append("pane \($0)") }
        let fileItems = ["New File Tab=terminal-pane.new-file-tab", "New File Pane=terminal-pane.new-file-pane"]
        let absolute = PointerLink(
            value: "\(work)/plain.txt:12", startLine: 0, startColumn: 0, endLine: 0, endColumn: 1
        )
        expectEqual(menuSections(link: absolute), base + [fileItems], "a path that exists adds the file items")
        g_action_group_activate_action(main.clipboard.menuActionGroup, "new-file-tab", nil)
        expectEqual(files, ["tab \(work)/plain.txt"], "New File Tab gets the path without its :line")
        let relative = PointerLink(value: "plain.txt", startLine: 0, startColumn: 0, endLine: 0, endColumn: 1)
        expectEqual(menuSections(link: relative), base + [fileItems], "a relative path resolves in the shell's directory")
        let missing = PointerLink(value: "missing.txt", startLine: 0, startColumn: 0, endLine: 0, endColumn: 1)
        expectEqual(menuSections(link: missing), base, "a path that does not exist adds nothing")
        // Inside ssh the app resolves on the host (`TerminalSurface`): a
        // path there is offered with no look at this machine's disk, which
        // has no such file, and handed over as the host's.
        main.clipboard.linkTarget = { PaneLinkTarget(resolvingOnHost: $0, relativeTo: "/srv/far") }
        let onHost = PointerLink(value: "only-there.txt:3", startLine: 0, startColumn: 0, endLine: 0, endColumn: 1)
        expectEqual(menuSections(link: onHost), base + [fileItems], "a path on the host adds the file items")
        expectEqual(main.clipboard.menuLinkTarget, .hostFile("/srv/far/only-there.txt"), "as the host's path")
        g_action_group_activate_action(main.clipboard.menuActionGroup, "new-file-pane", nil)
        expectEqual(files.last, "pane /srv/far/only-there.txt", "New File Pane gets the host's path")
        main.clipboard.linkTarget = nil

        // With no directory to read — here, no shell at all — a relative path
        // resolves to nothing, as a Ctrl-click on it does, never against the
        // home directory, where "." always exists.
        let shellless = try await openPane("no shell", presented: false)
        shellless.clipboard.onNewFileTab = { _ in }
        let dot = PointerLink(value: ".", startLine: 0, startColumn: 0, endLine: 0, endColumn: 1)
        let shelllessModel = shellless.clipboard.contextMenuModel(link: dot)
        let shelllessSections = g_menu_model_get_n_items(shelllessModel)
        g_object_unref(UnsafeMutableRawPointer(shelllessModel))
        expectEqual(shelllessSections, 2, "a relative path with no working directory adds no file items")
        shellless.clipboard.detach()
        gtk_window_destroy(shellless.window)

        // Activations go through the same actions the menu's items name.
        g_action_group_activate_action(main.clipboard.menuActionGroup, "select-all", nil)
        expect(main.session?.hasSelection == true, "Select All selects")
        type("printf 'before clear\\n'")
        _ = try await self.line(showing: "before clear")
        g_action_group_activate_action(main.clipboard.menuActionGroup, "clear", nil)
        try await until("the screen to clear and the prompt to return at the top") {
            main.session?.visibleLines().filter { !$0.isEmpty } == ["$"]
        }
        expect(true, "Clear Terminal clears and the shell redraws its prompt at the top")

        // The menu on screen: popped up at a point, then down.
        main.clipboard.showContextMenu(at: CGPoint(x: 40, y: 40), link: web)
        guard let popover = main.clipboard.contextMenuPopover else { throw CheckFailure("no popover") }
        try await until("the menu to map") { gtk_widget_get_mapped(popover) != 0 }
        expect(gtk_widget_get_mapped(popover) != 0, "the popover menu maps over the pane")
        await screenshot("context-menu", of: popover)
        // A menu whose items changed since it was made must still get its
        // full height: the popover's parent has to size it.
        var naturalHeight: Int32 = 0
        try await until("the popover to be allocated its full height", timeout: 2) {
            gtk_widget_measure(popover, GTK_ORIENTATION_VERTICAL, -1, nil, &naturalHeight, nil, nil)
            return gtk_widget_get_height(popover) > 0 && gtk_widget_get_height(popover) == naturalHeight
        }
        expect(naturalHeight > 150, "the popover gets its full height, all three sections (\(naturalHeight) px)")
        gtk_popover_popdown(terminal_gtk_popover(popover))
        try await until("the menu to unmap") { gtk_widget_get_mapped(popover) == 0 }

        // An owner that leaves takes CLIPBOARD's contents with it.
        let owner = try await own("clipboard", text: "fleeting")
        await release(owner)
        try await until("CLIPBOARD to have no owner") { mimeTypes(main.selectionClipboard).isEmpty }
        expect(!menuEnabled("paste", link: nil), "Paste is disabled once CLIPBOARD has no owner")
        main.clipboard.onNewFileTab = nil
        main.clipboard.onNewFilePane = nil
        main.clipboard.onNewBrowserPane = nil
    }

    // MARK: - Drops

    /// The drop target on the drawing area, found as GTK holds it.
    func dropTarget(of pane: CheckPane) -> OpaquePointer? {
        guard let controllers = gtk_widget_observe_controllers(pane.pane.drawingArea) else { return nil }
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        for index in 0..<g_list_model_get_n_items(controllers) {
            guard let item = g_list_model_get_item(controllers, index) else { continue }
            g_object_unref(item)
            if terminal_is_drop_target(item) != 0 { return OpaquePointer(item) }
        }
        return nil
    }

    /// Emits `drop` on the pane's real drop target with `value`, as GTK does
    /// when a drag is released over it.
    func emitDrop(_ value: inout GValue, on pane: CheckPane? = nil) throws -> Bool {
        guard let target = dropTarget(of: pane ?? main!) else { throw CheckFailure("no drop target on the pane") }
        return terminal_drop_target_emit_drop(terminal_gtk_drop_target(UnsafeMutableRawPointer(target)), &value, 30, 30)
            != 0
    }

    func fileListValue(_ paths: [String]) -> GValue {
        var value = GValue()
        var pointers = paths.map { strdup($0) } + [nil]
        pointers.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) {
                terminal_value_init_file_list(&value, $0)
            }
        }
        pointers.forEach { free($0) }
        return value
    }

    func stringValue(_ text: String) -> GValue {
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        g_value_set_string(&value, text)
        return value
    }

    func drops() async throws {
        var files = fileListValue(filePaths)
        defer { g_value_unset(&files) }
        var capture = try await startCapture(bracketed: true)
        expect(try emitDrop(&files), "the drop target takes two files")
        try await expectCapture(
            capture, equals: "^[[200~\(quotedFilePaths) ^[[201~",
            "dropped files arrive quoted, space-separated, with a trailing space, as one bracketed paste"
        )
        capture = try await startCapture(bracketed: false)
        _ = try emitDrop(&files)
        try await expectCapture(capture, equals: "\(quotedFilePaths) ", "and plain when the program did not ask")

        var text = stringValue("dropped words")
        defer { g_value_unset(&text) }
        capture = try await startCapture(bracketed: true)
        expect(try emitDrop(&text), "the drop target takes text")
        try await expectCapture(capture, equals: "^[[200~dropped words^[[201~", "dropped text is pasted")

        main.clipboard.pasteProtection = true
        var lines = stringValue("drop\nrun")
        defer { g_value_unset(&lines) }
        capture = try await startCapture(bracketed: false)
        let before = main.prompts.count
        _ = try emitDrop(&lines)
        let prompt = try await nextPrompt(after: before)
        expect(prompt.kind == .unsafePaste, "dropped multi-line text is paste-protected")
        respond(prompt, approve: false)
        try await expectCapture(capture, equals: "", "and refused, writes nothing")
        main.clipboard.pasteProtection = false

        var empty = fileListValue([])
        defer { g_value_unset(&empty) }
        expect(try !emitDrop(&empty), "an empty file list is not taken")
    }

    // MARK: - Asynchronous reads

    func asynchronousReads() async throws {
        var owner = try await own("clipboard", text: "AB")
        var capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        main.clipboard.paste()
        expectEqual(main.clipboard.queuedPasteCount, 2, "two pastes asked back to back are both queued")
        try await expectCapture(capture, equals: "ABAB", "both arrive, in order")
        await release(owner)

        // A paste waiting on its prompt holds back what was asked after it.
        owner = try await own("clipboard", text: "x\ny")
        main.clipboard.pasteProtection = true
        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        let prompt = try await nextPrompt(after: main.prompts.count)
        var files = fileListValue(filePaths)
        defer { g_value_unset(&files) }
        _ = try emitDrop(&files)
        expectEqual(main.clipboard.queuedPasteCount, 2, "a drop during the prompt queues behind it")
        expectEqual(contents(capture), "", "and is not written yet")
        respond(prompt, approve: true)
        try await expectCapture(capture, equals: "x^My\(quotedFilePaths) ", "the paste, then the drop")
        main.clipboard.pasteProtection = false
        await release(owner)

        // An owner that never answers: it took the selection and advertised
        // text, then stopped.
        owner = try await own("clipboard", text: "late text")
        owner.suspend()
        main.clipboard.readTimeout = 1
        let timeoutsBefore = main.readTimeouts
        capture = try await startCapture(bracketed: false)
        let asked = ContinuousClock.now
        main.clipboard.paste()
        expectEqual(main.clipboard.pendingReadCount, 1, "the read waits for the silent owner")
        try await until("the read to give up", timeout: 3) { main.readTimeouts > timeoutsBefore }
        let waited = Double((ContinuousClock.now - asked).components.attoseconds) / 1e18
            + Double((ContinuousClock.now - asked).components.seconds)
        expect(waited >= 0.9, String(format: "it gives up after the timeout (%.2f s)", waited))
        expect(main.clipboard.pendingReadCount == 0 && main.clipboard.queuedPasteCount == 0, "and leaves nothing queued")
        try await expectCapture(capture, equals: "", "a silent owner pastes nothing")

        // OSC 52 read against the silent owner: asked about with nothing to
        // show, and answered once.
        let answers = main.programReadAnswers.count
        let shown = main.prompts.count
        capture = try await startCapture(bracketed: false, prelude: "printf '\\e]52;c;?\\a'; ")
        let readPrompt = try await nextPrompt(after: shown)
        expect(readPrompt.contents.isEmpty, "a program's read of an unreadable clipboard still asks, showing nothing")
        respond(readPrompt, approve: false)
        try await expectCapture(capture, equals: "", "refused, nothing is sent")
        expectEqual(main.programReadAnswers.count, answers + 1, "answered once")

        owner.resume()
        // The resumed owner answers the abandoned conversions; their late
        // callbacks must be ignored, and the next read must work.
        await pause(milliseconds: 300)
        capture = try await startCapture(bracketed: false)
        main.clipboard.paste()
        try await expectCapture(capture, equals: "late text", "after the owner recovers, a new paste reads it")
        await release(owner)

        // A silent owner of files: the files read gives up, and the paste
        // does not start over with a text read the owner will not answer
        // either.
        owner = try await own(
            "clipboard", text: "late text", uriList: "file:///tmp/never\r\n", expecting: "text/uri-list"
        )
        owner.suspend()
        let filesTimeoutsBefore = main.readTimeouts
        main.clipboard.paste()
        try await until("the files read to give up", timeout: 3) { main.readTimeouts > filesTimeoutsBefore }
        expect(main.clipboard.pendingReadCount == 0 && main.clipboard.queuedPasteCount == 0,
               "a files read that timed out ends the paste (\(main.clipboard.pendingReadCount) reads still waiting)")
        owner.resume()
        await pause(milliseconds: 300)
        main.clipboard.readTimeout = 5
        await release(owner)

        // The pane closing, and detaching, while a read is in flight.
        owner = try await own("clipboard", text: "never delivered")
        owner.suspend()
        let closing = try await openPane("closing mid-read")
        closing.clipboard.readTimeout = 30
        closing.clipboard.paste()
        expectEqual(closing.clipboard.pendingReadCount, 1, "a read is in flight")
        closing.pane.close()
        try await until("the closed pane's read to be dropped", timeout: 2) {
            closing.clipboard.pendingReadCount == 0 && closing.clipboard.queuedPasteCount == 0
        }
        expect(true, "closing the pane drops its in-flight read and paste")
        closing.clipboard.detach()
        gtk_window_destroy(closing.window)

        let detaching = try await openPane("detaching mid-read")
        detaching.clipboard.readTimeout = 30
        detaching.clipboard.paste()
        detaching.clipboard.detach()
        expect(
            detaching.clipboard.pendingReadCount == 0 && detaching.clipboard.queuedPasteCount == 0,
            "detaching drops the in-flight read at once"
        )
        gtk_window_destroy(detaching.window)
        await release(owner)
    }

    // MARK: - Detach

    func detach() async throws {
        let owner = try await own("clipboard", text: "kept")
        main.clipboard.detach()
        expect(!main.pane.shortcuts.contains { $0.trigger == .key(.insert, .shift) }, "Shift+Insert is gone")
        expect(!main.pane.shortcuts.contains { $0.trigger == .key(.insert, .control) }, "Ctrl+Insert is gone")
        expect(dropTarget(of: main) == nil, "the drop target is gone")
        expect(
            gtk_widget_activate_action_variant(main.pane.drawingArea, "terminal-pane.copy", nil) == 0,
            "the menu's actions are gone"
        )
        type("printf 'after detach\\n'")
        let line = try await line(showing: "after detach")
        select(line: line, columns: 0...4)
        press(GDK_KEY_c, alt)
        expect(gdk_clipboard_is_local(main.selectionClipboard) == 0, "Alt+C no longer copies")

        let before = main.prompts.count
        let capture = try await startCapture(bracketed: false, prelude: "printf '\\e]52;c;?\\a'; ")
        try await expectCapture(capture, equals: "", "an OSC 52 read is refused by the pane itself")
        expectEqual(main.prompts.count, before, "without a prompt")

        // The menu's action group goes with the attachment that made it.
        let groupFinalized = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        defer { groupFinalized.deallocate() }
        groupFinalized.pointee = false
        let noteFinalized: GWeakNotify = { data, _ in data?.assumingMemoryBound(to: Bool.self).pointee = true }
        let group = UnsafeMutableRawPointer(main.clipboard.menuActionGroup).assumingMemoryBound(to: GObject.self)
        g_object_weak_ref(group, noteFinalized, groupFinalized)
        main.clipboard = PaneClipboard(pane: main.pane)
        main.observe(main.clipboard)
        expect(groupFinalized.pointee, "releasing a detached attachment frees its menu's action group")
        // Still alive means leaked: the note must not outlive its flag.
        if !groupFinalized.pointee { g_object_weak_unref(group, noteFinalized, groupFinalized) }
        press(GDK_KEY_c, alt)
        expectEqual(try await readFromOtherProcess(), "after", "attaching again copies again")
        await release(owner)
    }
}
