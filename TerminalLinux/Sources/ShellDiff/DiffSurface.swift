//
//  DiffSurface.swift
//  TerminalLinux
//
//  The behaviour of terminal/CompareDiffView.swift (`CompareDiffView`,
//  `CompareColumnsView`, `CompareColumnsCoordinator`) at c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// A comparison as a pane: a header naming both sides, the save and notice
/// bars, then the two columns — the target on the left, read-only; the
/// file on the right, editable where it is a local working-tree file.
///
/// The two columns scroll as one: their vertical adjustments are kept at
/// one value (`DiffScroll`), so a scrollbar drag, a wheel or a kinetic swipe
/// in either moves both. That needs both columns to be exactly as tall,
/// which the alignment guarantees (see `DiffLayout`, `DiffColumn`).
/// Horizontal scrolling stays per column, as on macOS.
///
/// The right column re-aligns 200 ms after the last edit, off the main
/// thread; the caret line's blame appears at the end of the line 250 ms after
/// the caret settles, and the line under the pointer's blame is the tooltip
/// (350 ms) — macOS's timings.
///
/// Where this departs from macOS on purpose:
/// - Ctrl+S saves a Git panel diff's edits too; macOS could not save them.
/// - Changed characters inside a changed line are highlighted, and the
///   header has previous/next change buttons. macOS has neither.
/// - The column names sit in a header paned of their own, kept over the
///   columns' divider, so each name stays above its column wherever the
///   divider is dragged; macOS splits the header in fixed halves.
/// - The right column is the same document — text, undo, dirty mark — as an
///   editor tab on the file; macOS gives each its own, so saving one and
///   overwriting from the other's bar lost work.
/// - Find has the editor's bar on each column: find in the left, find and
///   replace in the right. macOS's find bar acts on the right column only.
///
/// The right column's text: in the app, the document's own buffer — the
/// editor's, shared with every editor tab on the file (`DiffEditorLink`) —
/// which the column mirrors edit by edit (`BufferMirror`), so an editor tab
/// and a diff of one file are one text, one undo history and one dirty mark.
/// Without the editor (the diff's own tests), the column's buffer is the
/// document's text itself, as on macOS.
///
/// Ownership: the surface holds a reference on `widget` for its whole life,
/// since the split layout unparents and re-parents it; the model holds the
/// surface (`CompareTab.surface`). Signal closures capture the surface
/// weakly. `close()` stops its timers and the mirror, and — without one —
/// hands the document its text back.
///
/// Threading: main actor.
public final class DiffSurface: PaneSurfaceWidget {
    public let compare: CompareTab
    public var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    public let widget: UnsafeMutablePointer<GtkWidget>

    /// The font and colours; set by the factory whenever the app's change.
    public var appearance: DiffAppearance {
        didSet {
            guard appearance != oldValue else { return }
            applyAppearance()
        }
    }

    /// `AppSettings.compareLineBlame`: the caret line's end-of-line blame.
    public var showsLineBlame: Bool {
        didSet {
            guard showsLineBlame != oldValue else { return }
            if showsLineBlame { scheduleBlame() } else { hideBlame() }
        }
    }

    /// The alignment on screen, nil before the first.
    public private(set) var layout: DiffLayout?

    let oldColumn: DiffColumn
    let newColumn: DiffColumn
    /// The right column following the document's shared buffer; nil when
    /// the column's buffer is the document's text itself.
    private(set) var mirror: BufferMirror?
    /// Keeps the columns' vertical positions together.
    private(set) var scrollSync: DiffScroll!
    /// Each column's find bar, when the app provided the editor's.
    private(set) var oldFindBar: (any DiffFindBar)?
    private(set) var newFindBar: (any DiffFindBar)?
    /// Which column Find acts on: the one last focused, the right at first.
    private(set) var findsInNewColumn = true

    private let header: UnsafeMutablePointer<GtkWidget>
    private let targetTitle: UnsafeMutablePointer<GtkWidget>
    private let targetDetail: UnsafeMutablePointer<GtkWidget>
    private let workingTitle: UnsafeMutablePointer<GtkWidget>
    private let workingDetail: UnsafeMutablePointer<GtkWidget>
    private let dirtyDot: UnsafeMutablePointer<GtkWidget>
    private let previousButton: UnsafeMutablePointer<GtkWidget>
    private let nextButton: UnsafeMutablePointer<GtkWidget>
    private let saveBar: UnsafeMutablePointer<GtkWidget>
    private let saveMessage: UnsafeMutablePointer<GtkWidget>
    private let saveButtons: UnsafeMutablePointer<GtkWidget>
    private let unalignedBar: UnsafeMutablePointer<GtkWidget>
    private let stack: UnsafeMutablePointer<GtkWidget>
    private let placeholderIcon: UnsafeMutablePointer<GtkWidget>
    private let placeholderLabel: UnsafeMutablePointer<GtkWidget>
    private let paned: UnsafeMutablePointer<GtkWidget>
    private let cssProvider: UnsafeMutablePointer<GtkCssProvider>
    private var actions: ActionTable?
    private var undoActions: ActionTable?

    /// What the columns were last loaded from; a change of either is a
    /// different document, and the buffers are refilled.
    private var shownIdentity: ContentIdentity?
    /// Whether the columns got their first text. After it the right column
    /// is never refilled because the left side changed: it may hold edits.
    private var hasFilledColumns = false
    /// Set while the surface itself replaces the buffer text, so that is
    /// not taken for an edit.
    private var isLoadingText = false
    private var isClosed = false

    private var realignTimer: GLibTimeout?
    private var alignGeneration: UInt = 0
    /// The generation `layout` was computed at: anything else means the
    /// text moved on since, and the layout no longer describes it.
    private var layoutGeneration: UInt = 0
    private var blameTimer: GLibTimeout?
    private var blameRequest: UInt = 0
    private var hoverTimer: GLibTimeout?
    private var hoverRequest: UInt = 0
    /// The tooltip text each column has for its hovered line.
    private var hoverCache: [Bool: (line: Int, text: String)] = [:]
    private var hoverPending: [Bool: Int] = [:]

