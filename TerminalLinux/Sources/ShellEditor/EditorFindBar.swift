//
//  EditorFindBar.swift
//  TerminalLinux
//
//  The behaviour of terminal/EditorFind.swift (`FileTab.performFindAction`
//  over `NSTextFinder`) at c8401e4, drawn like the terminal's find bar.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

/// Find and replace in one editor: a floating bar over the view's top-right
/// corner, as the terminal's is — a field, the match tally, Match Case,
/// Whole Words and Regular Expression, previous and next, and a second row
/// to replace one match or all of them.
///
/// macOS uses AppKit's `NSTextFinder`, which this stands in for: matches are
/// highlighted as the query is typed (STTextView's incremental search), the
/// first one at or after the cursor is selected, and Return and Shift+Return
/// step through them, wrapping at the ends. The searching is GtkSourceView's
/// `GtkSourceSearchContext`, which counts matches in the background in
/// chunks, so a 5 MiB file never stalls typing in the field; the tally is
/// blank until the count is in.
///
/// Ownership: the surface owns the bar and puts `widget` in its overlay; the
/// search context belongs to the buffer. Closures hold the bar weakly.
///
/// Threading: main actor.
final class EditorFindBar {
    let widget: UnsafeMutablePointer<GtkWidget>
    let entry: UnsafeMutablePointer<GtkWidget>
    let countLabel: UnsafeMutablePointer<GtkWidget>
    let caseToggle: UnsafeMutablePointer<GtkWidget>
    let wordToggle: UnsafeMutablePointer<GtkWidget>
    let regexToggle: UnsafeMutablePointer<GtkWidget>
    let previousButton: UnsafeMutablePointer<GtkWidget>
    let nextButton: UnsafeMutablePointer<GtkWidget>
    let replaceToggle: UnsafeMutablePointer<GtkWidget>
    let closeButton: UnsafeMutablePointer<GtkWidget>
    let replaceRow: UnsafeMutablePointer<GtkWidget>
    let replaceEntry: UnsafeMutablePointer<GtkWidget>
    let replaceButton: UnsafeMutablePointer<GtkWidget>
    let replaceAllButton: UnsafeMutablePointer<GtkWidget>

    static let actionPrefix = "editor-find-bar"
    static let replacePrefix = "editor-replace-bar"

    /// Scrolls the view to the selection, after a step selected a match.
    var onRevealSelection: (@MainActor () -> Void)?
    /// Hands focus back to the editor, when the bar closes while it holds it.
    var onReturnFocus: (@MainActor () -> Void)?
    /// Whether Replace is offered: not for a read-only file.
    var isEditable = true {
        didSet { render() }
    }

    private let buffer: FindTarget
    private var isApplyingQuery = false
    private var actionTables: [ActionTable] = []
    private var isSearchConnected = false

    convenience init(buffer: EditorBuffer) {
        self.init(target: buffer.findTarget)
    }

