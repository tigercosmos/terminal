//
//  FileSurface.swift
//  TerminalLinux
//
//  Ported from terminal/FileViewerView.swift (`FileViewerView`, the save
//  bar) and terminal/SourceTextEditor.swift (`SourceTextEditor`) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// One file pane: a `GtkSourceView` on the document's buffer — line
/// numbers, the current line, the terminal's font and colours — or the
/// image, or a placeholder saying why there is nothing to edit; above it a
/// bar for a failed or refused save and for a change made on disk; over it
/// the find bar. The macOS `FileViewerView` with its `SourceTextEditor`.
///
/// When the pane comes on screen, gains focus, or its window becomes active
/// — and every two seconds while it stays on screen — the document checks
/// the disk: a clean file follows it, a dirty one shows the bar. macOS
/// re-reads on appearing and on activation only; the poll is new, a `stat`
/// a time, so an agent's edit shows up while the user is looking at it.
///
/// Ownership: the file's tab owns the surface (`FileTab.surface`); the
/// surface owns a reference on `widget`, which the layout re-parents freely,
/// and its find bar. The text and its undo history are the document's
/// (`EditorBuffer`), so nothing here is lost with the surface.
///
/// Threading: main actor.
public final class FileSurface: PaneSurfaceWidget {
    /// A vertical box: the bar, then the overlay with the content and the
    /// find bar. What the split layout parents.
    public let widget: UnsafeMutablePointer<GtkWidget>
    /// The tab this surface draws; weak, since the tab owns the surface.
    public private(set) weak var file: FileTab?
    public let document: FileDocument
    public let buffer: EditorBuffer
    /// The `GtkSourceView`, present whatever the document shows, so the
    /// text page is ready the moment a reload makes the file text.
    public let sourceView: UnsafeMutablePointer<GtkWidget>
    let findBar: EditorFindBar

    public var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    public private(set) var isClosed = false

    /// What the content area is showing, for checks.
    public enum Page: String {
        case text, image, placeholder
    }

    public private(set) var page: Page = .placeholder
    /// The placeholder's reason, while it is shown.
    public private(set) var placeholderText = ""
    /// The bar's sentence, nil while it is hidden.
    public private(set) var barMessage: String?

    private weak var editors: FileEditors?
    private let reference: GObjectReference
    private let stack: UnsafeMutablePointer<GtkWidget>
    private let scrolled: UnsafeMutablePointer<GtkWidget>
    private let picture: UnsafeMutablePointer<GtkWidget>
    private let placeholderLabel: UnsafeMutablePointer<GtkWidget>
    private let placeholder: UnsafeMutablePointer<GtkWidget>
    private let bar: UnsafeMutablePointer<GtkWidget>
    private let barLabel: UnsafeMutablePointer<GtkWidget>
    private let overwriteButton: UnsafeMutablePointer<GtkWidget>
    private let reloadButton: UnsafeMutablePointer<GtkWidget>
    private let keepButton: UnsafeMutablePointer<GtkWidget>
    private var shownImage: Data?
    /// The image being decoded, off the main actor; a newer one wins.
    private var imageRequest: UInt = 0
    private var image: ImageDecoder.Outcome?
    /// Whether the saved selection went into text read from the file: the
    /// document reads off the main actor, so the buffer may be empty when
    /// the surface is made.
    private var hasRestoredSelection = false
    private var poll: GLibTimeout?
    private var stateWrite: GLibTimeout?
    private var hasRestoredScroll = false
    /// The window whose activation is watched. Not owned: the connection
    /// holds this surface weakly and goes with the window, so it is never
    /// disconnected by hand — the pointer only stops a second connection.
    private var watchedWindow: UnsafeMutablePointer<GtkWindow>?
    private var actions: ActionTable?

