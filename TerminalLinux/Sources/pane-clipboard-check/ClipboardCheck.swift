//
//  ClipboardCheck.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import CheckSupport
import Foundation
import GtkInterop
import PaneClipboardGtk
import SurfaceKeys
import TerminalCore
import TerminalPane

/// One pane in a window of its own, with the clipboard attached and every
/// diagnostic it reports collected.
final class CheckPane {
    let name: String
    let window: UnsafeMutablePointer<GtkWindow>
    let pane: TerminalPane
    var clipboard: PaneClipboard
    var prompts: [PaneClipboardPrompt] = []
    var programReadAnswers: [Bool] = []
    var readTimeouts = 0
    var isWindowDestroyed = false

    init(name: String, window: UnsafeMutablePointer<GtkWindow>, pane: TerminalPane) {
        self.name = name
        self.window = window
        self.pane = pane
        clipboard = PaneClipboard(pane: pane)
        observe(clipboard)
    }

    func observe(_ clipboard: PaneClipboard) {
        clipboard.onPromptPresented = { [weak self] in self?.prompts.append($0) }
        clipboard.onProgramReadAnswered = { [weak self] in self?.programReadAnswers.append($0) }
        clipboard.onReadTimedOut = { [weak self] in self?.readTimeouts += 1 }
    }

    var session: AlacrittySession? { pane.session }
    var selectionClipboard: OpaquePointer { gtk_widget_get_clipboard(pane.drawingArea)! }
    var primarySelection: OpaquePointer { gtk_widget_get_primary_clipboard(pane.drawingArea)! }
}

/// A program in a pane recording what it reads from the terminal: `cat -v`
/// on a raw tty, into a file, so every byte the pane writes arrives exactly
/// and visibly — `^[` for ESC, `^M` for CR.
struct Capture {
    let output: String
    let ready: String
    let done: String
}

/// The check: drives real panes in real windows on the check's own display, with
/// the second process owning and reading selections from outside. Every
/// wait is on a condition with a bound; the bound only limits a failure.
final class ClipboardCheck {
    let display: String
    let work: String
    let report = CheckReport()
    /// Re-tests every 20 ms: nothing here pokes it.
    let waiter = ConditionWaiter(tick: 20)
    var main: CheckPane!
    var panes: [CheckPane] = []
    var owners: [SelectionOwner] = []
    private var captureCount = 0
    /// Where `screenshot` writes, from `--shots`; nil takes none.
    var shotsDirectory: String?
    private var isFinished = false
    var onFinish: (@MainActor (Bool) -> Void)?

    init(display: String) {
        self.display = display
        // Only characters `shellToken` leaves bare, so the expected text of a
        // drop can be written out by hand below.
        work = "/tmp/pane-clipboard-check-\(getpid())"
    }

    // MARK: - Running

    func start() {
        try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        Task {
            let started = ContinuousClock.now
            await run()
            let seconds = Double((ContinuousClock.now - started).components.seconds)
            print("check took about \(Int(seconds)) s")
            await finish()
        }
    }

    private func run() async {
        guard await step("startup", startup) else { return }
        await step("copy", copy)
        await step("paste", paste)
        await step("paste before the shell starts", pasteBeforeShell)
        await step("paste into a shell that failed to start", pasteFailedShell)
        await step("paste protection", pasteProtection)
        await step("embedded end-of-paste marker and control characters", hostilePaste)
        await step("long and reordering previews", previewLimits)
        await step("image-only clipboard", imageOnly)
        await step("files on the clipboard", filesOnClipboard)
        await step("OSC 52 store", programWrite)
        await step("OSC 52 load", programRead)
        await step("OSC 52 load, window destroyed mid-prompt", programReadWindowDestroyed)
        await step("OSC 52 load, pane closed mid-prompt", programReadPaneClosed)
        await step("OSC 52 load, shell exits mid-prompt", programReadShellExits)
        await step("OSC 52 load, detached mid-prompt", programReadDetached)
        await step("OSC 52 load, a burst of 40", programReadBurst)
        await step("PRIMARY", primary)
        await step("context menu", contextMenu)
        await step("drops", drops)
        await step("asynchronous reads", asynchronousReads)
        await step("detach", detach)
    }

    func finish() async {
        guard !isFinished else { return }
        isFinished = true
        for owner in owners { await owner.stop() }
        owners.removeAll()
        for pane in panes where !pane.isWindowDestroyed {
            pane.clipboard.detach()
            gtk_window_destroy(pane.window)
        }
        GLibLogCounter.recordCriticals(in: report)
        // Left behind, never removed as a tree: a few small files under
        // /tmp, which the system clears, and where to look after a failure.
        report.printSummary(notes: ["the check's files are in \(work)", GLibLogCounter.summary])
        onFinish?(report.isClean)
    }