    /// A bar over any source buffer — a file's, or a diff column's.
    init(target: FindTarget) {
        buffer = target
        Self.sheet.installOnce()
        entry = gtk_search_entry_new()!
        Widgets.setProperty(entry, "placeholder-text", EditorText.find)
        Widgets.setAccessibleLabel(entry, EditorText.find)
        // Twenty characters when there is room, a few at least: an overlay
        // allocates its child no less than its minimum, so a bar wider than
        // a narrow pane would spill out over the panes beside it.
        gtk_editable_set_width_chars(terminal_gtk_editable(entry), 2)
        gtk_editable_set_max_width_chars(terminal_gtk_editable(entry), 20)
        gtk_widget_set_hexpand(entry, 1)

        countLabel = Widgets.label("", classes: [CSSClass.numeric, Self.countClass], xalign: 1)
        gtk_label_set_width_chars(terminal_gtk_label(countLabel), 7)

        caseToggle = Self.toggle("Aa", EditorText.matchCase)
        wordToggle = Self.toggle("W", EditorText.wholeWords)
        regexToggle = Self.toggle(".*", EditorText.regularExpression)
        previousButton = Self.iconButton("go-up-symbolic", EditorText.previousMatch)
        nextButton = Self.iconButton("go-down-symbolic", EditorText.nextMatch)
        replaceToggle = gtk_toggle_button_new()!
        gtk_button_set_icon_name(terminal_gtk_button(replaceToggle), "edit-find-replace-symbolic")
        Self.describe(replaceToggle, EditorText.showReplace)
        closeButton = Self.iconButton("window-close-symbolic", EditorText.closeFindBar)

        replaceEntry = gtk_entry_new()!
        Widgets.setProperty(replaceEntry, "placeholder-text", EditorText.replace)
        Widgets.setAccessibleLabel(replaceEntry, EditorText.replace)
        gtk_editable_set_width_chars(terminal_gtk_editable(replaceEntry), 6)
        gtk_editable_set_max_width_chars(terminal_gtk_editable(replaceEntry), 20)
        gtk_widget_set_hexpand(replaceEntry, 1)
        replaceButton = Widgets.button(label: EditorText.replace, classes: [CSSClass.flat]) {}
        replaceAllButton = Widgets.button(label: EditorText.replaceAll, classes: [CSSClass.flat]) {}

        let findRow = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 2,
            [replaceToggle, entry, countLabel, caseToggle, wordToggle, regexToggle, previousButton, nextButton,
             closeButton]
        )
        replaceRow = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 2, [replaceEntry, replaceButton, replaceAllButton])
        // Lined up under the find field, past the toggle that shows it.
        gtk_widget_set_margin_start(replaceRow, 30)
        gtk_widget_set_visible(replaceRow, 0)
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 2, [findRow, replaceRow], classes: [Self.barClass])
        gtk_widget_set_halign(widget, GTK_ALIGN_END)
        gtk_widget_set_valign(widget, GTK_ALIGN_START)
        gtk_widget_set_margin_top(widget, 8)
        gtk_widget_set_margin_end(widget, 16)
        gtk_widget_set_visible(widget, 0)

        connect()
        installKeys()
    }

    var isShown: Bool { gtk_widget_get_visible(widget) != 0 }
    var isReplaceShown: Bool { gtk_widget_get_visible(replaceRow) != 0 }

    var query: String {
        get { gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } ?? "" }
        set {
            isApplyingQuery = true
            gtk_editable_set_text(terminal_gtk_editable(entry), newValue)
            isApplyingQuery = false
            queryChanged()
        }
    }

    var replacement: String {
        get { gtk_editable_get_text(terminal_gtk_editable(replaceEntry)).map { String(cString: $0) } ?? "" }
        set { gtk_editable_set_text(terminal_gtk_editable(replaceEntry), newValue) }
    }

    // MARK: - Actions

    /// Runs a Find action, as the macOS `performFindAction` translates them
    /// for `NSTextFinder`. Find seeds the field with a one-line selection,
    /// which also stands in for Use Selection for Find, as the terminal's
    /// Find does on Linux.
    func perform(_ action: FindAction) {
        switch action {
        case .show, .useSelection:
            present(replace: false, seed: selectionSeed)
        case .replace:
            present(replace: true, seed: selectionSeed)
        case .hide:
            dismiss()
        case .next:
            step(forward: true)
        case .previous:
            step(forward: false)
        }
    }

    /// The selection, when it is a short single line worth searching for.
    var selectionSeed: String? {
        let (start, end) = buffer.selection
        guard end > start, end - start <= 1000 else { return nil }
        let text = buffer.text(from: start, to: end)
        return text.contains("\n") ? nil : text
    }

    /// Shows the bar — with the replace row when asked and the file can be
    /// edited — seeded with `seed` when given, and puts the cursor in the
    /// field with its text selected, so typing replaces the old query.
    func present(replace: Bool, seed: String?) {
        connectSearch()
        gtk_widget_set_visible(widget, 1)
        if replace, isEditable { setReplaceShown(true) }
        if let seed, !seed.isEmpty, seed != query {
            query = seed
        } else {
            // Highlights come back with the bar: closing it cleared them.
            applySettings()
        }
        gtk_widget_grab_focus(replace && isEditable && !query.isEmpty ? replaceEntry : entry)
        gtk_editable_select_region(terminal_gtk_editable(entry), 0, -1)
        render()
    }

    /// Hides the bar and its highlights, returning focus to the editor when
    /// the bar had it.
    func dismiss() {
        guard isShown else { return }
        if containsFocus { onReturnFocus?() }
        gtk_widget_set_visible(widget, 0)
        if buffer.hasSearch {
            gtk_source_search_settings_set_search_text(settings, nil)
        }
    }

    /// Selects the next or previous match from the selection, wrapping.
    /// With nothing searched for yet, opens the bar instead — Find Next with
    /// no query has nothing to find.
    func step(forward: Bool) {
        guard !query.isEmpty else {
            present(replace: false, seed: nil)
            return
        }
        if !isShown {
            connectSearch()
            gtk_widget_set_visible(widget, 1)
            applySettings()
        }
        let (start, end) = buffer.selection
        selectMatch(from: forward ? end : start, forward: forward)
    }

    /// Replaces the selected match and moves to the next one; with no match
    /// selected, only moves to it, as `NSTextFinder` does.
    func replaceCurrent() {
        guard isEditable, !query.isEmpty else { return }
        var (start, end) = selectionIters()
        if gtk_source_search_context_get_occurrence_position(buffer.search, &start, &end) > 0 {
            var error: UnsafeMutablePointer<GError>?
            let text = replacement
            gtk_source_search_context_replace(buffer.search, &start, &end, text, -1, &error)
            if let error { g_error_free(error) }
            // `replace` leaves the iters around the inserted text.
            gtk_text_buffer_select_range(buffer.textBuffer, &end, &end)
        }
        step(forward: true)
    }

    /// Replaces every match, as one undoable step. Returns how many.
    @discardableResult
    func replaceAll() -> Int {
        guard isEditable, !query.isEmpty else { return 0 }
        var error: UnsafeMutablePointer<GError>?
        gtk_text_buffer_begin_user_action(buffer.textBuffer)
        let count = gtk_source_search_context_replace_all(buffer.search, replacement, -1, &error)
        gtk_text_buffer_end_user_action(buffer.textBuffer)
        if let error { g_error_free(error) }
        render()
        return Int(count)
    }

    func setReplaceShown(_ shown: Bool) {
        let shown = shown && isEditable
        gtk_widget_set_visible(replaceRow, shown ? 1 : 0)
        if (gtk_toggle_button_get_active(terminal_gtk_toggle_button(replaceToggle)) != 0) != shown {
            gtk_toggle_button_set_active(terminal_gtk_toggle_button(replaceToggle), shown ? 1 : 0)
        }
    }

    /// Matches counted so far: nil while GtkSourceView is still counting.
    var total: Int? {
        guard buffer.hasSearch else { return nil }
        let count = gtk_source_search_context_get_occurrences_count(buffer.search)
        return count < 0 ? nil : Int(count)
    }

    /// The selected match's number, from 1; nil when the selection is not a
    /// match or the count is not in yet.
    var selectedMatch: Int? {
        guard buffer.hasSearch else { return nil }
        var (start, end) = selectionIters()
        let position = gtk_source_search_context_get_occurrence_position(buffer.search, &start, &end)
        return position > 0 ? Int(position) : nil
    }

    /// The pattern's error, when Regular Expression is on and it does not
    /// compile.
    var regexError: String? {
        guard buffer.hasSearch, let error = gtk_source_search_context_get_regex_error(buffer.search) else {
            return nil
        }
        defer { g_error_free(error) }
        return error.pointee.message.map { String(cString: $0) }
    }

    // MARK: - Searching

    private var settings: UnsafeMutablePointer<GtkSourceSearchSettings> { gtk_source_search_context_get_settings(buffer.search) }

    private func queryChanged() {
        guard !isApplyingQuery else { return }
        applySettings()
        // Incremental, as STTextView's find: the first match at or after
        // the selection's start, so typing on keeps the current one.
        if !query.isEmpty { selectMatch(from: buffer.selection.start, forward: true) }
        render()
    }

    private func applySettings() {
        let settings = self.settings
        gtk_source_search_settings_set_case_sensitive(settings, isOn(caseToggle) ? 1 : 0)
        gtk_source_search_settings_set_at_word_boundaries(settings, isOn(wordToggle) ? 1 : 0)
        gtk_source_search_settings_set_regex_enabled(settings, isOn(regexToggle) ? 1 : 0)
        let text = query
        gtk_source_search_settings_set_search_text(settings, text.isEmpty ? nil : text)
        gtk_source_search_context_set_highlight(buffer.search, 1)
    }

    private func selectMatch(from offset: Int, forward: Bool) {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(buffer.textBuffer, &iter, Int32(clamping: offset))
        var start = GtkTextIter()
        var end = GtkTextIter()
        var wrapped: gboolean = 0
        let found = forward
            ? gtk_source_search_context_forward(buffer.search, &iter, &start, &end, &wrapped)
            : gtk_source_search_context_backward(buffer.search, &iter, &start, &end, &wrapped)
        guard found != 0 else {
            render()
            return
        }
        gtk_text_buffer_select_range(buffer.textBuffer, &start, &end)
        onRevealSelection?()
        render()
    }

    private func selectionIters() -> (GtkTextIter, GtkTextIter) {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_selection_bounds(buffer.textBuffer, &start, &end)
        return (start, end)
    }

    // MARK: - Showing

    func render() {
        let total = total
        let error = regexError
        let text = error != nil ? "0/0" : Self.counterText(query: query, total: total, selected: selectedMatch)
        gtk_label_set_text(terminal_gtk_label(countLabel), text)
        gtk_widget_set_tooltip_text(countLabel, error)
        let nothingFound = !query.isEmpty && (total == 0 || error != nil)
        Widgets.setClass(countLabel, CSSClass.error, nothingFound)
        Widgets.setClass(countLabel, CSSClass.dimLabel, !nothingFound)
        let hasMatches = (total ?? 1) > 0 && !query.isEmpty && error == nil
        gtk_widget_set_sensitive(previousButton, hasMatches ? 1 : 0)
        gtk_widget_set_sensitive(nextButton, hasMatches ? 1 : 0)
        gtk_widget_set_sensitive(replaceButton, hasMatches && isEditable ? 1 : 0)
        gtk_widget_set_sensitive(replaceAllButton, hasMatches && isEditable ? 1 : 0)
        gtk_widget_set_visible(replaceToggle, isEditable ? 1 : 0)
        if !isEditable { gtk_widget_set_visible(replaceRow, 0) }
        actionTables.forEach { $0.refresh() }
    }

    /// The terminal find bar's tally: blank while the count is pending, so a
    /// count for the previous query is never shown.
    static func counterText(query: String, total: Int?, selected: Int?) -> String {
        guard !query.isEmpty, let total else { return "" }
        guard total > 0 else { return "0/0" }
        guard let selected else { return "\(total)" }
        return "\(min(selected, total))/\(total)"
    }

    var containsFocus: Bool { Widgets.containsFocus(widget) }

    // MARK: - Wiring

    private func connect() {
        // `changed` rather than `search-changed`, which waits 150 ms: macOS
        // searches on every keystroke.
        GObjectSignal.connect(entry, "changed") { [weak self] in self?.queryChanged() }
        for toggle in [caseToggle, wordToggle, regexToggle] {
            GObjectSignal.connect(toggle, "toggled") { [weak self] in self?.queryChanged() }
        }
        GObjectSignal.connect(replaceToggle, "toggled") { [weak self] in
            guard let self else { return }
            setReplaceShown(isOn(replaceToggle))
            if isReplaceShown { gtk_widget_grab_focus(replaceEntry) }
        }
        GObjectSignal.connect(previousButton, "clicked") { [weak self] in self?.step(forward: false) }
        GObjectSignal.connect(nextButton, "clicked") { [weak self] in self?.step(forward: true) }
        GObjectSignal.connect(closeButton, "clicked") { [weak self] in self?.dismiss() }
        GObjectSignal.connect(replaceButton, "clicked") { [weak self] in self?.replaceCurrent() }
        GObjectSignal.connect(replaceAllButton, "clicked") { [weak self] in self?.replaceAll() }
    }

    /// The count arrives in the background, and the selected match changes
    /// with the cursor: both re-render the tally.
    private func connectSearch() {
        guard !isSearchConnected else { return }
        isSearchConnected = true
        let search = UnsafeMutableRawPointer(buffer.search)
        GObjectSignal.onNotify(search, property: "occurrences-count") { [weak self] in self?.render() }
        GObjectSignal.onNotify(search, property: "regex-error") { [weak self] in self?.render() }
        GObjectSignal.onNotify(UnsafeMutableRawPointer(buffer.buffer), property: "cursor-position") { [weak self] in
            guard let self, isShown else { return }
            render()
        }
    }

    /// Return, Shift+Return and Escape, as the terminal's bar takes them —
    /// the find-bar keys of `Command.all` — on each field in the capture
    /// phase, ahead of the entry's own `activate` and `stop-search`. In the
    /// replace field Return replaces.
    private func installKeys() {
        func commands(onReturn: @escaping @MainActor () -> Void) -> [ActionCommand] {
            Command.commands(in: .terminalFindBar).compactMap { command in
                let run: @MainActor () -> Void
                switch command.id {
                case .findBarNext: run = onReturn
                case .findBarPrevious: run = { [weak self] in self?.step(forward: false) }
                case .findBarClose: run = { [weak self] in self?.dismiss() }
                default: return nil
                }
                return ActionCommand(
                    name: command.name, accels: command.accelerators, isEnabled: { [weak self] in self?.isShown == true },
                    run: run
                )
            }
        }
        actionTables = [
            ActionTable.installLocal(
                commands { [weak self] in self?.step(forward: true) }, on: entry, prefix: Self.actionPrefix,
                phase: GTK_PHASE_CAPTURE
            ),
            ActionTable.installLocal(
                commands { [weak self] in self?.replaceCurrent() }, on: replaceEntry, prefix: Self.replacePrefix,
                phase: GTK_PHASE_CAPTURE
            ),
        ]
    }

    private func isOn(_ toggle: UnsafeMutablePointer<GtkWidget>) -> Bool {
        gtk_toggle_button_get_active(terminal_gtk_toggle_button(toggle)) != 0
    }

    // MARK: - Construction

    private static func iconButton(_ icon: String, _ label: String) -> UnsafeMutablePointer<GtkWidget> {
        let button = gtk_button_new_from_icon_name(icon)!
        describe(button, label)
        return button
    }

    /// A toggle showing a short mark — "Aa", "W", ".*" — as code editors do;
    /// the mark is no name, so the toggle gets a real one.
    private static func toggle(_ mark: String, _ label: String) -> UnsafeMutablePointer<GtkWidget> {
        let button = gtk_toggle_button_new_with_label(mark)!
        describe(button, label)
        Widgets.addClasses(button, [CSSClass.monospace])
        return button
    }

    private static func describe(_ button: UnsafeMutablePointer<GtkWidget>, _ label: String) {
        gtk_widget_set_tooltip_text(button, label)
        Widgets.setAccessibleLabel(button, label)
        Widgets.addClasses(button, [CSSClass.flat])
        gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
    }

    private static let barClass = "terminal-editor-find-bar"
    private static let countClass = "terminal-editor-find-count"

    /// The terminal find bar's look, so the two bars read as one design.
    static let css = """
        .terminal-editor-find-bar {
          background-color: @view_bg_color;
          border: 1px solid alpha(@view_fg_color, 0.12);
          border-radius: 8px;
          padding: 3px 4px 3px 4px;
          box-shadow: 0 4px 12px alpha(black, 0.22);
        }
        .terminal-editor-find-bar button { min-width: 24px; min-height: 24px; padding: 0 4px; }
        .terminal-editor-find-count { margin: 0 4px; }
        """

    private static let sheet = DisplayStyleSheet(css)
}

