//
//  PaneClipboard.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import Foundation
import GtkInterop
import SurfaceKeys
import SurfacePointer
import TerminalPane

/// Copy and paste for one `TerminalPane`: the CLIPBOARD and PRIMARY
/// selections, paste protection, a program's OSC 52 writes and reads, the
/// context menu and file drops — the clipboard half of the macOS
/// `AlacrittyTerminalView` and the confirmation `TerminalSession` shows.
///
/// Attaching sets the pane's `copyAction`, `pasteAction`, `onClipboardStore`
/// and `onClipboardLoad`, adds Shift+Insert and Ctrl+Insert to its shortcut
/// table, and puts a drop target and the menu's actions on its drawing area.
/// `detach()` takes all of it back and refuses whatever was still waiting.
/// Call it before letting the attachment go: one released while attached
/// leaves inert handlers behind, since every closure it installed holds it
/// weakly.
///
/// Selections and ownership: copying makes this process the owner of the
/// selection on the X server, and GDK answers other programs from the main
/// loop for as long as the process runs — closing the pane or its window
/// changes nothing, because the clipboard is the display's, not the widget's.
/// When the process exits, X11 keeps no copy: the text survives only if a
/// clipboard manager took it. GTK 4.6 offers it one for CLIPBOARD:
/// `GtkApplication`'s `shutdown`, which `g_application_run` emits on the way
/// out, calls `gdk_clipboard_store_async`, which asks the owner of
/// `CLIPBOARD_MANAGER` (`SAVE_TARGETS`) and waits up to about ten seconds for
/// it to answer. An app that leaves by `exit()` without returning from
/// `g_application_run` skips that. PRIMARY is never handed over, on any
/// toolkit.
///
/// Untrusted input: clipboard contents and everything a program asks for
/// over OSC 52 are treated as hostile. Pasted text goes through
/// `TerminalPaste`, which writes every control character as its picture, so
/// an embedded end-of-paste marker cannot close the bracket; the prompts
/// show control characters as visible pictures too; and a program's read is
/// never answered without the user approving it.
///
/// Threading: main actor, like the pane and GTK.
public final class PaneClipboard {
    public let pane: TerminalPane

    /// Ask before pasting text that could submit a command on its own — a
    /// newline, or an end-of-paste marker built to close the bracket early. The
    /// macOS `AppSettings.pasteProtection` ("Warn before pasting a
    /// command"), and off by default as there: a paste is the user's own
    /// deliberate act, and a prompt in front of every multi-line paste costs
    /// more than it catches. Programs reading the clipboard over OSC 52 are
    /// asked about regardless — that request isn't the user's.
    public var pasteProtection = false

    /// How long a read waits for the selection's owner before giving up, in
    /// seconds. Nothing obliges another program to answer.
    public var readTimeout: Double = 5

    // MARK: App shell

    /// What a link value points at, for the menu's link items. Nil resolves
    /// it as a Ctrl-click does, against the foreground process's working
    /// directory; the app replaces it with its own resolution, which knows
    /// the directory the shell reported.
    public var linkTarget: (@MainActor (String) -> PaneLinkTarget?)?
    /// What that resolution takes `~` for: `$HOME` first, as the pane's
    /// shell sees it — never Foundation's password-database home.
    public var home: @MainActor () -> String = { TerminalLaunchScript.shellHome([:]) }
    /// The menu items whose behaviour is the app's. Each is left out of the
    /// menu while its closure is nil.
    public var onNewBrowserTab: (@MainActor (String) -> Void)?
    public var onNewBrowserPane: (@MainActor (String) -> Void)?
    public var onNewFileTab: (@MainActor (_ path: String) -> Void)?
    public var onNewFilePane: (@MainActor (_ path: String) -> Void)?
    public var onSplit: (@MainActor (PaneSplitDirection) -> Void)?

    // MARK: Diagnostics

