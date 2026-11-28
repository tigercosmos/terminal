//
//  TerminalFindBar.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalFindBar.swift and terminal/TerminalFind+Focus.swift
//  at c8401e4.
//

import CGtk
import GtkInterop
import TerminalCore
import WorkspaceModel

/// The find bar floating over a terminal's top-right corner: a field, the
/// match tally, previous and next, and close — the macOS `TerminalFindBar`.
/// The bridge highlights the matches in the grid itself, so this carries
/// only the controls.
///
/// It draws TerminalCore's `TerminalFind`, which the session owns and which
/// does the searching through the surface; the bar only shows its state and
/// forwards the user's intent. Every edit of the field searches again, as on
/// macOS. Return and Shift+Return step through the matches and Escape
/// closes — the find-bar commands of `Command.all`, installed on the bar
/// alone so they never reach the terminal. Its buttons take no focus when
/// clicked, so the field keeps the keyboard.
///
/// Ownership: the surface owns the bar and puts `widget` in its overlay. The
/// bar keeps plain pointers to its widgets and every closure it connects
/// holds it weakly; its observation of the find state lives with `widget`.
///
/// Threading: main actor.
public final class TerminalFindBar {
    /// The bar: a horizontal box, hidden while the find is not presented.
    public let widget: UnsafeMutablePointer<GtkWidget>
    /// The `GtkSearchEntry`. Public for checks, which read it back.
    public let entry: UnsafeMutablePointer<GtkWidget>
    public let countLabel: UnsafeMutablePointer<GtkWidget>
    public let previousButton: UnsafeMutablePointer<GtkWidget>
    public let nextButton: UnsafeMutablePointer<GtkWidget>
    public let closeButton: UnsafeMutablePointer<GtkWidget>
    /// The action group the field's keys run through: `find-bar.find-bar-next`
    /// and so on, named after their commands.
    public static let actionPrefix = "find-bar"

    /// Hands keyboard focus back to the terminal, when the bar closes while
    /// it holds it.
    var onReturnFocus: (@MainActor () -> Void)?

    /// Weak: the session owns the find state.
    public private(set) weak var find: TerminalFind?
    /// The field's, and the bar's for a button reached with Tab.
    private var actions: [ActionTable] = []
    private var handledFocusRequest = 0
    /// Set while the field is written from the model, so the edit is not
    /// sent back as a new search.
    private var isApplyingQuery = false

    init() {
        Self.sheet.installOnce()
        entry = gtk_search_entry_new()!
        Widgets.setProperty(entry, "placeholder-text", SessionText.findPlaceholder)
        Widgets.setAccessibleLabel(entry, SessionText.findPlaceholder)
        // Eighteen characters when there is room, six at least: an overlay
        // allocates its child no less than its minimum, so a bar wider than
        // a narrow pane would spill out over the panes beside it.
        gtk_editable_set_width_chars(terminal_gtk_editable(entry), 6)
        gtk_editable_set_max_width_chars(terminal_gtk_editable(entry), 18)

        countLabel = Widgets.label("", classes: [CSSClass.numeric, Self.countClass], xalign: 1)
        // A fixed width, so typing does not shuffle the buttons sideways as
        // the tally grows and shrinks.
        gtk_label_set_width_chars(terminal_gtk_label(countLabel), 7)

        previousButton = Self.iconButton("go-up-symbolic", SessionText.previousMatch)
        nextButton = Self.iconButton("go-down-symbolic", SessionText.nextMatch)
        closeButton = Self.iconButton("window-close-symbolic", SessionText.closeFindBar)

        widget = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 4,
            [entry, countLabel, previousButton, nextButton, closeButton], classes: [Self.barClass]
        )
        gtk_widget_set_halign(widget, GTK_ALIGN_END)
        gtk_widget_set_valign(widget, GTK_ALIGN_START)
        gtk_widget_set_margin_top(widget, 10)
        gtk_widget_set_margin_end(widget, 16)
        gtk_widget_set_visible(widget, 0)