/// A source buffer as a find bar searches it: its selection, its text and
/// one search context, made when first asked for and shared by every bar on
/// the buffer, so each view on it shows the same matches.
///
/// Ownership: holds a reference on the buffer and on its search context.
final class FindTarget {
    let buffer: UnsafeMutablePointer<GtkSourceBuffer>
    private let bufferReference: GObjectReference
    private var searchReference: GObjectReference?

    init(buffer: UnsafeMutablePointer<GtkSourceBuffer>) {
        self.buffer = buffer
        g_object_ref(UnsafeMutableRawPointer(buffer))
        bufferReference = GObjectReference(adopting: UnsafeMutableRawPointer(buffer))
    }

    var textBuffer: UnsafeMutablePointer<GtkTextBuffer> { terminal_gtk_text_buffer(buffer) }

    /// The search, made when first asked for.
    var search: OpaquePointer {
        if let searchReference { return OpaquePointer(searchReference.object) }
        let settings = gtk_source_search_settings_new()!
        gtk_source_search_settings_set_wrap_around(settings, 1)
        let context = gtk_source_search_context_new(buffer, settings)!
        g_object_unref(UnsafeMutableRawPointer(settings))
        searchReference = GObjectReference(adopting: UnsafeMutableRawPointer(context))
        return context
    }