    /// Every prompt as its dialog appears.
    public var onPromptPresented: (@MainActor (PaneClipboardPrompt) -> Void)?
    /// Every OSC 52 read as it is answered: true when the program was sent
    /// the clipboard. Called exactly once per request.
    public var onProgramReadAnswered: (@MainActor (_ approved: Bool) -> Void)?
    /// Every read that gave up on the selection's owner.
    public var onReadTimedOut: (@MainActor () -> Void)?
    /// The prompt on screen, if any.
    public var presentedPrompt: PaneClipboardPrompt? { prompts.current }
    /// Reads still waiting for an owner.
    public var pendingReadCount: Int { reads.count }
    /// OSC 52 reads not yet answered: reading, waiting to ask, or asking.
    public var openProgramReadCount: Int { programReads.count }
    /// Pastes read or waiting to be written, in order.
    public var queuedPasteCount: Int { pasteQueue.count }
    public private(set) var isAttached = false

    // MARK: State

    /// The menu's actions, inserted on the drawing area as `actionPrefix`.
    let actionGroup: UnsafeMutablePointer<GSimpleActionGroup>
    /// The reference `g_simple_action_group_new` returned, given back when
    /// the attachment goes rather than at `detach()`: `menuActionGroup`
    /// hands the group out, and a detached attachment can still be asked.
    private let actionGroupReference: GObjectReference
    var actions: [String: OpaquePointer] = [:]
    var popover: UnsafeMutablePointer<GtkWidget>?
    /// What the menu's link items act on: set as the menu is built, from
    /// `linkTarget` when the app gave one. Read by the app's file closures
    /// as an item is chosen, to tell a host's path from this machine's.
    public internal(set) var menuLinkTarget: PaneLinkTarget?

    /// A `GtkDropTarget`, opaque to Swift.
    private let dropTarget: OpaquePointer
    private var addedShortcuts: [TerminalPaneShortcut.Trigger] = []
    private var reads: [PaneClipboardRead] = []
    private var pasteQueue: [QueuedPaste] = []
    /// OSC 52 reads not yet answered, oldest first.
    private var programReads: [ProgramReadAnswer] = []
    private let prompts = PaneClipboardPromptQueue()
    /// Runs while anything waits, to notice the pane closing under it.
    private var closeWatch: GLibTimeout?

    /// Attaches to `pane` at once.
    public init(pane: TerminalPane) {
        self.pane = pane
        actionGroup = g_simple_action_group_new()
        actionGroupReference = GObjectReference(adopting: UnsafeMutableRawPointer(actionGroup))
        dropTarget = gtk_drop_target_new(0, GDK_ACTION_COPY)!
        attach()
    }

    // MARK: - Attaching

    private func attach() {
        isAttached = true
        pane.copyAction = { [weak self] in self?.copy() }
        pane.pasteAction = { [weak self] in self?.paste() }
        pane.selectAllAction = { [weak self] in self?.selectAll() }
        pane.onClipboardStore = { [weak self] text in self?.programWrite(text) }
        pane.onClipboardLoad = { [weak self] request in
            guard let self else { return request.resolve(contents: "", approved: false) }
            programRead(request)
        }

        // Shift+Insert pastes PRIMARY, as in xterm, VTE, Konsole and
        // Alacritty; Ctrl+Insert copies, as in Konsole and the CUA
        // convention. A trigger the app already bound keeps its binding.
        let additions = [
            TerminalPaneShortcut(.key(.insert, .shift)) { [weak self] _ in self?.pastePrimarySelection() },
            TerminalPaneShortcut(.key(.insert, .control)) { [weak self] _ in self?.copy() },
        ]
        for shortcut in additions where !pane.shortcuts.contains(where: { $0.trigger == shortcut.trigger }) {
            pane.shortcuts.append(shortcut)
            addedShortcuts.append(shortcut.trigger)
        }

        prompts.parentWindow = { [weak self] in self?.paneWindow }
        prompts.onPresented = { [weak self] prompt in self?.onPromptPresented?(prompt) }

        // Files first: a file manager's drag offers its URIs as text too,
        // and the paths are what the shell wants.
        var types = [terminal_type_file_list(), terminal_type_string()]
        gtk_drop_target_set_gtypes(dropTarget, &types, gsize(types.count))
        PaneClipboardSignal.onDrop(UnsafeMutableRawPointer(dropTarget)) { [weak self] value, _, _ in
            self?.drop(value) ?? false
        }
        // The widget takes over the floating reference; the attachment keeps
        // its own so `detach()` can remove the controller.
        g_object_ref_sink(UnsafeMutableRawPointer(dropTarget))
        gtk_widget_add_controller(pane.drawingArea, dropTarget)

        installMenuActions()
    }