    private var dividerMoved = false
    private var isSettingDivider = false
    private var headerLeads = false
    /// Where this surface last centred the divider, and the paned's
    /// `max-position` then; nil before the first centring.
    private var placedPosition: Int32?
    private var placedMaximum: Int32 = -1
    private var dividerSync: GLibTimeout?
    private var watchedWindow: UnsafeMutablePointer<GtkWidget>?
    private var windowActiveHandler: gulong = 0
    /// Whether the caret was moved since the text loaded; until then "next
    /// change" starts above the first row, so it can land on a change at
    /// the very top.
    private var caretMoved = false

    /// Makes the surface for `compare` and starts reading both sides.
    public init(
        compare: CompareTab, appearance: DiffAppearance = .fallback, showsLineBlame: Bool = true,
        link: DiffEditorLink? = nil
    ) {
        _ = Self.sourceViewReady
        self.compare = compare
        self.appearance = appearance
        self.showsLineBlame = showsLineBlame

        oldColumn = DiffColumn(isEditable: false, accessibleLabel: UntrustedText.singleLine(compare.targetName))
        newColumn = DiffColumn(isEditable: true, accessibleLabel: UntrustedText.singleLine(compare.workingName))

        // Header: each column's name, its detail, and the dirty dot.
        targetTitle = Widgets.label("", classes: [CSSClass.heading])
        gtk_label_set_ellipsize(terminal_gtk_label(targetTitle), PANGO_ELLIPSIZE_START)
        targetDetail = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.monospace, CSSClass.caption])
        workingTitle = Widgets.label("", classes: [CSSClass.heading])
        gtk_label_set_ellipsize(terminal_gtk_label(workingTitle), PANGO_ELLIPSIZE_START)
        workingDetail = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.monospace, CSSClass.caption])
        dirtyDot = Widgets.label("●", classes: [DiffCSS.dirtyDot, CSSClass.warning])
        Widgets.setAccessibleLabel(dirtyDot, DiffText.unsavedChanges)
        let targetBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [targetTitle, targetDetail])
        let workingBox = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [workingTitle, workingDetail, dirtyDot])
        for box in [targetBox, workingBox] {
            gtk_widget_set_hexpand(box, 1)
            gtk_widget_set_margin_start(box, 10)
            gtk_widget_set_margin_end(box, 10)
        }
        previousButton = Widgets.button(
            icon: "go-up-symbolic", tooltip: DiffText.previousChange, accessibleLabel: DiffText.previousChange
        ) {}
        nextButton = Widgets.button(
            icon: "go-down-symbolic", tooltip: DiffText.nextChange, accessibleLabel: DiffText.nextChange
        ) {}
        let workingSide = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 2, [workingBox, previousButton, nextButton])
        // The header is a paned of its own whose divider is bound to the
        // columns', so each column's name stays over its column wherever the
        // divider is — dragged in either place.
        header = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL)!
        let headerPanes = terminal_gtk_paned(header)
        gtk_paned_set_start_child(headerPanes, targetBox)
        gtk_paned_set_end_child(headerPanes, workingSide)
        gtk_paned_set_wide_handle(headerPanes, 0)
        gtk_widget_add_css_class(header, DiffCSS.header)
        gtk_widget_set_size_request(header, -1, 30)

        // The save bar: a failed save, or the file changing under edits.
        saveMessage = Widgets.label("", classes: [CSSClass.warning])
        gtk_widget_set_hexpand(saveMessage, 1)
        saveButtons = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6)
        saveBar = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 6,
            [gtk_image_new_from_icon_name("dialog-warning-symbolic")!, saveMessage, saveButtons],
            classes: [DiffCSS.notice]
        )
        unalignedBar = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 6,
            [gtk_image_new_from_icon_name("dialog-information-symbolic")!,
             Widgets.label(DiffText.unaligned, classes: [CSSClass.dimLabel], wraps: true)],
            classes: [DiffCSS.notice]
        )
        for bar in [saveBar, unalignedBar] {
            gtk_widget_set_margin_start(bar, 12)
            gtk_widget_set_margin_end(bar, 12)
            gtk_widget_set_margin_top(bar, 4)
            gtk_widget_set_margin_bottom(bar, 4)
            gtk_widget_set_visible(bar, 0)
        }

        // The columns, or a placeholder saying why there are none.
        paned = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL)!
        let panes = terminal_gtk_paned(paned)
        gtk_paned_set_start_child(panes, oldColumn.root)
        gtk_paned_set_end_child(panes, newColumn.root)
        gtk_paned_set_shrink_start_child(panes, 0)
        gtk_paned_set_shrink_end_child(panes, 0)
        gtk_paned_set_wide_handle(panes, 0)
        placeholderIcon = gtk_image_new_from_icon_name("text-x-generic-symbolic")!
        gtk_image_set_pixel_size(terminal_gtk_image(placeholderIcon), 32)
        gtk_widget_add_css_class(placeholderIcon, CSSClass.dimLabel)
        placeholderLabel = Widgets.label("", classes: [CSSClass.dimLabel], xalign: 0.5, wraps: true)
        gtk_label_set_justify(terminal_gtk_label(placeholderLabel), GTK_JUSTIFY_CENTER)
        let placeholder = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 8, [placeholderIcon, placeholderLabel])
        gtk_widget_set_valign(placeholder, GTK_ALIGN_CENTER)
        gtk_widget_set_margin_start(placeholder, 24)
        gtk_widget_set_margin_end(placeholder, 24)
        stack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(stack), paned, "columns")
        gtk_stack_add_named(terminal_gtk_stack(stack), placeholder, "placeholder")
        gtk_widget_set_vexpand(stack, 1)

        widget = Widgets.box(
            GTK_ORIENTATION_VERTICAL,
            [header, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, saveBar, unalignedBar, stack],
            classes: [DiffCSS.surface]
        )
        g_object_ref_sink(UnsafeMutableRawPointer(widget))

        cssProvider = gtk_css_provider_new()!
        for view in [oldColumn.view, newColumn.view, oldColumn.root, newColumn.root] {
            Self.addProvider(cssProvider, toTree: view)
        }

        // Both columns at one vertical position.
        scrollSync = DiffScroll(
            left: gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(oldColumn.scrolled)),
            right: gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(newColumn.scrolled))
        )

        // A working-tree file is the editor's document: the column mirrors
        // its buffer — read-only for a remote one, whose editor tab saves
        // it, but the same text: an editor tab on the same file may share
        // the document (`Project.openDocument`), and the column must not
        // take over the document's live text from the editor's buffer. Git
        // snapshots keep their own text; a restored remote one has none.
        if let link, compare.showsWorkingTree, Self.mirrorsEditor(compare.document.location),
           let shared = link.sharedBuffer(compare.document) {
            let sharedText = UnsafeMutableRawPointer(shared).assumingMemoryBound(to: GtkTextBuffer.self)
            isLoadingText = true
            newColumn.setText(BufferMirror.text(of: sharedText))
            isLoadingText = false
            mirror = BufferMirror(shared: sharedText, column: newColumn.buffer)
        }
        oldFindBar = link?.makeFindBar(oldColumn.sourceBuffer)
        newFindBar = link?.makeFindBar(newColumn.sourceBuffer)

        connectSignals()
        installActions()
        installFindBars()
        applyAppearance()
        compare.observe(owner: widget) { [weak self] in self?.render() }
        compare.reload()
    }

    /// Whether a working-tree document at `location` is the editor's, whose
    /// buffer the right column mirrors.
    static func mirrorsEditor(_ location: FileDocument.Location) -> Bool {
        switch location {
        case .local, .remote: true
        case .disconnected, .snapshot: false
        }
    }

    /// GtkSourceView's types and default managers, set up once per process
    /// before the first view; `gtk_source_init` itself also guards against
    /// a second call, so the editor calling it too is harmless.
    private static let sourceViewReady: Void = gtk_source_init()

    deinit {
        MainActor.assumeIsolated {
            realignTimer?.cancel()
            blameTimer?.cancel()
            hoverTimer?.cancel()
            dividerSync?.cancel()
            disconnectWindow()
            mirror?.stop()
            scrollSync?.stop()
        }
        g_object_unref(UnsafeMutableRawPointer(cssProvider))
        g_object_unref(UnsafeMutableRawPointer(widget))
    }

    /// The style context is per widget in GTK 4.6, so the provider goes on
    /// each node whose look it sets: the text views (and with them their
    /// `text` and `gutter` nodes, which inherit nothing from a provider
    /// added to an ancestor) and the overlays holding the labels.
    private static func addProvider(
        _ provider: UnsafeMutablePointer<GtkCssProvider>, toTree root: UnsafeMutablePointer<GtkWidget>
    ) {
        var stack = [root]
        while let widget = stack.popLast() {
            gtk_style_context_add_provider(
                gtk_widget_get_style_context(widget), terminal_gtk_style_provider(provider),
                guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION) + 1
            )
            var child = gtk_widget_get_first_child(widget)
            while let current = child {
                stack.append(current)
                child = gtk_widget_get_next_sibling(current)
            }
        }
    }

    // MARK: - PaneSurface

    public var hasFocus: Bool {
        guard gtk_widget_has_focus(oldColumn.view) != 0 || gtk_widget_has_focus(newColumn.view) != 0,
              let root = gtk_widget_get_root(widget) else { return false }
        let window = UnsafeMutableRawPointer(root).assumingMemoryBound(to: GtkWidget.self)
        return gtk_window_is_active(terminal_gtk_window(window)) != 0
    }

    /// Focus goes to the right column: that is where the editing happens,
    /// and what Find and Save act on.
    public func focus() {
        gtk_widget_grab_focus(newColumn.view)
    }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        realignTimer?.cancel()
        blameTimer?.cancel()
        hoverTimer?.cancel()
        disconnectWindow()
        oldFindBar?.dismiss()
        newFindBar?.dismiss()
        scrollSync.stop()
        if let mirror {
            // The shared buffer keeps the text, for the editor and the
            // document alike.
            mirror.stop()
        } else if hasFilledColumns {
            // The document keeps the buffer's text from here on, so a save
            // or a dirty check after the pane closed still sees the edits.
            if compare.document.content == .text {
                compare.document.setText(newColumn.text)
            }
            compare.document.liveText = nil
            compare.document.onTextReplaced = nil
        }
        eventHandler = nil
    }

    // MARK: - Commands

    /// Saves the right column. Returns whether its text is on disk.
    @discardableResult
    public func save() -> Bool {
        let saved = compare.save()
        actions?.refresh()
        return saved
    }

    /// Scrolls to the change below the caret and puts the caret on it.
    public func goToNextChange() {
        guard waitsForFreshLayout(then: .next), let layout else { return }
        let row = caretMoved ? newColumn.row(ofLine: newColumn.caretLine) : -1
        guard let hunk = layout.hunk(after: row) ?? (caretMoved ? nil : layout.hunks.first) else { return }
        reveal(hunk)
    }

    /// Scrolls to the change above the caret and puts the caret on it.
    public func goToPreviousChange() {
        guard waitsForFreshLayout(then: .previous), let layout,
              let hunk = layout.hunk(before: newColumn.row(ofLine: newColumn.caretLine)) else { return }
        reveal(hunk)
    }

    enum Navigation {
        case next
        case previous
    }

    /// A change key pressed while the alignment on screen describes text
    /// that has changed since — within the 200 ms after an edit — would
    /// jump by the old hunks and rows, to the wrong line. It waits for the
    /// fresh alignment instead, started at once, and runs when that lands.
    /// True when the alignment is fresh and the move can go ahead now.
    private func waitsForFreshLayout(then navigation: Navigation) -> Bool {
        guard layout != nil, layoutGeneration != alignGeneration else { return true }
        pendingNavigation = navigation
        realignNow()
        return false
    }

    /// The change key waiting for a fresh alignment; see
    /// `waitsForFreshLayout(then:)`.
    private(set) var pendingNavigation: Navigation?

    private func reveal(_ hunk: DiffHunk) {
        // The caret goes where the change is in each column — for a pure
        // deletion, onto the line the gap sits above.
        newColumn.placeCaret(atLine: hunk.newLines.lowerBound)
        oldColumn.placeCaret(atLine: hunk.oldLines.lowerBound)
        caretMoved = true
        scroll(toRow: hunk.row)
        updateNavigation()
    }

    /// Puts `row` a quarter of the way down the page.
    private func scroll(toRow row: Int) {
        let adjustment = gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(newColumn.scrolled))
        let page = gtk_adjustment_get_page_size(adjustment)
        let upper = gtk_adjustment_get_upper(adjustment)
        // The adjustment counts the top margin; buffer coordinates do not.
        let target = Double(DiffColumn.margin + newColumn.rowTop(row)) - page / 4
        gtk_adjustment_set_value(adjustment, max(0, min(target, upper - page)))
    }

    private func installActions() {
        func keys(_ id: CommandID) -> [String] { Command.named(id)?.accelerators ?? [] }
        // An edit since the alignment may have made a change the stale
        // layout does not list: the keys stay live and wait for the fresh
        // one (`waitsForFreshLayout`).
        let hasChanges: @MainActor () -> Bool = { [weak self] in
            guard let self, let layout else { return false }
            return !layout.hunks.isEmpty || layoutGeneration != alignGeneration
        }
        // Captured, ahead of the focused column: GtkTextView binds F7 to
        // its own caret toggle, so in the bubble phase Next Change never
        // arrived.
        actions = ActionTable.installLocal([
            ActionCommand(
                name: CommandID.save.rawValue, accels: keys(.save),
                isEnabled: { [weak self] in self.map { $0.compare.isEditable && $0.compare.isDirty } ?? false },
                run: { [weak self] in self?.save() }
            ),
            // The header's buttons name these actions, so a button and its
            // key (`Command.all`: F7, Shift+F7) are one thing, greyed together.
            ActionCommand(
                name: CommandID.nextChange.rawValue, accels: keys(.nextChange), isEnabled: hasChanges,
                run: { [weak self] in self?.goToNextChange() }
            ),
            ActionCommand(
                name: CommandID.previousChange.rawValue, accels: keys(.previousChange), isEnabled: hasChanges,
                run: { [weak self] in self?.goToPreviousChange() }
            ),
        ] + findCommands(), on: widget, prefix: Self.actionPrefix, phase: GTK_PHASE_CAPTURE)
        if mirror != nil {
            // The column keeps no history of its own; its undo keys act on
            // the shared buffer's, ahead of the text view's own bindings.
            undoActions = ActionTable.installLocal([
                // Only where the column takes edits: a read-only remote one
                // would otherwise undo the editor tab's typing.
                ActionCommand(name: "undo", accels: ["<Control>z"]) { [weak self] in
                    guard let self, compare.isEditable else { return }
                    mirror?.undo()
                },
                ActionCommand(name: "redo", accels: ["<Control><Shift>z", "<Control>y"]) { [weak self] in
                    guard let self, compare.isEditable else { return }
                    mirror?.redo()
                },
            ], on: newColumn.view, prefix: "diff-undo", phase: GTK_PHASE_CAPTURE)
        }
        gtk_actionable_set_action_name(
            terminal_gtk_actionable(previousButton), "\(Self.actionPrefix).\(CommandID.previousChange.rawValue)"
        )
        gtk_actionable_set_action_name(
            terminal_gtk_actionable(nextButton), "\(Self.actionPrefix).\(CommandID.nextChange.rawValue)"
        )
    }

    /// The local action group's name on `widget`.
    static let actionPrefix = "diff"

    /// The editor-scope Find commands of `Command.all`, on this pane as a
    /// file pane has them, so their keys act here rather than elsewhere.
    private func findCommands() -> [ActionCommand] {
        Command.commands(in: .editor).compactMap { command -> ActionCommand? in
            let action: FindAction
            switch command.id {
            case .editorFind: action = .show
            case .editorFindAndReplace: action = .replace
            case .editorFindNext: action = .next
            case .editorFindPrevious: action = .previous
            default: return nil
            }
            return ActionCommand(
                name: command.name, accels: command.accelerators,
                isEnabled: { [weak self] in self?.newFindBar != nil },
                run: { [weak self] in self?.perform(action) }
            )
        }
    }

    // MARK: - Find

    /// Runs a Find action in the column last focused: find only in the
    /// left, which is read-only; find and replace in the right where it
    /// takes edits. The bar is the editor's own (`DiffEditorLink`). Whether
    /// a bar acted — false without the editor's.
    @discardableResult
    public func perform(_ action: FindAction) -> Bool {
        guard !isClosed, let bar = findsInNewColumn ? newFindBar : oldFindBar else { return false }
        // One bar at a time: the other column's would cover its own text.
        (findsInNewColumn ? oldFindBar : newFindBar)?.dismiss()
        bar.isEditable = findsInNewColumn && compare.isEditable
        bar.perform(action)
        return true
    }

    private func installFindBars() {
        for (bar, column) in [(oldFindBar, oldColumn), (newFindBar, newColumn)] {
            guard let bar else { continue }
            gtk_overlay_add_overlay(terminal_gtk_overlay(column.root), bar.widget)
            bar.isEditable = false
            bar.onRevealSelection = { [weak column] in column?.revealCaret() }
            bar.onReturnFocus = { [weak column] in
                if let column { gtk_widget_grab_focus(column.view) }
            }
        }
    }

    // MARK: - Signals

    private func connectSignals() {
        GObjectSignal.connect(newColumn.buffer, "changed") { [weak self] in self?.textChanged() }
        // Find follows the column the user was last in.
        for (column, isNew) in [(oldColumn, false), (newColumn, true)] {
            let focus = gtk_event_controller_focus_new()!
            GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") { [weak self] in
                self?.findsInNewColumn = isNew
            }
            gtk_widget_add_controller(column.view, focus)
        }
        GObjectSignal.onNotify(newColumn.buffer, property: "cursor-position") { [weak self] in
            guard let self, !isLoadingText else { return }
            caretMoved = true
            newColumn.updateCurrentRow()
            scheduleBlame()
        }

        for (column, isNew) in [(oldColumn, false), (newColumn, true)] {
            gtk_widget_set_has_tooltip(column.view, 1)
            GObjectSignal.onQueryTooltip(column.view) { [weak self] x, y, keyboard, tooltip in
                guard let self, !keyboard, let tooltip else { return false }
                return queryTooltip(isNew: isNew, x: x, y: y, tooltip: tooltip)
            }
        }

        // Focus entering the pane makes it the focused pane of its tab.
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") { [weak self] in
            self?.eventHandler?(.focusChanged(true))
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in
            self?.eventHandler?(.focusChanged(false))
        }
        gtk_widget_add_controller(widget, focus)

        // Shown on a screen, the text may take font options the unshown
        // view did not have, and rows a pixel taller or shorter: the gaps
        // are re-sized to what the text now uses.
        GObjectSignal.connect(newColumn.view, "map") { [weak self] in
            GLibTimeout.once(after: 1) { [weak self] in self?.recheckRowHeight() }
        }

        // Coming back to the window re-reads a clean file, as macOS does on
        // app activation: an agent may have written it meanwhile.
        GObjectSignal.connect(widget, "realize") { [weak self] in self?.connectWindow() }
        GObjectSignal.connect(widget, "unrealize") { [weak self] in self?.disconnectWindow() }

        // The divider starts in the middle and stays there until it is
        // dragged — in the columns or in the header, which follow each
        // other. GTK reports these while it allocates the paned, and moving
        // a divider from inside that pass leaves children painted before
        // they are placed, so the work waits for the next main-loop turn.
        GObjectSignal.onNotify(paned, property: "max-position") { [weak self] in self?.scheduleDividerSync() }
        GObjectSignal.onNotify(paned, property: "position") { [weak self] in
            guard let self, !isSettingDivider else { return }
            // GTK moves the divider itself while it lays the paned out —
            // first from the columns' natural widths, then on every resize,
            // when `max-position` changes too. Only a move at an unchanged
            // width, away from where this surface put it, is a drag.
            if let placed = placedPosition, Widgets.intProperty(paned, "max-position") == placedMaximum,
               abs(gtk_paned_get_position(terminal_gtk_paned(paned)) - placed) > 1 {
                dividerMoved = true
            }
            scheduleDividerSync()
        }
        GObjectSignal.onNotify(header, property: "position") { [weak self] in
            guard let self, !isSettingDivider, placedPosition != nil else { return }
            let columns = gtk_paned_get_position(terminal_gtk_paned(paned))
            guard abs(gtk_paned_get_position(terminal_gtk_paned(header)) - columns) > 1 else { return }
            dividerMoved = true
            headerLeads = true
            scheduleDividerSync()
        }
    }

    private func scheduleDividerSync() {
        guard dividerSync == nil else { return }
        dividerSync = GLibTimeout.once(after: 0) { [weak self] in
            guard let self else { return }
            dividerSync = nil
            syncDivider()
        }
    }

    /// Centres the columns' divider until it was moved, and keeps the
    /// header's over it — or the columns' under the header's, when that is
    /// the one being dragged.
    private func syncDivider() {
        let columns = terminal_gtk_paned(paned)
        let headerPanes = terminal_gtk_paned(header)
        isSettingDivider = true
        defer { isSettingDivider = false }
        if !dividerMoved {
            let maximum = Widgets.intProperty(paned, "max-position")
            gtk_paned_set_position(columns, maximum / 2)
            placedMaximum = maximum
            placedPosition = maximum / 2
        } else if headerLeads {
            gtk_paned_set_position(columns, gtk_paned_get_position(headerPanes))
        }
        headerLeads = false
        if gtk_paned_get_position(headerPanes) != gtk_paned_get_position(columns) {
            gtk_paned_set_position(headerPanes, gtk_paned_get_position(columns))
        }
    }

    private func connectWindow() {
        disconnectWindow()
        scrollSync.attachClock(of: widget)
        guard let root = gtk_widget_get_root(widget) else { return }
        let window = UnsafeMutableRawPointer(root).assumingMemoryBound(to: GtkWidget.self)
        watchedWindow = window
        windowActiveHandler = GObjectSignal.onNotify(window, property: "is-active") { [weak self] in
            guard let self, let window = watchedWindow,
                  gtk_window_is_active(terminal_gtk_window(window)) != 0 else { return }
            compare.reloadFromDiskIfClean()
        }
    }

    private func disconnectWindow() {
        scrollSync?.detachClock()
        if let watchedWindow, windowActiveHandler != 0 {
            g_signal_handler_disconnect(UnsafeMutableRawPointer(watchedWindow), windowActiveHandler)
        }
        watchedWindow = nil
        windowActiveHandler = 0
    }

    // MARK: - Rendering

    private struct ContentIdentity: Equatable {
        let baseRevision: UInt
        let reloadRevision: UInt
        let isText: Bool
        let isDeleted: Bool
    }

    private func applyAppearance() {
        let css = appearance.css
        gtk_css_provider_load_from_data(cssProvider, css, -1)
        let path = compare.path
        oldColumn.apply(appearance, path: compare.origPath ?? path)
        newColumn.apply(appearance, path: path)
        // A different font is a different row height: every gap is
        // recomputed against it.
        if layout != nil { realignNow() }
    }

    private func render() {
        guard !isClosed else { return }
        // A branch name and a path are the repository's: shown as they
        // really read (`UntrustedText`).
        gtk_label_set_text(terminal_gtk_label(targetTitle), UntrustedText.singleLine(compare.targetName))
        setDetail(targetDetail, compare.shortOID)
        gtk_widget_set_tooltip_text(targetTitle, DiffText.targetHelp(compare))
        gtk_label_set_text(terminal_gtk_label(workingTitle), UntrustedText.singleLine(compare.workingName))
        setDetail(workingDetail, compare.remoteHost)
        gtk_widget_set_tooltip_text(workingTitle, DiffText.workingHelp(compare))
        gtk_widget_set_visible(dirtyDot, compare.isDirty ? 1 : 0)
        renderSaveBar()
        gtk_widget_set_visible(unalignedBar, compare.isUnaligned ? 1 : 0)
        renderContent()
        newColumn.setEditable(compare.isEditable)
        // The working tree's side is the file under its current name, which
        // a rename changes; the target's side reads a commit and keeps its.
        newColumn.follow(path: compare.path)
        actions?.refresh()
    }

    private func setDetail(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String?) {
        gtk_label_set_text(terminal_gtk_label(label), text ?? "")
        gtk_widget_set_visible(label, (text?.isEmpty ?? true) ? 0 : 1)
    }

    private func renderSaveBar() {
        let document = compare.document
        var child = gtk_widget_get_first_child(saveButtons)
        while let current = child {
            child = gtk_widget_get_next_sibling(current)
            gtk_box_remove(terminal_gtk_box(saveButtons), current)
        }
        let message: String?
        if document.saveConflict || document.changedOnDisk {
            // The editor's choices, in the editor's order: a change noticed
            // before any save can also be kept over, which a refused save
            // has nothing left to offer.
            if document.saveConflict {
                message = document.saveError ?? DiffText.changedOnDisk
            } else {
                message = document.isDeletedOnDisk ? FileDocument.deletedOnDiskMessage : DiffText.changedOnDisk
                appendBarButton(DiffText.keepMine) { $0.compare.document.keepChanges() }
            }
            appendBarButton(DiffText.reload) { $0.compare.document.discardChangesAndReload() }
            appendBarButton(DiffText.overwrite) { $0.compare.document.saveOverwritingChanges() }
        } else if let error = document.saveError {
            message = DiffText.couldNotSave(error)
        } else if compare.isDisconnected, compare.hasLoaded, compare.error == nil, let host = compare.remoteHost {
            // The columns keep what was read; the bar says it is no longer
            // live.
            message = CompareTab.connectionLostMessage(host: host)
        } else {
            message = nil
        }
        gtk_label_set_text(terminal_gtk_label(saveMessage), message ?? "")
        gtk_widget_set_visible(saveBar, message == nil ? 0 : 1)
    }

    private func appendBarButton(_ label: String, _ action: @escaping @MainActor (DiffSurface) -> Void) {
        // The document's change re-renders the bar, a turn later.
        let button = Widgets.button(label: label, classes: [CSSClass.flat]) { [weak self] in
            guard let self else { return }
            action(self)
        }
        gtk_box_append(terminal_gtk_box(saveButtons), button)
    }

    private func renderContent() {
        let stack = terminal_gtk_stack(stack)
        // Still reading: the empty columns stay up, as on macOS, rather
        // than a placeholder flashing for the few milliseconds Git takes.
        if !compare.hasLoaded {
            gtk_stack_set_visible_child_name(stack, "columns")
            return
        }
        if let error = compare.error {
            showPlaceholder(icon: "dialog-warning-symbolic", text: error)
            return
        }
        if let reason = compare.workingUnavailableReason {
            // A file the working tree no longer has is not a reason: that
            // renders target-against-empty, the whole point of opening it.
            showPlaceholder(icon: "text-x-generic-symbolic", text: reason)
            return
        }
        gtk_stack_set_visible_child_name(stack, "columns")
        let identity = ContentIdentity(
            baseRevision: compare.baseRevision, reloadRevision: compare.document.reloadRevision,
            isText: compare.document.content == .text, isDeleted: compare.isDeletedFromWorkingTree
        )
        guard identity != shownIdentity else { return }
        let previous = shownIdentity
        shownIdentity = identity
        if !hasFilledColumns {
            loadColumns()
        } else if previous?.baseRevision != identity.baseRevision {
            // A new read of the left side only. The right column keeps
            // what it has — perhaps unsaved edits — whatever the target
            // now holds; it changes only through the document.
            reloadBase()
        } else {
            showNotices()
        }
    }

    private func showPlaceholder(icon: String, text: String) {
        gtk_image_set_from_icon_name(terminal_gtk_image(placeholderIcon), icon)
        gtk_label_set_text(terminal_gtk_label(placeholderLabel), text)
        gtk_stack_set_visible_child_name(terminal_gtk_stack(stack), "placeholder")
    }

    /// Fills both buffers from the model and aligns them. A fresh read of
    /// either side is a different document, so the alignment starts over.
    private func loadColumns() {
        hasFilledColumns = true
        isLoadingText = true
        oldColumn.setText(compare.baseText)
        if mirror == nil {
            // The document's text as it stands — edits a closed view handed
            // back included, as macOS fills from `file.text` — and from now
            // on the column is that text: read on demand, and replaced
            // synchronously when the document takes new text from disk, so
            // a save in between never sees the old buffer as clean.
            let document = compare.document
            newColumn.setText(document.content == .text ? document.text : "")
            document.liveText = { [weak self] in
                // Main actor: the document reads it only there.
                self?.newColumn.text ?? ""
            }
            document.onTextReplaced = { [weak self] in self?.documentReplacedText() }
            document.refreshDirtyState(characterCount: newColumn.characterCount)
        }
        if mirror != nil {
            // The text came edit by edit from the shared buffer, leaving the
            // caret wherever the last copy did: it starts at the top, as a
            // filled column's does.
            newColumn.placeCaret(atLine: 0)
        }
        isLoadingText = false
        caretMoved = false
        columnsChanged()
    }

    /// The left side was read again; the right keeps its text.
    private func reloadBase() {
        isLoadingText = true
        oldColumn.setText(compare.baseText)
        isLoadingText = false
        columnsChanged()
    }

    /// The document replaced its text from outside the column — a reload,
    /// Reload on the bar, a discard: taken now, not on the next render.
    private func documentReplacedText() {
        guard !isClosed, mirror == nil else { return }
        let document = compare.document
        isLoadingText = true
        newColumn.setText(document.content == .text ? document.savedText : "")
        isLoadingText = false
        document.refreshDirtyState(characterCount: newColumn.characterCount)
        caretMoved = false
        columnsChanged()
    }

    private func columnsChanged() {
        newColumn.setEditable(compare.isEditable)
        showNotices()
        hoverCache = [:]
        oldColumn.showAnnotation(nil, line: 0)
        newColumn.showAnnotation(nil, line: 0)
        realignNow()
        scheduleBlame()
    }

    /// Only one side can be empty against a non-empty other, and that is
    /// exactly the added or deleted case worth naming.
    private func showNotices() {
        let baseIsEmpty = oldColumn.characterCount == 0
        let workingIsEmpty = newColumn.characterCount == 0
        oldColumn.showNotice(baseIsEmpty && !workingIsEmpty ? DiffText.notInTarget(compare.targetName) : nil)
        newColumn.showNotice(
            compare.isDeletedFromWorkingTree || (workingIsEmpty && !baseIsEmpty) ? DiffText.deletedFromWorkingTree : nil
        )
    }

    // MARK: - Editing and alignment

    private func textChanged() {
        guard !isClosed else { return }
        // Whatever alignment is out was computed for the old text.
        alignGeneration &+= 1
        guard !isLoadingText else { return }
        if mirror == nil {
            compare.document.noteEdited()
            compare.document.refreshDirtyState(characterCount: newColumn.characterCount)
        }
        // With a mirror the shared buffer's own tracking has seen the edit.
        // A change key pressed before the edit now refers to text that is
        // gone; typing on is not asking to be moved.
        pendingNavigation = nil
        scheduleRealign()
        scheduleBlame()
        showNotices()
        updateNavigation()
    }

    /// Long enough that a burst of typing re-runs the line diff once, short
    /// enough that the columns re-level before the pause reads as a stall.
    private func scheduleRealign() {
        realignTimer?.cancel()
        realignTimer = GLibTimeout.once(after: 200) { [weak self] in self?.realignInBackground() }
    }

    /// The line diff is O(n·d); on two large, very different files it is
    /// long enough to feel like a freeze, so it runs off the main thread and
    /// lands when done — after an edit, on load and after a font change
    /// alike, as macOS runs it detached. Every change to either column moves
    /// `alignGeneration`, so a layout computed for text that has changed
    /// since is dropped rather than painted over the new text.
    private func realignInBackground() {
        alignGeneration &+= 1
        let generation = alignGeneration
        let oldText = oldColumn.text
        let newText = newColumn.text
        Task { [weak self] in
            let (layout, oldLong, newLong) = await Task.detached(priority: .userInitiated) {
                (
                    DiffLayout.make(oldText: oldText, newText: newText),
                    DiffColumn.hasLongLines(oldText), DiffColumn.hasLongLines(newText)
                )
            }.value
            guard let self, !isClosed, alignGeneration == generation else { return }
            oldColumn.setHasLongLines(oldLong)
            newColumn.setHasLongLines(newLong)
            layoutGeneration = generation
            apply(layout)
            if let navigation = pendingNavigation {
                pendingNavigation = nil
                switch navigation {
                case .next: goToNextChange()
                case .previous: goToPreviousChange()
                }
            }
        }
    }

    /// Re-aligns at once, without the edit debounce: on load and after a
    /// font change. Still off the main thread.
    func realignNow() {
        realignTimer?.cancel()
        realignInBackground()
    }

    private func apply(_ layout: DiffLayout) {
        // Measured on the new font every time, from Pango, so a changed font
        // never leaves gaps sized for the old one.
        let rowHeight = max(1, newColumn.measureRowHeight())
        self.layout = layout
        oldColumn.apply(layout.old, rowHeight: rowHeight)
        newColumn.apply(layout.new, rowHeight: rowHeight)
        if compare.isUnaligned != layout.isUnaligned { compare.isUnaligned = layout.isUnaligned }
        updateNavigation()
    }

    private func recheckRowHeight() {
        guard !isClosed, let layout, newColumn.measureRowHeight() != newColumn.rowHeight else { return }
        // Re-sized only while it still describes the text; else a fresh one.
        if layoutGeneration == alignGeneration { apply(layout) } else { realignNow() }
    }

    /// The change buttons follow their actions' enabled state, which reads
    /// the layout.
    private func updateNavigation() {
        actions?.refresh()
    }

    // MARK: - Blame

    /// Blames the caret's line in the right column, 250 ms after the caret
    /// or the text last moved: arrowing down a file would otherwise run a
    /// `git blame` per key.
    private func scheduleBlame() {
        guard showsLineBlame, !isClosed, compare.canBlame(.new), compare.document.content == .text else {
            hideBlame()
            return
        }
        blameTimer?.cancel()
        blameTimer = GLibTimeout.once(after: 250) { [weak self] in self?.blameCaretLine() }
    }

    private func hideBlame() {
        blameTimer?.cancel()
        blameRequest &+= 1
        newColumn.showAnnotation(nil, line: 0)
    }

    private func blameCaretLine() {
        guard showsLineBlame, !isClosed else { return }
        let line = newColumn.caretLine
        blameRequest &+= 1
        let request = blameRequest
        // The buffer, not the file on disk: the annotation has to stay right
        // through unsaved edits, and a line just typed has to read as not
        // committed rather than borrow its neighbour's commit.
        let contents = newColumn.text
        Task { [weak self] in
            guard let self else { return }
            let blame = await compare.blame(line: line, in: .new, contents: contents)
            guard !isClosed, blameRequest == request, showsLineBlame else { return }
            newColumn.showAnnotation(blame?.annotation, line: line)
        }
    }

    /// The hovered line's blame. Answered from the cache when the pointer
    /// is on the line it describes; otherwise looked up — the right column
    /// against its buffer, the left at the target commit — and the tooltip
    /// asked again when the answer lands.
    private func queryTooltip(isNew: Bool, x: Int32, y: Int32, tooltip: OpaquePointer) -> Bool {
        let column = isNew ? newColumn : oldColumn
        guard compare.canBlame(isNew ? .new : .old),
              let line = column.line(atBufferY: column.bufferY(fromWidgetX: x, y: y)) else { return false }
        if let cached = hoverCache[isNew], cached.line == line {
            gtk_tooltip_set_text(tooltip, cached.text)
            return true
        }
        guard hoverPending[isNew] != line else { return false }
        hoverPending[isNew] = line
        hoverTimer?.cancel()
        hoverTimer = GLibTimeout.once(after: 350) { [weak self] in self?.loadHover(isNew: isNew, line: line) }
        return false
    }

    private func loadHover(isNew: Bool, line: Int) {
        hoverRequest &+= 1
        let request = hoverRequest
        let column = isNew ? newColumn : oldColumn
        let contents = isNew ? newColumn.text : nil
        Task { [weak self] in
            guard let self else { return }
            let blame = await compare.blame(line: line, in: isNew ? .new : .old, contents: contents)
            guard !isClosed, hoverRequest == request else { return }
            hoverPending[isNew] = nil
            guard let blame else { return }
            let tooltip = Self.shownHover(blame.tooltip)
            hoverCache[isNew] = (line, tooltip)
            gtk_widget_trigger_tooltip_query(column.view)
        }
    }

    /// A blame's hover as the tooltip shows it. Subject and author are
    /// anyone's commit, a line each, and a person's writing, emoji and all
    /// (`UntrustedText.singleLineProse`); the last line is Git's own
    /// hexadecimal hash, which that rule leaves as it is.
    static func shownHover(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { UntrustedText.singleLineProse(String($0)) }.joined(separator: "\n")
    }

    // MARK: - For tests

    /// The annotation the right column shows, if any.
    var annotationText: String? { newColumn.annotationText }

    /// The save bar's sentence, nil while it is hidden.
    var saveBarMessage: String? {
        guard gtk_widget_get_visible(saveBar) != 0 else { return nil }
        return gtk_label_get_text(terminal_gtk_label(saveMessage)).map { String(cString: $0) }
    }

    /// The save bar's buttons, by label, in order.
    var saveBarButtons: [String] { barButtons.map(\.label) }

    /// Clicks the save bar's button labelled `label` — `clicked` itself, as
    /// a press emits it: an unrealized button ignores `activate`.
    func pressSaveBarButton(_ label: String) {
        guard let button = barButtons.first(where: { $0.label == label })?.button else { return }
        let id = g_signal_lookup("clicked", terminal_object_type(button))
        var parameters = [GValue()]
        g_value_init(&parameters[0], terminal_object_type(button))
        g_value_set_object(&parameters[0], button)
        g_signal_emitv(&parameters, id, 0, nil)
        g_value_unset(&parameters[0])
    }

    private var barButtons: [(label: String, button: UnsafeMutablePointer<GtkWidget>)] {
        guard gtk_widget_get_visible(saveBar) != 0 else { return [] }
        var buttons: [(String, UnsafeMutablePointer<GtkWidget>)] = []
        var child = gtk_widget_get_first_child(saveButtons)
        while let current = child {
            let label = gtk_button_get_label(terminal_gtk_button(current)).map { String(cString: $0) } ?? ""
            buttons.append((label, current))
            child = gtk_widget_get_next_sibling(current)
        }
        return buttons
    }
}