    var hasSearch: Bool { searchReference != nil }

    /// The selection as character offsets, start first.
    var selection: (start: Int, end: Int) {
        var start = GtkTextIter()
        var end = GtkTextIter()
        gtk_text_buffer_get_selection_bounds(textBuffer, &start, &end)
        return (Int(gtk_text_iter_get_offset(&start)), Int(gtk_text_iter_get_offset(&end)))
    }

    /// The text between two character offsets.
    func text(from start: Int, to end: Int) -> String {
        var startIter = GtkTextIter()
        var endIter = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(textBuffer, &startIter, Int32(clamping: start))
        gtk_text_buffer_get_iter_at_offset(textBuffer, &endIter, Int32(clamping: end))
        guard let raw = gtk_text_buffer_get_text(textBuffer, &startIter, &endIter, 1) else { return "" }
        defer { g_free(raw) }
        return String(cString: raw)
    }
}

/// The editor's find bar for a view outside the editor — each column of the
/// diff view, which cannot import this module and gets the bar through the
/// app (`FileEditors.makeFindBar(for:)`), so a comparison finds and replaces
/// with exactly the bar a file pane has.
///
/// Ownership: whoever made it keeps it and puts `widget` in an overlay over
/// the view; the bar holds the buffer.
public final class FindBarController {
    let bar: EditorFindBar