        GObjectSignal.connect(previousButton, "clicked") { [weak self] in self?.find?.navigate(forward: false) }
        GObjectSignal.connect(nextButton, "clicked") { [weak self] in self?.find?.navigate(forward: true) }
        GObjectSignal.connect(closeButton, "clicked") { [weak self] in self?.perform { $0.dismiss() } }
        // `changed` rather than `search-changed`, which waits 150 ms: the
        // macOS bar searches on every keystroke.
        GObjectSignal.connect(entry, "changed") { [weak self] in self?.fieldChanged() }
        installKeys()
    }

    /// Shows `find`'s state from now on. Once per bar: a session's find
    /// state lives as long as the session.
    func bind(_ find: TerminalFind) {
        guard self.find == nil else { return }
        self.find = find
        find.observe(owner: widget) { [weak self] in self?.render() }
    }

    // MARK: - Keys

    /// The find-bar commands, on the field in the capture phase: the
    /// search entry's own text widget takes Return (`activate`) and Escape
    /// (`stop-search`) before a bubble-phase controller on the field would
    /// see them. And on the bar in the bubble phase, for a button that has
    /// the keyboard — reached with Tab, as a click gives it none — so that
    /// Escape still closes there, while Return and Space press the button.
    private func installKeys() {
        let commands = Command.commands(in: .terminalFindBar).compactMap { command -> ActionCommand? in
            let run: @MainActor () -> Void
            switch command.id {
            case .findBarNext: run = { [weak self] in self?.find?.navigate(forward: true) }
            case .findBarPrevious: run = { [weak self] in self?.find?.navigate(forward: false) }
            case .findBarClose: run = { [weak self] in self?.perform { $0.dismiss() } }
            default: return nil
            }
            return ActionCommand(
                name: command.name, accels: command.accelerators,
                isEnabled: { [weak self] in self?.find?.isPresented == true }, run: run
            )
        }
        actions = [
            ActionTable.installLocal(commands, on: entry, prefix: Self.actionPrefix, phase: GTK_PHASE_CAPTURE),
            ActionTable.installLocal(commands, on: widget, prefix: Self.actionPrefix),
        ]
    }

    // MARK: - Model to widgets

    /// Runs `change` on the find state, then shows, focuses or hides the bar
    /// for it at once (`update()`).
    func perform(_ change: (TerminalFind) -> Void) {
        guard let find else { return }
        change(find)
        update()
    }

    /// Brings the bar in step with the find state now rather than at the
    /// next idle render. Every command that opens, refocuses or closes the
    /// bar calls it straight after changing the find, while GTK is still
    /// handling the key that asked: GTK delivers every queued key event
    /// before an idle source runs, so with the render left to idle, keys
    /// typed right after Ctrl+Shift+F would reach the shell — a search
    /// ending in Return would run as a command — and keys typed right after
    /// Escape would land in a field that still had focus. The idle render
    /// that follows finds nothing left to do.
    func update() {
        render()
    }

    private func render() {
        guard let find else { return }
        let isShown = gtk_widget_get_visible(widget) != 0
        if isShown, !find.isPresented {
            // Before hiding: GTK would otherwise move focus to whatever it
            // likes, and the terminal would stop receiving keys — what
            // `restoreTerminalFocus` guards against on macOS.
            if containsFocus { onReturnFocus?() }
            gtk_widget_set_visible(widget, 0)
        } else if !isShown, find.isPresented {
            gtk_widget_set_visible(widget, 1)
        }

        if fieldText != find.query {
            isApplyingQuery = true
            gtk_editable_set_text(terminal_gtk_editable(entry), find.query)
            isApplyingQuery = false
        }

        gtk_label_set_text(terminal_gtk_label(countLabel), Self.counterText(query: find.query, total: find.total, selected: find.selected))
        // The empty tally is red, as on macOS; a pending or positive one is
        // dimmed.
        let nothingFound = !find.query.isEmpty && find.total == 0
        Widgets.setClass(countLabel, CSSClass.error, nothingFound)
        Widgets.setClass(countLabel, CSSClass.dimLabel, !nothingFound)
        let hasMatches = (find.total ?? 0) > 0
        gtk_widget_set_sensitive(previousButton, hasMatches ? 1 : 0)
        gtk_widget_set_sensitive(nextButton, hasMatches ? 1 : 0)
        actions.forEach { $0.refresh() }

        // A counter, so a second Find on an open bar re-selects the term.
        if find.focusRequest != handledFocusRequest {
            handledFocusRequest = find.focusRequest
            if find.isPresented {
                gtk_widget_grab_focus(entry)
                // The whole term, so reopening over an existing needle lets
                // the user type straight over it.
                gtk_editable_select_region(terminal_gtk_editable(entry), 0, -1)
            }
        }
    }

    /// Blank while a count for the current needle is still pending, so a
    /// tally belonging to the previous term is never shown. The macOS
    /// `counterText`.
    static func counterText(query: String, total: Int?, selected: Int?) -> String {
        guard !query.isEmpty, let total else { return "" }
        guard total > 0 else { return "0/0" }
        guard let selected else { return "\(total)" }
        return "\(min(selected + 1, total))/\(total)"
    }

    // MARK: - Widgets to model

    private func fieldChanged() {
        guard !isApplyingQuery, let find else { return }
        let text = fieldText
        if text != find.query { find.query = text }
    }

    private var fieldText: String {
        gtk_editable_get_text(terminal_gtk_editable(entry)).map { String(cString: $0) } ?? ""
    }

    /// Whether keyboard focus is on the field or a button of the bar.
    var containsFocus: Bool { Widgets.containsFocus(widget) }

    // MARK: - Construction

    private static func iconButton(_ icon: String, _ label: String) -> UnsafeMutablePointer<GtkWidget> {
        let button = gtk_button_new_from_icon_name(icon)!
        gtk_widget_set_tooltip_text(button, label)
        // Required for an icon-only button: the tooltip is not read as its
        // name.
        Widgets.setAccessibleLabel(button, label)
        Widgets.addClasses(button, [CSSClass.flat, CSSClass.circular])
        gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
        // A click would otherwise move the keyboard to the button, away from
        // the field: typing would stop editing the term. macOS's buttons
        // never take focus on a click either.
        gtk_widget_set_focus_on_click(button, 0)
        return button
    }

    private static let barClass = "terminal-find-bar"
    private static let countClass = "terminal-find-count"

    /// The bar's look, the macOS bar's: the view's background, a hairline
    /// border, rounded corners and a soft shadow. Installed once per process
    /// on the default display, below the user's own CSS; named colours are
    /// libadwaita's, so it follows light and dark with everything else.
    static let css = """
        .terminal-find-bar {
          background-color: @view_bg_color;
          border: 1px solid alpha(@view_fg_color, 0.12);
          border-radius: 8px;
          padding: 2px 4px 2px 6px;
          box-shadow: 0 4px 12px alpha(black, 0.22);
        }
        .terminal-find-bar button { min-width: 24px; min-height: 24px; padding: 0; }
        .terminal-find-count { margin: 0 4px; }
        """

    private static let sheet = DisplayStyleSheet(css)
}