/// Makes the diff surfaces for the app's `PaneSurfaceFactory`, and keeps
/// every live one in step with the appearance and the blame setting.
///
/// Ownership: the app keeps one for its whole life; it holds its surfaces
/// weakly (the model owns them).
public final class DiffSurfaceFactory {
    public var appearance: DiffAppearance {
        didSet { forEachSurface { $0.appearance = appearance } }
    }

    /// What the editor lends the diff view; set by the app before the first
    /// surface is made. Without it a diff's right column keeps its own text
    /// and Find has no bar.
    public var editorLink: DiffEditorLink?

    public var showsLineBlame: Bool {
        didSet { forEachSurface { $0.showsLineBlame = showsLineBlame } }
    }

    private var surfaces: [WeakSurface] = []

    public init(appearance: DiffAppearance = .fallback, showsLineBlame: Bool = true) {
        self.appearance = appearance
        self.showsLineBlame = showsLineBlame
    }

    /// The surface for a `.diff` or `.compare` pane; nil for any other
    /// content, which another piece draws.
    public func makeSurface(for content: PaneContent) -> (any PaneSurface)? {
        switch content {
        case .diff(let compare), .compare(let compare):
            let surface = DiffSurface(
                compare: compare, appearance: appearance, showsLineBlame: showsLineBlame, link: editorLink
            )
            surfaces.removeAll { $0.surface == nil }
            surfaces.append(WeakSurface(surface))
            return surface
        case .session, .file, .browser:
            return nil
        }
    }