    init(target: FindTarget) {
        bar = EditorFindBar(target: target)
    }

    public var widget: UnsafeMutablePointer<GtkWidget> { bar.widget }
    public var isShown: Bool { bar.isShown }
    public var isReplaceShown: Bool { bar.isReplaceShown }

    /// Whether Replace is offered: not over a read-only column.
    public var isEditable: Bool {
        get { bar.isEditable }
        set { bar.isEditable = newValue }
    }

    /// Scrolls the view to the selection, after a step selected a match.
    public var onRevealSelection: (@MainActor () -> Void)? {
        get { bar.onRevealSelection }
        set { bar.onRevealSelection = newValue }
    }

    /// Hands focus back to the view, when the bar closes while it holds it.
    public var onReturnFocus: (@MainActor () -> Void)? {
        get { bar.onReturnFocus }
        set { bar.onReturnFocus = newValue }
    }

    public var query: String {
        get { bar.query }
        set { bar.query = newValue }
    }

    public var replacement: String {
        get { bar.replacement }
        set { bar.replacement = newValue }
    }

    public func perform(_ action: FindAction) { bar.perform(action) }
    public func dismiss() { bar.dismiss() }
    public func replaceAll() -> Int { bar.replaceAll() }

    /// Matches counted so far: nil while GtkSourceView is still counting.
    public var total: Int? { bar.total }
}