    /// Takes back everything `init` installed, refusing every prompt and
    /// program read still open and dropping pastes not yet written.
    /// Idempotent.
    public func detach() {
        guard isAttached else { return }
        isAttached = false
        abandonPending()
        pane.copyAction = {}
        pane.pasteAction = {}
        pane.selectAllAction = {}
        pane.onClipboardStore = nil
        pane.onClipboardLoad = nil
        pane.shortcuts.removeAll { shortcut in addedShortcuts.contains(shortcut.trigger) }
        addedShortcuts.removeAll()
        gtk_widget_remove_controller(pane.drawingArea, dropTarget)
        g_object_unref(UnsafeMutableRawPointer(dropTarget))
        removeMenu()
    }

    /// The window a prompt is modal over, nil while the pane has none.
    private var paneWindow: UnsafeMutablePointer<GtkWindow>? {
        guard let root = gtk_widget_get_root(pane.drawingArea) else { return nil }
        return terminal_gtk_window(UnsafeMutableRawPointer(root))
    }

    var clipboard: OpaquePointer? { gtk_widget_get_clipboard(pane.drawingArea) }
    var primary: OpaquePointer? { gtk_widget_get_primary_clipboard(pane.drawingArea) }

    /// Whether there is a shell left to send anything to. A pane whose shell
    /// has not started yet is live — it starts on the first allocation — but
    /// not one whose shell failed to start: that one never will.
    var isPaneLive: Bool {
        guard isAttached, !pane.isClosed else { return false }
        guard let session = pane.session else { return !pane.hasFailedToStart }
        return !session.isClosed && !session.hasExited
    }

    // MARK: - Copy

    /// Puts the selection on CLIPBOARD. Nothing selected leaves the
    /// clipboard as it was, as on macOS.
    public func copy() {
        guard isAttached, let text = pane.selectionText(), !text.isEmpty, let clipboard else { return }
        gdk_clipboard_set_text(clipboard, text)
    }

    /// A selection gesture ended: offer the selection as PRIMARY, the X11
    /// convention a middle click pastes from. An empty selection publishes
    /// nothing, so a stray click does not take PRIMARY from another program.
    public func publishPrimarySelection() {
        guard isAttached, let text = pane.selectionText(), !text.isEmpty, let primary else { return }
        gdk_clipboard_set_text(primary, text)
    }

    /// OSC 52 copy: a program asks for this text on the clipboard. Allowed
    /// without asking, as on macOS (Ghostty's `clipboard-write = allow`), so
    /// copying from tmux or vim over ssh works. The bridge does not say which
    /// selection the program named, so it is always CLIPBOARD.
    private func programWrite(_ text: String) {
        guard isAttached, !text.isEmpty, let clipboard else { return }
        gdk_clipboard_set_text(clipboard, text)
    }

    public func selectAll() {
        guard isPaneLive, let session = pane.session else { return }
        session.selectAll()
        pane.requestRedraw(fullDamage: true)
    }

    /// Clears the screen and the scrollback, then asks the foreground shell
    /// to repaint its prompt at the top — the macOS `clearScreen`.
    public func clear() {
        guard isPaneLive, let session = pane.session else { return }
        session.clear()
        pane.commitText("\u{0c}")
        pane.requestRedraw(fullDamage: true)
    }

    // MARK: - Paste

    /// Pastes CLIPBOARD, as Alt+V and the menu do.
    public func paste() {
        guard isAttached, let clipboard else { return }
        enqueuePaste(from: clipboard, acceptsFilesAndImages: true)
    }

    /// Pastes PRIMARY, as a middle click and Shift+Insert do. Text only, and
    /// under the same paste protection as CLIPBOARD: what was last selected
    /// anywhere on the desktop is no more trustworthy than what was copied.
    public func pastePrimarySelection() {
        guard isAttached, let primary else { return }
        enqueuePaste(from: primary, acceptsFilesAndImages: false)
    }

    /// One paste, in the order it was asked for. Each paste reads on its own,
    /// but none is written before every earlier one has been written or
    /// refused — so two pastes in quick succession arrive in order, and a
    /// paste waiting on a prompt holds back the ones behind it.
    final class QueuedPaste {
        enum Delivery {
            /// `guarded` text goes through paste protection.
            case text(String, guarded: Bool)
            /// Ctrl-V, for a clipboard that holds only an image.
            case controlV
            case nothing
        }