    private func forEachSurface(_ body: (DiffSurface) -> Void) {
        surfaces.removeAll { $0.surface == nil }
        surfaces.compactMap(\.surface).forEach(body)
    }

    private final class WeakSurface {
        weak var surface: DiffSurface?

        init(_ surface: DiffSurface) {
            self.surface = surface
        }
    }
}

/// What the diff view takes from the editor, which it cannot import: the
/// app wires one to the other (`FileEditors.sourceBuffer(for:)`,
/// `FileEditors.makeFindBar(for:)`).
public struct DiffEditorLink {
    /// The document's own source buffer — its text, dirty tracking and undo
    /// history, shared with every editor tab on the file — which the right
    /// column mirrors. Nil to keep the column's own.
    public var sharedBuffer: @MainActor (FileDocument) -> UnsafeMutablePointer<GtkSourceBuffer>?
    /// The editor's find bar over a column's buffer.
    public var makeFindBar: @MainActor (UnsafeMutablePointer<GtkSourceBuffer>) -> (any DiffFindBar)?

    public init(
        sharedBuffer: @escaping @MainActor (FileDocument) -> UnsafeMutablePointer<GtkSourceBuffer>?,
        makeFindBar: @escaping @MainActor (UnsafeMutablePointer<GtkSourceBuffer>) -> (any DiffFindBar)?
    ) {
        self.sharedBuffer = sharedBuffer
        self.makeFindBar = makeFindBar
    }
}

/// The editor's find bar as the diff view drives it, one over each column.
/// The editor's `FindBarController` has exactly these members; the app
/// declares the conformance.
public protocol DiffFindBar: AnyObject {
    var widget: UnsafeMutablePointer<GtkWidget> { get }
    var isShown: Bool { get }
    /// Whether Replace is offered.
    var isEditable: Bool { get set }
    var onRevealSelection: (@MainActor () -> Void)? { get set }
    var onReturnFocus: (@MainActor () -> Void)? { get set }
    func perform(_ action: FindAction)
    func dismiss()
}