    init(file: FileTab, editors: FileEditors) {
        self.file = file
        document = file.document
        self.editors = editors
        buffer = editors.buffer(for: file.document)

        sourceView = gtk_source_view_new_with_buffer(buffer.buffer)!
        scrolled = Widgets.scrolled(sourceView, horizontal: GTK_POLICY_AUTOMATIC)
        gtk_widget_set_vexpand(scrolled, 1)
        gtk_widget_set_hexpand(scrolled, 1)

        picture = gtk_picture_new()!
        gtk_picture_set_can_shrink(terminal_gtk_picture(picture), 0)
        gtk_widget_set_halign(picture, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(picture, GTK_ALIGN_CENTER)
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start,
                     gtk_widget_set_margin_end] {
            side(picture, 16)
        }
        let imageScroller = Widgets.scrolled(picture, horizontal: GTK_POLICY_AUTOMATIC)
        // Focusable, so the keyboard can reach a pane with nothing to edit
        // and its editor shortcuts — Find, Save — still say no politely.
        gtk_widget_set_focusable(imageScroller, 1)

        let icon = gtk_image_new_from_icon_name("text-x-generic-symbolic")!
        gtk_image_set_pixel_size(terminal_gtk_image(icon), 28)
        // The file's own icon over the reason it cannot be shown, as macOS.
        FileTypeIconImage.show(path: file.path, size: 28, in: icon)
        gtk_widget_set_opacity(icon, 0.72)
        placeholderLabel = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.caption], xalign: 0.5, wraps: true)
        gtk_label_set_justify(terminal_gtk_label(placeholderLabel), GTK_JUSTIFY_CENTER)
        placeholder = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 8, [icon, placeholderLabel])
        gtk_widget_set_halign(placeholder, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(placeholder, GTK_ALIGN_CENTER)
        gtk_widget_set_focusable(placeholder, 1)

        stack = gtk_stack_new()!
        let gtkStack = terminal_gtk_stack(stack)
        gtk_stack_add_named(gtkStack, scrolled, Page.text.rawValue)
        gtk_stack_add_named(gtkStack, imageScroller, Page.image.rawValue)
        gtk_stack_add_named(gtkStack, placeholder, Page.placeholder.rawValue)
        gtk_widget_set_vexpand(stack, 1)

        findBar = EditorFindBar(buffer: buffer)
        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(terminal_gtk_overlay(overlay), stack)
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), findBar.widget)
        gtk_widget_set_vexpand(overlay, 1)

        let barIcon = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
        barLabel = Widgets.label("", classes: [Self.barLabelClass])
        gtk_widget_set_hexpand(barLabel, 1)
        // Short words, as macOS's link-style buttons; the actions run below.
        overwriteButton = Widgets.button(label: EditorText.overwrite, classes: [CSSClass.flat]) {}
        reloadButton = Widgets.button(label: EditorText.reload, classes: [CSSClass.flat]) {}
        keepButton = Widgets.button(label: EditorText.keepMine, classes: [CSSClass.flat]) {}
        bar = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 6, [barIcon, barLabel, keepButton, reloadButton, overwriteButton],
            classes: [Self.barClass]
        )
        gtk_widget_set_visible(bar, 0)

        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 0, [bar, overlay], classes: [Self.surfaceClass])
        reference = GObjectReference(sinking: UnsafeMutableRawPointer(widget))
        gtk_widget_set_hexpand(widget, 1)
        gtk_widget_set_vexpand(widget, 1)

        configureView()
        connect()
        installCommands()
        restoreSelection()
        document.observe(owner: widget) { [weak self] in self?.render() }
        render()
    }

    // MARK: - The view

    private func configureView() {
        let source = terminal_gtk_source_view(sourceView)
        let text = terminal_gtk_text_view(sourceView)
        gtk_source_view_set_show_line_numbers(source, 1)
        gtk_source_view_set_highlight_current_line(source, 1)
        gtk_source_view_set_auto_indent(source, 1)
        gtk_source_view_set_smart_home_end(source, GTK_SOURCE_SMART_HOME_END_BEFORE)
        gtk_source_view_set_tab_width(source, 4)
        gtk_text_view_set_monospace(text, 1)
        gtk_text_view_set_left_margin(text, 6)
        gtk_text_view_set_top_margin(text, 2)
        gtk_text_view_set_bottom_margin(text, 24)
        Widgets.addClasses(sourceView, [EditorFontStyle.viewClass])
        Widgets.setAccessibleLabel(sourceView, UntrustedText.singleLine(document.name))

        // Pane splits in the editor's own context menu, as macOS appends them.
        let menu = Menus.make([.section([
            .action(EditorText.splitRight, "editor.split-right"),
            .action(EditorText.splitDown, "editor.split-down"),
        ])])
        gtk_text_view_set_extra_menu(text, terminal_g_menu_model(UnsafeMutableRawPointer(menu)))
        g_object_unref(UnsafeMutableRawPointer(menu))
        applySettings()
    }

    /// Wrapping and editability: the setting, unless the file's lines are too
    /// long to wrap (`FileDocument.longLineThreshold`) or it cannot be saved.
    func applySettings() {
        let text = terminal_gtk_text_view(sourceView)
        let wraps = (editors?.wrapLines ?? false) && !document.hasLongLines
        gtk_text_view_set_wrap_mode(text, wraps ? GTK_WRAP_WORD_CHAR : GTK_WRAP_NONE)
        // Not while the document is still being read: a keystroke into the
        // empty buffer would be lost to the text that lands.
        let editable = !document.isReadOnly && document.content == .text
        gtk_text_view_set_editable(text, editable ? 1 : 0)
        gtk_text_view_set_cursor_visible(text, 1)
        findBar.isEditable = editable
    }

    private func connect() {
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") { [weak self] in self?.focusMoved(in: true) }
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in self?.focusMoved(in: false) }
        gtk_widget_add_controller(widget, focus)

        GObjectSignal.connect(widget, "map") { [weak self] in self?.mapped() }
        GObjectSignal.connect(widget, "unmap") { [weak self] in self?.unmapped() }

        GObjectSignal.connect(overwriteButton, "clicked") { [weak self] in self?.overwrite() }
        GObjectSignal.connect(reloadButton, "clicked") { [weak self] in self?.reload() }
        GObjectSignal.connect(keepButton, "clicked") { [weak self] in self?.document.keepChanges() }

        findBar.onRevealSelection = { [weak self] in self?.revealCursor() }
        findBar.onReturnFocus = { [weak self] in self?.focus() }
        buffer.onReload = { [weak self] in
            guard let self else { return }
            applySettings()
            render()
            // The first read landed: the saved place goes into its text.
            restoreSelection()
            restoreScrollIfReady()
        }

        // The cursor and the scroll position go back to the tab, for the
        // snapshot, once they settle.
        GObjectSignal.onNotify(UnsafeMutableRawPointer(buffer.buffer), property: "cursor-position") { [weak self] in
            self?.scheduleStateWrite()
        }
        if let vertical = gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(scrolled)) {
            GObjectSignal.connect(UnsafeMutableRawPointer(vertical), "value-changed") { [weak self] in
                self?.scheduleStateWrite()
            }
        }
    }

    /// The editor-scope commands of `Command.all` — Save, Find, Find and
    /// Replace, Find Next and Previous — on this pane alone, so their plain
    /// keys never reach a terminal; and the context menu's splits.
    private func installCommands() {
        var commands = Command.commands(in: .editor).compactMap { command -> ActionCommand? in
            let run: @MainActor () -> Void
            switch command.id {
            case .save: run = { [weak self] in self?.save() }
            case .editorFind: run = { [weak self] in self?.perform(.show) }
            case .editorFindAndReplace: run = { [weak self] in self?.perform(.replace) }
            case .editorFindNext: run = { [weak self] in self?.perform(.next) }
            case .editorFindPrevious: run = { [weak self] in self?.perform(.previous) }
            default: return nil
            }
            return ActionCommand(name: command.name, accels: command.accelerators, run: run)
        }
        commands.append(ActionCommand(name: "split-right") { [weak self] in self?.report(.requestedSplit(.right)) })
        commands.append(ActionCommand(name: "split-down") { [weak self] in self?.report(.requestedSplit(.bottom)) })
        actions = ActionTable.installLocal(commands, on: widget, prefix: "editor")
    }

    // MARK: - Following the document

    private func render() {
        guard !isClosed else { return }
        switch document.content {
        case .text:
            show(.text)
        case .image(let data):
            if shownImage != data {
                shownImage = data
                decode(data)
            }
            switch image {
            case nil:
                // Still decoding: as blank as a text file still being read.
                showPlaceholder("")
            case .image:
                show(.image)
            case .tooLarge:
                showPlaceholder(FileDocument.tooLargeMessage)
            case .undecodable:
                // macOS falls through to the text checks when `NSImage`
                // refuses the bytes, and lands on "Binary file".
                showPlaceholder(EditorText.binaryFile)
            }
        case .unavailable(let reason):
            showPlaceholder(reason)
        case .notLoaded:
            showPlaceholder("")
        }
        renderBar()
        applySettings()
        Widgets.setAccessibleLabel(sourceView, UntrustedText.singleLine(document.name))
    }

    private func show(_ newPage: Page) {
        // The keyboard follows the page: a pane focused while its file was
        // still being read had it on the placeholder, which goes away.
        let movesFocus = newPage != page && containsFocus
        page = newPage
        gtk_stack_set_visible_child_name(terminal_gtk_stack(stack), newPage.rawValue)
        if movesFocus { focus() }
    }

    /// Whether the window's focus is in this pane, active window or not.
    private var containsFocus: Bool { Widgets.containsFocus(widget) }

    private func showPlaceholder(_ reason: String) {
        placeholderText = reason
        gtk_label_set_text(terminal_gtk_label(placeholderLabel), reason)
        show(.placeholder)
    }

    /// One bar, the most pressing state first: a refused save, an outside
    /// change under unsaved edits, a failed save, then the quieter notes.
    private func renderBar() {
        var message: String?
        var buttons: [UnsafeMutablePointer<GtkWidget>] = []
        if document.saveConflict {
            message = document.saveError
            buttons = [reloadButton, overwriteButton]
        } else if document.changedOnDisk {
            message = document.isDeletedOnDisk ? FileDocument.deletedOnDiskMessage : EditorText.changedOnDiskWhileDirty
            buttons = [keepButton, reloadButton, overwriteButton]
        } else if let error = document.saveError {
            // A conflict reads as a full sentence already; only a raw failure
            // needs the explanatory prefix.
            message = EditorText.couldNotSave(error)
        } else if document.isSaving {
            message = FileDocument.savingMessage
        } else if document.isDisconnected, document.content == .text {
            message = FileDocument.connectionLostMessage(host: document.location.remoteHost ?? "")
        } else if let backup = document.remoteLeftoverBackup {
            // Above the quieter notes: the file itself may be half-written.
            message = FileDocument.leftoverBackupMessage(backup)
        } else if page == .text, !document.isWritable, document.location.canSave {
            message = EditorText.readOnly
        } else if page == .text, document.hasLongLines {
            message = EditorText.longLines
        }
        barMessage = message
        gtk_label_set_text(terminal_gtk_label(barLabel), message ?? "")
        // The whole sentence on hover: the bar is one line, and a long
        // message — a path on a host — would otherwise end in "…".
        gtk_widget_set_tooltip_text(barLabel, message)
        for button in [keepButton, reloadButton, overwriteButton] {
            gtk_widget_set_visible(button, buttons.contains(button) ? 1 : 0)
        }
        gtk_widget_set_visible(bar, message == nil ? 0 : 1)
    }

    // MARK: - Actions

    /// Saves, unless the file changed on disk — then the bar asks. Returns
    /// whether the text is on disk.
    @discardableResult
    public func save() -> Bool {
        buffer.refreshDirtyState()
        let saved = document.save()
        render()
        return saved
    }

    func overwrite() {
        buffer.refreshDirtyState()
        document.saveOverwritingChanges()
        render()
    }

    func reload() {
        document.discardChangesAndReload()
        render()
    }

    /// Runs a Find action, as the macOS `performFindAction` translates them
    /// for `NSTextFinder`. Find seeds the field with a one-line selection,
    /// which also stands in for Use Selection for Find, as the terminal's
    /// Find does on Linux.
    public func perform(_ action: FindAction) {
        guard !isClosed, page == .text else { return }
        findBar.perform(action)
    }

    /// Scrolls the cursor into view, the least distance that shows it —
    /// measured against the line's real position, after GTK has laid it
    /// out. GTK 4.6's own `scroll_to_mark` and `scroll_mark_onscreen`,
    /// called before the view has validated its lines (a find typed right
    /// after the pane opened), left the view drawing lines from the end of
    /// the file at the top while its adjustment still read 0.
    private func revealCursor() {
        GLibTimeout.once(after: 0) { [weak self] in
            guard let self, !isClosed, gtk_widget_get_mapped(sourceView) != 0 else { return }
            let text = terminal_gtk_text_view(sourceView)
            var iter = GtkTextIter()
            gtk_text_buffer_get_iter_at_mark(buffer.textBuffer, &iter, gtk_text_buffer_get_insert(buffer.textBuffer))
            var cursor = GdkRectangle()
            gtk_text_view_get_iter_location(text, &iter, &cursor)
            var visible = GdkRectangle()
            gtk_text_view_get_visible_rect(text, &visible)
            let window = terminal_gtk_scrolled_window(scrolled)
            if let vertical = gtk_scrolled_window_get_vadjustment(window) {
                let margin = Double(min(visible.height / 4, cursor.height * 3))
                if cursor.y < visible.y {
                    gtk_adjustment_set_value(vertical, Double(cursor.y) - margin)
                } else if cursor.y + cursor.height > visible.y + visible.height {
                    gtk_adjustment_set_value(vertical, Double(cursor.y + cursor.height) + margin - Double(visible.height))
                }
            }
            if let horizontal = gtk_scrolled_window_get_hadjustment(window) {
                if cursor.x < visible.x {
                    gtk_adjustment_set_value(horizontal, Double(cursor.x) - 24)
                } else if cursor.x > visible.x + visible.width {
                    gtk_adjustment_set_value(horizontal, Double(cursor.x) + 24 - Double(visible.width))
                }
            }
        }
    }

    // MARK: - PaneSurface

    public var hasFocus: Bool {
        guard !isClosed, let root = gtk_widget_get_root(widget),
              gtk_window_is_active(terminal_gtk_window(UnsafeMutableRawPointer(root))) != 0 else { return false }
        return Widgets.containsFocus(widget, root: root)
    }

    public func focus() {
        guard !isClosed else { return }
        switch page {
        case .text: gtk_widget_grab_focus(sourceView)
        case .image: gtk_widget_grab_focus(gtk_stack_get_visible_child(terminal_gtk_stack(stack)))
        case .placeholder: gtk_widget_grab_focus(placeholder)
        }
    }

    /// Stops watching the disk and drops the find highlights. The text stays
    /// with the document, which the closing tab takes with it.
    public func close() {
        guard !isClosed else { return }
        writeEditorState()
        isClosed = true
        findBar.dismiss()
        poll?.cancel()
        poll = nil
        stateWrite?.cancel()
        editors?.surfaceClosed(self)
    }

    private func report(_ event: PaneSurfaceEvent) {
        guard !isClosed else { return }
        eventHandler?(event)
    }

    /// Focus entering takes the pane's tab and project with it, on the next
    /// turn: the model may move this very widget in answer. It is also when
    /// macOS re-reads a clean file (`becomeFirstResponder` follows
    /// `onAppear`).
    private func focusMoved(in entered: Bool) {
        if entered { document.reloadIfChangedOnDisk() }
        DispatchQueue.main.async { [weak self] in self?.report(.focusChanged(entered)) }
    }

    // MARK: - On screen

    private func mapped() {
        guard !isClosed else { return }
        document.reloadFromDiskIfClean()
        watchWindow()
        poll?.cancel()
        poll = GLibTimeout(milliseconds: 2000) { [weak self] in
            guard let self, !isClosed else { return false }
            if isWindowActive { document.reloadIfChangedOnDisk() }
            return true
        }
        restoreScrollIfReady()
    }

    private func unmapped() {
        poll?.cancel()
        poll = nil
        writeEditorState()
    }

    private var isWindowActive: Bool {
        guard let root = gtk_widget_get_root(widget) else { return false }
        return gtk_window_is_active(terminal_gtk_window(UnsafeMutableRawPointer(root))) != 0
    }

    /// The window becoming active is macOS's `didBecomeActive` and
    /// `didBecomeKey`: back from another app, a clean file is re-read.
    private func watchWindow() {
        guard let root = gtk_widget_get_root(widget) else { return }
        let window = terminal_gtk_window(UnsafeMutableRawPointer(root))
        guard window != watchedWindow else { return }
        watchedWindow = window
        GObjectSignal.onNotify(UnsafeMutableRawPointer(root), property: "is-active") { [weak self] in
            guard let self, !isClosed, gtk_widget_get_mapped(widget) != 0, isWindowActive else { return }
            document.reloadFromDiskIfClean()
        }
    }

    // MARK: - Editor state

    /// The saved selection, for a buffer just made: a buffer another view
    /// already holds keeps its own cursor.
    private func restoreSelection() {
        guard !hasRestoredSelection, document.content == .text else { return }
        hasRestoredSelection = true
        guard buffer.insertOffset == 0, buffer.selection.end == 0,
              let state = file?.editorState, let location = state.selectionLocation else { return }
        buffer.restoreSelection(location: location, length: state.selectionLength ?? 0)
    }

    /// Once, when the pane is on screen with its text in it.
    private func restoreScrollIfReady() {
        guard !hasRestoredScroll, page == .text, gtk_widget_get_mapped(widget) != 0 else { return }
        hasRestoredScroll = true
        restoreScroll()
    }

    /// The saved scroll offset, once the view has a size to scroll in. GTK
    /// measures lines lazily, so an offset past what it has measured yet is
    /// clamped; the cursor is scrolled into view then instead.
    private func restoreScroll() {
        guard let state = file?.editorState, state.scrollX != nil || state.scrollY != nil else { return }
        GLibTimeout.once(after: 0) { [weak self] in
            guard let self, !isClosed else { return }
            let window = terminal_gtk_scrolled_window(scrolled)
            if let y = state.scrollY, let vertical = gtk_scrolled_window_get_vadjustment(window) {
                gtk_adjustment_set_value(vertical, y)
                if gtk_adjustment_get_value(vertical) + 1 < y { revealCursor() }
            }
            if let x = state.scrollX, let horizontal = gtk_scrolled_window_get_hadjustment(window) {
                gtk_adjustment_set_value(horizontal, x)
            }
        }
    }

    private func scheduleStateWrite() {
        guard !isClosed, stateWrite == nil, gtk_widget_get_mapped(widget) != 0 else { return }
        stateWrite = GLibTimeout.once(after: 500) { [weak self] in
            self?.stateWrite = nil
            self?.writeEditorState()
        }
    }

    /// Writes the cursor and scroll back to the tab — only when they moved,
    /// since every write schedules an autosave.
    func writeEditorState() {
        guard !isClosed, page == .text, let file, let selection = buffer.savedSelection else { return }
        let window = terminal_gtk_scrolled_window(scrolled)
        var state = file.editorState ?? EditorState()
        state.selectionLocation = selection.location
        state.selectionLength = selection.length
        if gtk_widget_get_mapped(widget) != 0 {
            state.scrollX = gtk_scrolled_window_get_hadjustment(window).map { gtk_adjustment_get_value($0) }
            state.scrollY = gtk_scrolled_window_get_vadjustment(window).map { gtk_adjustment_get_value($0) }
        }
        if state != file.editorState { file.editorState = state }
    }

    // MARK: - Images

    /// Decodes `data` off the main actor and shows it when it lands —
    /// unless the pane moved on to other bytes meanwhile.
    private func decode(_ data: Data) {
        imageRequest &+= 1
        let request = imageRequest
        image = nil
        gtk_picture_set_paintable(terminal_gtk_picture(picture), nil)
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { ImageDecoder.decode(data) }.value
            guard let self, !isClosed, imageRequest == request else { return }
            if case .image(let pixbuf) = outcome, let texture = gdk_texture_new_for_pixbuf(pixbuf.pixbuf) {
                gtk_picture_set_paintable(terminal_gtk_picture(picture), texture)
                g_object_unref(UnsafeMutableRawPointer(texture))
            }
            image = outcome
            render()
        }
    }

    /// Whether the image shown decoded, for checks: nil while decoding.
    var imageOutcome: ImageDecoder.Outcome? { image }

    // MARK: - Style

    private static let surfaceClass = "terminal-editor-surface"
    private static let barClass = "terminal-editor-bar"
    private static let barLabelClass = "terminal-editor-bar-label"

    /// macOS's save bar: small, amber text on a faint band.
    static let css = """
        .terminal-editor-bar { padding: 2px 8px 2px 12px; background-color: alpha(@view_fg_color, 0.04); }
        .terminal-editor-bar image, .terminal-editor-bar-label { color: @warning_color; }
        .terminal-editor-bar-label { font-size: 0.9em; }
        .terminal-editor-bar button { min-height: 22px; padding: 0 6px; font-size: 0.9em; }
        """
}