        var delivery: Delivery?
        var isAsking = false
    }

    private func enqueuePaste(from selection: OpaquePointer, acceptsFilesAndImages: Bool) {
        let entry = QueuedPaste()
        pasteQueue.append(entry)
        let readText: @MainActor () -> Void = { [weak self, weak entry] in
            guard let self, entry != nil else { return }
            read(.text, from: selection) { [weak self, weak entry] result in
                guard let self, let entry else { return }
                if case .text(let text) = result, !text.isEmpty {
                    entry.delivery = .text(text, guarded: true)
                } else if acceptsFilesAndImages, Self.offersImage(selection) {
                    // Image-aware TUIs — Claude Code and other agent CLIs —
                    // read the clipboard themselves after Ctrl-V. The pane
                    // cannot paste an image, but the keystroke must still
                    // reach the program, as on macOS.
                    entry.delivery = .controlV
                } else {
                    entry.delivery = .nothing
                }
                pumpPastes()
            }
        }
        // A file manager's copy is pasted as quoted paths, as the macOS
        // `pasteboardString` prefers file URLs to the text beside them.
        guard acceptsFilesAndImages, Self.offersFiles(selection) else {
            readText()
            return
        }
        read(.files, from: selection) { [weak self, weak entry] result in
            guard let self, let entry else { return }
            switch result {
            case .files(let paths) where !paths.isEmpty:
                entry.delivery = .text(PaneClipboardPolicy.shellWords(for: paths), guarded: true)
                pumpPastes()
            case .files, .unavailable:
                // No local files after all — remote URIs only, or nothing
                // GDK could turn into a file list: the text beside them.
                readText()
            case .cancelled, .timedOut, .text:
                // Cancelled means the pane is going away; timed out means the
                // owner is not answering, and would not answer for text
                // either. Neither is worth a second read.
                entry.delivery = .nothing
                pumpPastes()
            }
        }
    }

    /// Writes every paste at the head of the queue that is ready, stopping at
    /// one still reading or waiting on its prompt.
    private func pumpPastes() {
        // The shell starts on the pane's first allocation, so a paste can be
        // ready before there is anything to write it to. It waits; the close
        // watch, which runs while anything is queued, pumps again once the
        // shell is there, or drops it if the pane closes or its shell fails
        // to start first.
        guard !isPaneLive || pane.session != nil else { return updateCloseWatch() }
        while let head = pasteQueue.first, let delivery = head.delivery, !head.isAsking {
            switch delivery {
            case .text(let text, let guarded):
                if guarded, pasteProtection, TerminalPaste.pasteNeedsConfirmation(text) {
                    head.isAsking = true
                    prompts.ask(PaneClipboardPrompt(kind: .unsafePaste, contents: text) { [weak self, weak head] approved in
                        guard let self, let head else { return }
                        if approved, isPaneLive { pane.paste(text) }
                        pasteQueue.removeAll { $0 === head }
                        pumpPastes()
                    })
                    updateCloseWatch()
                    return
                }
                if isPaneLive { pane.paste(text) }
            case .controlV:
                if isPaneLive { pane.commitText("\u{16}") }
            case .nothing:
                break
            }
            pasteQueue.removeFirst()
        }
        updateCloseWatch()
    }

    // MARK: - Drops

    /// A drag released over the pane. Files insert their paths, quoted for
    /// the shell and separated by spaces, with a trailing space so the next
    /// word starts clean — the macOS `performDragOperation`, which sends them
    /// as a paste: image-aware TUIs only inspect dropped paths when bracketed
    /// paste identifies the payload as one event. Being the user's own
    /// deliberate act on paths it can see, it is not paste-protected. Text
    /// dragged from another app is pasted like the clipboard, protection
    /// included; macOS accepts only files.
    private func drop(_ value: UnsafePointer<GValue>?) -> Bool {
        guard isPaneLive, let value else { return false }
        let entry = QueuedPaste()
        if terminal_value_holds(value, terminal_type_file_list()) != 0 {
            guard let list = terminal_value_dup_file_paths(value, nil) else { return false }
            var paths: [String] = []
            var index = 0
            while let path = list[index] {
                paths.append(String(cString: path))
                index += 1
            }
            g_strfreev(list)
            guard !paths.isEmpty else { return false }
            entry.delivery = .text(PaneClipboardPolicy.shellWords(for: paths) + " ", guarded: false)
        } else if terminal_value_holds(value, terminal_type_string()) != 0,
                  let text = g_value_get_string(value).map({ String(cString: $0) }), !text.isEmpty {
            entry.delivery = .text(text, guarded: true)
        } else {
            return false
        }
        gtk_widget_grab_focus(pane.drawingArea)
        pasteQueue.append(entry)
        pumpPastes()
        return true
    }