    @discardableResult
    func step(_ name: String, _ body: () async throws -> Void) async -> Bool { await report.step(name, body) }
    func expect(_ condition: Bool, _ label: String) { report.expect(condition, label) }
    func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) { report.expectEqual(actual, expected, label) }
    func fail(_ message: String) { report.fail(message) }
    func until(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async throws {
        try await waiter.until(what, timeout: timeout, condition)
    }

    // MARK: - Panes

    /// A pane in a window of its own, at its prompt. Unless `presented`,
    /// the window is not shown, so the pane has no size and no shell yet.
    func openPane(_ name: String, presented: Bool = true) async throws -> CheckPane {
        let launch = TerminalPaneLaunch(
            workingDirectory: work,
            command: ["/bin/bash", "--noprofile", "--norc"],
            environment: ["PS1": "$ ", "HISTFILE": "/dev/null", "PROMPT_COMMAND": ""]
        )
        let pane = TerminalPane(launch: launch)
        // Focus is not what is under test, and the check's server has no
        // window manager to give it.
        pane.focusOverride = false
        let windowWidget = gtk_window_new()!
        let window = terminal_gtk_window(windowWidget)!
        gtk_window_set_title(window, "pane-clipboard-check: \(name)")
        gtk_window_set_default_size(window, 820, 520)
        gtk_window_set_child(window, pane.widget)
        let checkPane = CheckPane(name: name, window: window, pane: pane)
        GObjectSignal.connect(windowWidget, "destroy") { [weak checkPane] in checkPane?.isWindowDestroyed = true }
        panes.append(checkPane)
        guard presented else { return checkPane }
        gtk_window_present(window)
        try await until("the prompt in \(name)") { atPrompt(checkPane) }
        return checkPane
    }

    /// The last line is the bare prompt. Leading blanks are allowed: a
    /// capture's `cat` is killed while the tty is still raw, so bash's
    /// "Terminated" ends without a carriage return and the prompt starts
    /// where that line ended.
    func atPrompt(_ pane: CheckPane) -> Bool {
        pane.session?.visibleLines().last { !$0.isEmpty }?.trimmingCharacters(in: .whitespaces) == "$"
    }

    /// Text as typed and Enter, through the pane's input path.
    func type(_ command: String, in pane: CheckPane? = nil) {
        (pane ?? main!).pane.commitText(command + "\r")
    }

    /// A key through the pane's `key-pressed` handler, with NumLock on as
    /// every key event on this machine carries it — the path a real key
    /// takes after GTK's controller, without injecting one into the server.
    @discardableResult
    func press(_ keyval: Int32, _ modifiers: UInt32, in pane: CheckPane? = nil) -> Bool {
        (pane ?? main!).pane.handleKeyPress(
            keyval: UInt32(keyval), keycode: 0, state: modifiers | GDKKeyTranslation.ModifierBit.numLock
        )
    }

    let shift = GDKKeyTranslation.ModifierBit.shift
    let control = GDKKeyTranslation.ModifierBit.control
    let alt = GDKKeyTranslation.ModifierBit.alt

    /// The viewport line showing `text`, once output has put it there.
    func line(showing text: String, in pane: CheckPane? = nil) async throws -> Int {
        let pane = pane ?? main!
        var found: Int?
        try await until("\"\(text)\" on screen") {
            found = pane.session?.visibleLines().lastIndex(of: text)
            return found != nil
        }
        return found!
    }

    // MARK: - Captures

    /// Starts `cat -v` on a raw tty, with bracketed paste on or off as a
    /// program would ask for it, and returns once both have taken effect.
    /// `prelude` runs after the tty is raw and before `cat` starts.
    func startCapture(bracketed: Bool, prelude: String = "", in pane: CheckPane? = nil) async throws -> Capture {
        let pane = pane ?? main!
        captureCount += 1
        let base = "\(work)/capture-\(captureCount)"
        let capture = Capture(output: "\(base).out", ready: "\(base).ready", done: "\(base).done")
        let mode = bracketed ? "h" : "l"
        type(
            "stty raw -echo; printf '\\e[?2004\(mode)'; : > \(capture.ready); \(prelude)"
                + "cat -v > \(capture.output); stty sane; : > \(capture.done)",
            in: pane
        )
        try await until("capture \(captureCount) to start") {
            FileManager.default.fileExists(atPath: capture.ready)
                && TerminalInputMode(rawValue: pane.session?.mode ?? 0).contains(.bracketedPaste) == bracketed
        }
        return capture
    }

    func contents(_ capture: Capture) -> String {
        (try? String(contentsOfFile: capture.output, encoding: .utf8)) ?? ""
    }

    /// Waits for the program to have read exactly `expected`, then proves
    /// nothing else was on its way: a typed marker must arrive right after
    /// it. Ends the capture either way.
    func expectCapture(
        _ capture: Capture, equals expected: String, _ label: String, in pane: CheckPane? = nil
    ) async throws {
        let pane = pane ?? main!
        if !expected.isEmpty {
            do {
                try await until("the program to read \(expected)", timeout: 4) { contents(capture) == expected }
            } catch {
                // Fall through to the marker, which reports what did arrive.
            }
        }
        pane.pane.commitText("Z")
        try await until("the marker after \"\(expected)\"") { contents(capture).hasSuffix("Z") }
        let received = String(contents(capture).dropLast())
        expectEqual(received, expected, label)
        try await endCapture(capture, in: pane)
    }

    func endCapture(_ capture: Capture, in pane: CheckPane? = nil) async throws {
        let pane = pane ?? main!
        // The `cat` the capture typed into this pane: a child of the pane's
        // own shell, signalled while it still is that process.
        if let shell = pane.session?.childPID, let cat = pane.session?.foregroundPID, cat != shell,
           processParentPID(pid: cat) == shell {
            StartedProcess(pid: cat).send(SIGTERM)
        }
        try await until("capture to end") { FileManager.default.fileExists(atPath: capture.done) }
        do {
            try await until("the prompt after a capture") { atPrompt(pane) }
        } catch {
            print("screen: \(pane.session?.visibleLines().filter { !$0.isEmpty } ?? [])")
            throw error
        }
    }

    // MARK: - Selections

    /// Starts an owner in another process and waits until this process sees
    /// it own the selection, with `mimeType` among its targets.
    func own(
        _ selection: String, text: String? = nil, uriList: String? = nil, image: Bool = false,
        expecting mimeType: String = "text/plain;charset=utf-8"
    ) async throws -> SelectionOwner {
        let owner = try await SelectionOwner.start(
            display: display, selection: selection, text: text, uriList: uriList, image: image
        )
        owners.append(owner)
        let local = selection == "primary" ? main.primarySelection : main.selectionClipboard
        try await until("this process to see the other own \(selection)") {
            gdk_clipboard_is_local(local) == 0 && mimeTypes(local).contains(mimeType)
        }
        return owner
    }

    func release(_ owner: SelectionOwner) async {
        await owner.stop()
        owners.removeAll { $0 === owner }
    }

    func mimeTypes(_ selection: OpaquePointer) -> [String] {
        guard let formats = gdk_clipboard_get_formats(selection) else { return [] }
        var count = 0
        guard let types = gdk_content_formats_get_mime_types(formats, &count) else { return [] }
        return (0..<count).compactMap { types[$0].map { String(cString: $0) } }
    }

    func readFromOtherProcess(_ selection: String = "clipboard") async throws -> String? {
        try await readSelectionFromAnotherProcess(display: display, selection: selection)
    }

    /// Selects `columns` of a viewport line through the session API, as a
    /// drag would.
    func select(line: Int, columns: ClosedRange<Int>, in pane: CheckPane? = nil) {
        let session = (pane ?? main!).session
        session?.startSelection(line: line, column: columns.lowerBound, kind: .simple, rightHalf: false)
        session?.updateSelection(line: line, column: columns.upperBound, rightHalf: true)
        (pane ?? main!).pane.requestRedraw(fullDamage: true)
    }

    // MARK: - Screenshots

    /// Renders what GTK draws for `widget` — the dialog on screen, or the
    /// menu — to a PNG, through the widget's own renderer, for a person to
    /// look at. Not a dump of the display: the check's server has no window
    /// manager to stack a dialog above its parent, and `xwd` does not read
    /// back GL-drawn windows there reliably.
    func screenshot(_ name: String, of widget: UnsafeMutablePointer<GtkWidget>?) async {
        guard let shotsDirectory, let widget else { return }
        await pause(milliseconds: 300)
        let width = Double(gtk_widget_get_width(widget))
        let height = Double(gtk_widget_get_height(widget))
        guard width > 0, height > 0, let native = gtk_widget_get_native(widget),
              let renderer = gtk_native_get_renderer(native),
              let paintable = gtk_widget_paintable_new(widget)
        else { return print("[shot] \(name): nothing to render") }
        defer { g_object_unref(UnsafeMutableRawPointer(paintable)) }
        let snapshot = gtk_snapshot_new()
        gdk_paintable_snapshot(paintable, snapshot, width, height)
        guard let node = gtk_snapshot_free_to_node(snapshot) else { return print("[shot] \(name): empty") }
        defer { gsk_render_node_unref(node) }
        guard let texture = gsk_renderer_render_texture(renderer, node, nil) else { return }
        defer { g_object_unref(UnsafeMutableRawPointer(texture)) }
        let path = "\(shotsDirectory)/\(name).png"
        print("[shot] \(path): \(gdk_texture_save_to_png(texture, path) != 0 ? "written" : "FAILED")")
    }

    // MARK: - Prompts

    /// The next prompt `pane` shows after the `count` it had already.
    func nextPrompt(after count: Int, in pane: CheckPane? = nil) async throws -> PaneClipboardPrompt {
        let pane = pane ?? main!
        try await until("a prompt in \(pane.name)") { pane.prompts.count > count }
        return pane.prompts[count]
    }

    /// What the dialog really shows, read back from its widgets.
    struct DialogContents: Equatable, CustomStringConvertible {
        var title = ""
        var message = ""
        var approve = ""
        var refuse = ""
        var preview = ""
        var isModal = false
        var isTransientForPane = false
        /// The line under the preview saying how much it leaves out; empty
        /// when it shows everything.
        var note = ""
        /// The label of the button Return presses.
        var returnPresses = ""

        var description: String {
            "\"\(title)\" / \"\(message)\" / [\(refuse)] [\(approve)] / preview \"\(preview)\" / modal "
                + "\(isModal) transient \(isTransientForPane) / note \"\(note)\" / Return \"\(returnPresses)\""
        }
    }

    func dialogContents(_ prompt: PaneClipboardPrompt, in pane: CheckPane? = nil) -> DialogContents {
        guard let dialog = prompt.dialog else { return DialogContents() }
        func string(_ property: String) -> String {
            guard let value = terminal_object_dup_string(UnsafeMutableRawPointer(dialog), property) else { return "" }
            defer { g_free(value) }
            return String(cString: value)
        }
        func label(_ response: Int32) -> String {
            guard let button = gtk_dialog_get_widget_for_response(terminal_gtk_dialog(dialog), response),
                  let text = gtk_button_get_label(terminal_gtk_button(button))
            else { return "" }
            return String(cString: text)
        }
        var contents = DialogContents()
        contents.title = string("text")
        contents.message = string("secondary-text")
        contents.approve = label(PaneClipboardPrompt.approveResponse)
        contents.refuse = label(PaneClipboardPrompt.refuseResponse)
        let window = terminal_gtk_window(dialog)
        // `gtk_dialog_set_default_response` makes that button the window's
        // default widget, which Return activates.
        if let button = gtk_window_get_default_widget(window),
           let text = gtk_button_get_label(terminal_gtk_button(button)) {
            contents.returnPresses = String(cString: text)
        }
        contents.isModal = gtk_window_get_modal(window) != 0
        contents.isTransientForPane = gtk_window_get_transient_for(window) == (pane ?? main!).window
        // The preview is the message area's scrolled text view, after the
        // dialog's own labels; a label after it is the note.
        guard let area = gtk_message_dialog_get_message_area(terminal_gtk_message_dialog(dialog)) else {
            return contents
        }
        func isA(_ widget: UnsafeMutablePointer<GtkWidget>, _ type: GType) -> Bool {
            g_type_check_instance_is_a(
                UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GTypeInstance.self), type
            ) != 0
        }
        var child = gtk_widget_get_first_child(area)
        var afterPreview = false
        while let widget = child {
            if isA(widget, gtk_scrolled_window_get_type()),
               let textView = gtk_scrolled_window_get_child(terminal_gtk_scrolled_window(widget)),
               let text = terminal_text_buffer_dup_text(gtk_text_view_get_buffer(terminal_gtk_text_view(textView))) {
                contents.preview = String(cString: text)
                g_free(text)
                afterPreview = true
            } else if afterPreview, isA(widget, gtk_label_get_type()),
                      let text = gtk_label_get_text(terminal_gtk_label(widget)) {
                contents.note = String(cString: text)
            }
            child = gtk_widget_get_next_sibling(widget)
        }
        return contents
    }

    /// Answers through the dialog's own response signal, as its buttons do.
    func respond(_ prompt: PaneClipboardPrompt, approve: Bool) {
        guard let dialog = prompt.dialog else { return fail("the prompt has no dialog to answer") }
        gtk_dialog_response(
            terminal_gtk_dialog(dialog),
            approve ? PaneClipboardPrompt.approveResponse : PaneClipboardPrompt.refuseResponse
        )
    }

    /// Closes the dialog as Escape and the title bar's close button do:
    /// `gtk_window_close`, which a GtkDialog turns into a delete response.
    func dismiss(_ prompt: PaneClipboardPrompt) {
        guard let dialog = prompt.dialog else { return fail("the prompt has no dialog to dismiss") }
        gtk_window_close(terminal_gtk_window(dialog))
    }
}