    // MARK: - OSC 52 read

    /// A program asks to read the clipboard. Always asked about, showing the
    /// clipboard as it is now; approving sends exactly what was shown.
    /// Answered exactly once whatever happens: refused when the pane has no
    /// window, when the dialog is dismissed or destroyed, and when the pane
    /// closes or detaches first.
    private func programRead(_ request: TerminalPaneClipboardRequest) {
        let answer = ProgramReadAnswer(request) { [weak self] answer, approved in
            guard let self else { return }
            programReads.removeAll { $0 === answer }
            onProgramReadAnswered?(approved)
        }
        guard isPaneLive, let clipboard else { return answer.send(contents: "", approved: false) }
        // The bridge keeps 16 requests and drops the oldest for a 17th, after
        // which nothing can answer it. The oldest goes here too, refused at
        // once — its read, its waiting prompt or the dialog on screen — so no
        // prompt asks about a request already dropped, and a program asking
        // faster than anyone can answer holds 16 reads and prompts at most.
        programReads.append(answer)
        if programReads.count > Self.programReadLimit { refuse(programReads[0]) }
        answer.read = read(.text, from: clipboard) { [weak self, weak answer] result in
            guard let self, let answer, answer.isOpen else { return }
            guard isPaneLive else { return answer.send(contents: "", approved: false) }
            // An empty or unreadable clipboard is still asked about, with
            // nothing to show — macOS reads `pasteboardString ?? ""`.
            var contents = ""
            if case .text(let text) = result { contents = text }
            let prompt = PaneClipboardPrompt(kind: .programRead, contents: contents) { [weak answer] approved in
                answer?.send(contents: contents, approved: approved)
            }
            answer.prompt = prompt
            prompts.ask(prompt)
            updateCloseWatch()
        }
    }

    /// The bridge's limit on open requests: `pending_clipboard` in the
    /// bridge's `lib.rs`.
    static let programReadLimit = 16

    /// Refuses one program read wherever it has got to.
    private func refuse(_ answer: ProgramReadAnswer) {
        if let prompt = answer.prompt { prompts.refuse(prompt) }
        answer.send(contents: "", approved: false)
        // Its completion finds the answer sent and asks nothing.
        answer.read?.cancel()
    }

    /// Makes `TerminalPaneClipboardRequest`'s exactly-once rule structural.
    private final class ProgramReadAnswer {
        private var request: TerminalPaneClipboardRequest?
        private let observer: @MainActor (ProgramReadAnswer, Bool) -> Void
        /// The clipboard read the prompt waits on.
        var read: PaneClipboardRead?
        /// The prompt, once the read has finished.
        weak var prompt: PaneClipboardPrompt?

        var isOpen: Bool { request != nil }

        init(
            _ request: TerminalPaneClipboardRequest,
            observer: @escaping @MainActor (ProgramReadAnswer, Bool) -> Void
        ) {
            self.request = request
            self.observer = observer
        }

        func send(contents: String, approved: Bool) {
            guard let request else { return }
            self.request = nil
            request.resolve(contents: approved ? contents : "", approved: approved)
            observer(self, approved)
        }
    }

    // MARK: - Reads and the pane closing

    @discardableResult
    private func read(
        _ kind: PaneClipboardRead.Kind, from selection: OpaquePointer,
        completion: @escaping @MainActor (PaneClipboardRead.Result) -> Void
    ) -> PaneClipboardRead {
        var started: PaneClipboardRead?
        let read = PaneClipboardRead(clipboard: selection, kind: kind, timeout: readTimeout) { [weak self] result in
            guard let self else { return }
            reads.removeAll { $0 === started }
            if result == .timedOut { onReadTimedOut?() }
            completion(result)
            updateCloseWatch()
        }
        started = read
        reads.append(read)
        updateCloseWatch()
        return read
    }

    /// While anything waits — a read, a paste, a prompt — the pane is checked
    /// every 200 ms, so a pane that closes or whose shell exits refuses what
    /// was waiting rather than leaving a program's read open or a dialog
    /// asking about a pane that is gone, and a paste that arrived before the
    /// shell started is written once it has. The pane has no close notification
    /// of its own; its window being destroyed takes the dialog with it, which
    /// refuses through the dialog's `destroy`, but `close()` alone does not.
    private func updateCloseWatch() {
        let isBusy = !reads.isEmpty || !pasteQueue.isEmpty || prompts.isBusy
        guard isBusy else {
            closeWatch?.cancel()
            closeWatch = nil
            return
        }
        guard closeWatch == nil else { return }
        closeWatch = GLibTimeout(milliseconds: 200) { [weak self] in
            guard let self else { return false }
            guard !isPaneLive else {
                if pane.session != nil, !pasteQueue.isEmpty { pumpPastes() }
                // Pumping may have emptied the queue and ended the watch.
                return closeWatch != nil
            }
            closeWatch = nil
            abandonPending()
            return false
        }
    }

    /// Ends everything in flight: reads finish as cancelled (which refuses
    /// the program reads waiting on them), queued pastes are dropped, and
    /// every prompt is refused and its dialog closed.
    private func abandonPending() {
        // First, so a refused paste prompt's completion finds nothing left
        // to write.
        pasteQueue.removeAll()
        let inFlight = reads
        reads.removeAll()
        inFlight.forEach { $0.cancel() }
        prompts.refuseAll()
        closeWatch?.cancel()
        closeWatch = nil
    }

    // MARK: - What a selection offers

    /// From the formats the owner advertised — for another program's
    /// selection, the X11 targets GDK fetched when ownership changed.
    static func offersFiles(_ selection: OpaquePointer) -> Bool {
        guard let formats = gdk_clipboard_get_formats(selection) else { return false }
        return gdk_content_formats_contain_gtype(formats, terminal_type_file_list()) != 0
            || gdk_content_formats_contain_mime_type(formats, "text/uri-list") != 0
    }

    static func offersImage(_ selection: OpaquePointer) -> Bool {
        guard let formats = gdk_clipboard_get_formats(selection) else { return false }
        if gdk_content_formats_contain_gtype(formats, terminal_type_texture()) != 0 { return true }
        var count = 0
        guard let types = gdk_content_formats_get_mime_types(formats, &count) else { return false }
        return (0..<count).contains { index in
            types[index].map { String(cString: $0).hasPrefix("image/") } ?? false
        }
    }

    /// Whether some format converts to text: what GDK's deserializers can
    /// turn into a string, not just a literal `text/plain`.
    static func offersText(_ selection: OpaquePointer) -> Bool {
        guard let formats = gdk_clipboard_get_formats(selection),
              let convertible = gdk_content_formats_union_deserialize_gtypes(gdk_content_formats_ref(formats))
        else { return false }
        defer { gdk_content_formats_unref(convertible) }
        return gdk_content_formats_contain_gtype(convertible, terminal_type_string()) != 0
    }

    /// What enables Paste: text, files, or an image to send Ctrl-V for —
    /// the macOS `validateUserInterfaceItem`.
    var canPaste: Bool {
        guard let clipboard else { return false }
        return Self.offersText(clipboard) || Self.offersFiles(clipboard) || Self.offersImage(clipboard)
    }
}

/// Owns one GObject reference and gives it back when it goes — the pane's
/// own `GObjectReference`. Nonisolated so its deinit, which runs wherever the
/// attachment's last reference is dropped (in practice the main thread),
/// needs no actor hop.
private nonisolated final class GObjectReference: @unchecked Sendable {
    private let object: UnsafeMutableRawPointer

    /// Takes over the reference the caller already owns.
    init(adopting object: UnsafeMutableRawPointer) {
        self.object = object
    }

    deinit {
        g_object_unref(object)
    }
}
