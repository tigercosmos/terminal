//
//  SettingsWindow.swift
//  TerminalLinux
//
//  The form in terminal/SettingsView.swift at c8401e4: its sections, rows,
//  wording and help text, as libadwaita preference rows.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import PaneGlyphs
import WorkspaceModel

/// The settings window (Ctrl+,): an `AdwPreferencesWindow` over
/// `AppSettings`, one page of groups in the macOS form's order.
///
/// Two-way: a row writes its property as it changes, and every row follows
/// the model — another window's change, a zoom key, `Reset to Defaults` —
/// on the next main-loop turn. While the rows are being set from the model
/// their own signals are ignored, so a model change never writes itself back.
/// The model does not watch its file, so an edit made elsewhere reaches the
/// window only through the model, the next time the app loads it.
///
/// Not shown, because Linux does not act on them: Option as Alt, the
/// terminal backend, protected folders and updates. Language is macOS's,
/// under Theme: the system's or one the catalogs translate into, applied at
/// the next launch — so a choice other than the running one shows macOS's
/// "Relaunch Terminal" row, whose button runs the app's quit and relaunch
/// (`relaunch`). The Toolbar picker is macOS's, under Language in
/// Appearance: the repository bar under the panes, Auto (only in a
/// repository), Always Show or Hide, with macOS's line saying which. Agents shows the two
/// preferences and, once the app has handed over its installers
/// (`agentIntegrations`), "Let coding agents coordinate panes". Compare
/// blame on the caret line is in the model but, as on macOS, not in the
/// window.
///
/// One for the app, not for a window: it sits over the window that last
/// asked for it (`present(settings:parent:)` moves it there), and is never
/// destroyed with that window — another may be using it. When its window
/// closes it moves to the one the app names (`parentWillClose`); the app
/// closes it at quit.
///
/// Ownership: the window owns this controller (`Ownership.attach`), and GTK
/// owns the window as a toplevel until it is closed, which destroys it.
/// `current` refers to the open one without owning it.
///
/// Threading: main actor.
public final class SettingsWindow {
    /// The open settings window, if any. `present(settings:parent:)` reuses
    /// it, so there is only ever one.
    public private(set) static weak var current: SettingsWindow?

    /// What turns the agent integrations on and off — the app's installers,
    /// which this piece does not know. Nil hides the switch. Set once by the
    /// app, before the window opens.
    public static var agentIntegrations: AgentIntegrationsControl?

    /// What Relaunch Terminal runs: the app's quit, then the new process.
    /// It returns nil once the quit has begun — which asks about unsaved
    /// files first, and takes this window with the app — or why it could
    /// not, which the window shows in an alert, as macOS does. Nil hides the
    /// button. Set once by the app, before the window opens.
    public static var relaunch: (@MainActor () -> String?)?

    /// The integrations' state changed outside the window — Codex's install
    /// finished or failed in the background: the open window shows it.
    public static func agentIntegrationsChanged() {
        current?.render()
    }

    public let settings: AppSettings
    /// The `AdwPreferencesWindow`.
    public let window: UnsafeMutablePointer<GtkWidget>

    // Rows and their controls, kept for `render` and for tests, which drive
    // them through their widgets' own setters.
    let themeRow: UnsafeMutablePointer<GtkWidget>
    let languageRow: UnsafeMutablePointer<GtkWidget>
    /// "Relaunch Terminal to apply the language change." and its button,
    /// shown while the chosen language is not the running one.
    let relaunchRow: UnsafeMutablePointer<GtkWidget>
    let relaunchButton: UnsafeMutablePointer<GtkWidget>
    let toolbarRow: UnsafeMutablePointer<GtkWidget>
    let darkThemeRow: UnsafeMutablePointer<GtkWidget>
    let lightThemeRow: UnsafeMutablePointer<GtkWidget>
    let familyRow: UnsafeMutablePointer<GtkWidget>
    let fontButton: UnsafeMutablePointer<GtkWidget>
    let fontSizeSpin: UnsafeMutablePointer<GtkWidget>
    let sidebarFontSizeSpin: UnsafeMutablePointer<GtkWidget>
    let cursorShapeRow: UnsafeMutablePointer<GtkWidget>
    let previewLabels: [UnsafeMutablePointer<GtkWidget>]
    /// The chosen themes as miniature windows, under their pickers.
    let themePreview = ThemePreviewStrip()
    let resetButton: UnsafeMutablePointer<GtkWidget>
    /// "Let coding agents coordinate panes", and where its failures show;
    /// nil without `agentIntegrations`.
    private(set) var agentIntegrationsSwitch: UnsafeMutablePointer<GtkWidget>?
    private(set) var agentIntegrationsProblem: UnsafeMutablePointer<GtkWidget>?
    /// Why the last flip of that switch did not happen, until the next.
    private(set) var agentIntegrationsError = ""
    /// Each on/off setting's `GtkSwitch`.
    private(set) var switches: [ReferenceWritableKeyPath<AppSettings, Bool>: UnsafeMutablePointer<GtkWidget>] = [:]

    private let darkThemeNames: OpaquePointer
    private let lightThemeNames: OpaquePointer
    /// A font map made after the app registered its bundled fonts, so the
    /// chooser and the preview see JetBrains Mono even where GTK's default
    /// map was built before that registration.
    private let fontMap: OpaquePointer
    /// Set while `render` moves the rows to the model's values.
    private var isRendering = false

    /// The text the macOS preview draws: prompt-like output, Powerline and
    /// Nerd Font symbols from the bundled symbols font, then a bold line.
    static let previewLines: [(text: String, bold: Bool)] = [
        ("terminal ❯ echo \"the quick brown fox\" 0O 1lI", false),
        ("\u{E0A0} main \u{E0B0} ~/dev/terminal \u{E711} \u{F024B} \u{F0A7D}", false),
        ("bold — permission denied (os error 13)", true),
    ]

    /// Shows the open settings window, moved over `parent`, or opens one
    /// there.
    @discardableResult
    public static func present(
        settings: AppSettings, parent: UnsafeMutablePointer<GtkWindow>?
    ) -> SettingsWindow {
        let window = reusing(settings: settings, parent: parent)
        window.present()
        return window
    }

    /// `present`'s window, not yet shown: the open one over `parent` now,
    /// or a new one.
    static func reusing(settings: AppSettings, parent: UnsafeMutablePointer<GtkWindow>?) -> SettingsWindow {
        if let current, current.settings === settings {
            current.setParent(parent)
            return current
        }
        current?.close()
        return SettingsWindow(settings: settings, parent: parent)
    }

    /// Builds the window without showing it. Prefer `present(settings:parent:)`,
    /// which keeps to one window; this becomes `current` either way.
    public init(settings: AppSettings, parent: UnsafeMutablePointer<GtkWindow>?) {
        self.settings = settings
        fontMap = OpaquePointer(pango_cairo_font_map_new())!

        window = adw_preferences_window_new()!
        let gtkWindow = terminal_gtk_window(window)
        gtk_window_set_title(gtkWindow, SettingsText.settings)
        // macOS sizes the form 440 points wide and at most 600 tall; libadwaita
        // rows need a little more width for their help text.
        gtk_window_set_default_size(gtkWindow, 560, 640)
        // Over its window, as a dialog is, but not destroyed with it, and
        // not modal — both of which `AdwPreferencesWindow`'s own template
        // asks for. A modal window in GTK 4 holds every window of the app,
        // and Settings is macOS's non-modal window: a zoom key in a
        // terminal, or another window's work, goes on while it is open.
        gtk_window_set_destroy_with_parent(gtkWindow, 0)
        gtk_window_set_modal(gtkWindow, 0)
        if let parent { gtk_window_set_transient_for(gtkWindow, parent) }

        darkThemeNames = gtk_string_list_new(nil)
        lightThemeNames = gtk_string_list_new(nil)
        themeRow = Self.comboRow(SettingsText.theme, items: AppTheme.allCases.map(SettingsText.title(of:)))
        languageRow = Self.comboRow(SettingsText.language, items: AppLanguage.allCases.map(SettingsText.title(of:)))
        relaunchRow = Self.actionRow(SettingsText.relaunchToApplyLanguage)
        relaunchButton = gtk_button_new_with_label(SettingsText.relaunch)!
        gtk_widget_set_valign(relaunchButton, GTK_ALIGN_CENTER)
        Self.addSuffix(relaunchButton, to: relaunchRow)
        toolbarRow = Self.comboRow(
            SettingsText.toolbar, items: ToolbarVisibility.allCases.map(SettingsText.title(of:))
        )
        darkThemeRow = Self.comboRow(SettingsText.darkTheme, model: darkThemeNames)
        lightThemeRow = Self.comboRow(SettingsText.lightTheme, model: lightThemeNames)
        cursorShapeRow = Self.comboRow(
            SettingsText.cursorShape, items: TerminalCursorShape.allCases.map(SettingsText.title(of:))
        )

        fontButton = gtk_font_button_new()!
        familyRow = Self.actionRow(SettingsText.family)
        fontSizeSpin = Self.spinButton(AppSettings.fontSizeRange, accessibleLabel: SettingsText.size)
        sidebarFontSizeSpin = Self.spinButton(
            AppSettings.sidebarFontSizeRange, accessibleLabel: SettingsText.sidebarFontSize
        )
        previewLabels = Self.previewLines.map { line in
            let label = Widgets.label(line.text, classes: [CSSClass.monospace])
            gtk_label_set_selectable(terminal_gtk_label(label), 1)
            return label
        }
        resetButton = gtk_button_new_with_label(SettingsText.resetToDefaults)!

        buildPage()
        installCloseShortcuts()
        Ownership.attach(self, to: window)
        GObjectSignal.connect(window, "destroy") { [weak self] in
            if let self, Self.current === self { Self.current = nil }
        }
        Self.current = self
        connectRows()
        settings.observe(owner: window) { [weak self] in self?.render() }
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(fontMap))
        g_object_unref(UnsafeMutableRawPointer(darkThemeNames))
        g_object_unref(UnsafeMutableRawPointer(lightThemeNames))
    }

    public func present() {
        gtk_window_present(terminal_gtk_window(window))
    }

    /// The window it sits over and is grouped with, nil for none.
    public var parent: UnsafeMutablePointer<GtkWindow>? {
        gtk_window_get_transient_for(terminal_gtk_window(window))
    }

    /// Sits over `parent` from now on — or, while a modal window of its own
    /// is open over it, once that has closed (`isMovePending`): the
    /// relaunch alert, or the font button's chooser, which GTK 4.6 makes
    /// modal and hides rather than destroys when it is answered.
    ///
    /// The parent is also the window group: the app gives each window one
    /// of its own, so a prompt blocks only its window, and a window made
    /// transient for another joins that one's group. A modal window holds
    /// input in the group it was in when it was shown, and moving Settings
    /// leaves its alert behind in the old one. On GTK 4.6 that lets
    /// Settings take keys and clicks under its own alert, while the window
    /// it left stays blocked by an alert that is no longer over it. So
    /// Settings stays where it is until the alert closes. A parent that
    /// goes meanwhile only drops it; the alert's group, and its hold on
    /// Settings, go on until the alert closes.
    func setParent(_ parent: UnsafeMutablePointer<GtkWindow>?, ignoring closing: UnsafeMutableRawPointer? = nil) {
        if let child = openModalChild(ignoring: closing) {
            pendingMove = PendingMove(parent: parent)
            moveWhenClosed(child)
            return
        }
        pendingMove = nil
        guard self.parent != parent else { return }
        gtk_window_set_transient_for(terminal_gtk_window(window), parent)
    }

    /// Whether a move to another window waits for a modal window of
    /// Settings' own to close.
    public var isMovePending: Bool { pendingMove != nil }

    /// Where `setParent` is to put it once its modal window has closed.
    private struct PendingMove {
        let parent: UnsafeMutablePointer<GtkWindow>?
    }

    private var pendingMove: PendingMove?
    /// The modal windows a pending move is waiting on, each watched once.
    private var watchedChildren: Set<UnsafeMutableRawPointer> = []

    /// The window it sits over, or is to once a pending move happens.
    private var intendedParent: UnsafeMutablePointer<GtkWindow>? {
        if let pendingMove { return pendingMove.parent }
        return parent
    }

    /// A visible modal window over this one — an alert of its own — other
    /// than `closing`, one going away.
    private func openModalChild(ignoring closing: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<GtkWindow>? {
        let own = terminal_gtk_window(window)
        let toplevels = gtk_window_list_toplevels()
        defer { g_list_free(toplevels) }
        var node = toplevels
        while let current = node {
            if let candidate = current.pointee.data.flatMap({ terminal_gtk_window($0) }), candidate != own,
               UnsafeMutableRawPointer(candidate) != closing,
               gtk_window_get_transient_for(candidate) == own, gtk_window_get_modal(candidate) != 0,
               gtk_widget_get_visible(terminal_gtk_widget(candidate)) != 0 {
                return candidate
            }
            node = current.pointee.next
        }
        return nil
    }

    /// Makes the pending move once `child` is hidden or destroyed — and no
    /// other modal window of Settings' is open by then.
    private func moveWhenClosed(_ child: UnsafeMutablePointer<GtkWindow>) {
        let key = UnsafeMutableRawPointer(child)
        guard watchedChildren.insert(key).inserted else { return }
        // `child` no longer counts, whether or not GTK says it is hidden yet.
        let settle: @MainActor () -> Void = { [weak self] in
            guard let self, let pendingMove else { return }
            setParent(pendingMove.parent, ignoring: key)
        }
        GObjectSignal.onNotify(key, property: "visible") {
            guard gtk_widget_get_visible(terminal_gtk_widget(key)) == 0 else { return }
            settle()
        }
        GObjectSignal.connect(key, "destroy") { [weak self] in
            self?.watchedChildren.remove(key)
            settle()
        }
    }

    /// `closing` is about to go while the app runs on: if this sits over
    /// it, or is to, it moves to `successor` — GTK would only drop the
    /// parent, and the window manager then places and stacks it as a
    /// window of its own.
    public func parentWillClose(
        _ closing: UnsafeMutablePointer<GtkWindow>, successor: UnsafeMutablePointer<GtkWindow>?
    ) {
        guard intendedParent == closing else { return }
        setParent(successor == closing ? nil : successor)
    }

    /// Closes and destroys the window, which releases this controller.
    public func close() {
        if Self.current === self { Self.current = nil }
        gtk_window_destroy(terminal_gtk_window(window))
    }

    // MARK: - Building

    private func buildPage() {
        let page = adw_preferences_page_new()!
        let addGroup: (String?, String?, [UnsafeMutablePointer<GtkWidget>]) -> Void = { title, description, rows in
            let group = adw_preferences_group_new()!
            let typed = terminal_gtk_adw_preferences_group(group)
            if let title { adw_preferences_group_set_title(typed, title) }
            if let description { adw_preferences_group_set_description(typed, description) }
            for row in rows { adw_preferences_group_add(typed, row) }
            adw_preferences_page_add(terminal_gtk_adw_preferences_page(page), typed)
        }

        addGroup(SettingsText.appearance, nil, [themeRow, languageRow, toolbarRow, relaunchRow])
        addGroup(SettingsText.colors, SettingsText.colorsDescription, [darkThemeRow, lightThemeRow, themePreview.widget])

        let chooser = terminal_gtk_font_chooser(fontButton)
        gtk_font_chooser_set_level(chooser, GTK_FONT_CHOOSER_LEVEL_FAMILY)
        gtk_font_chooser_set_font_map(chooser, UnsafeMutablePointer(fontMap))
        terminal_font_chooser_restrict_to_monospace(chooser)
        gtk_font_button_set_use_font(terminal_gtk_font_button(fontButton), 1)
        gtk_font_button_set_use_size(terminal_gtk_font_button(fontButton), 0)
        gtk_font_button_set_title(terminal_gtk_font_button(fontButton), SettingsText.family)
        gtk_widget_set_valign(fontButton, GTK_ALIGN_CENTER)
        Widgets.setAccessibleLabel(fontButton, SettingsText.family)
        Self.addSuffix(fontButton, to: familyRow)
        addGroup(SettingsText.font, nil, [familyRow, Self.suffixRow(SettingsText.size, fontSizeSpin)])
        addGroup(SettingsText.sidebar, nil, [Self.suffixRow(SettingsText.fontSize, sidebarFontSizeSpin)])

        // A card, as the group's rows are, holding plain labels.
        for label in previewLabels {
            gtk_widget_set_font_map(label, UnsafeMutablePointer(fontMap))
            gtk_widget_set_margin_start(label, 12)
            gtk_widget_set_margin_end(label, 12)
        }
        gtk_widget_set_margin_top(previewLabels[0], 10)
        gtk_widget_set_margin_bottom(previewLabels[previewLabels.count - 1], 10)
        let preview = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 6, previewLabels, classes: [CSSClass.card])
        addGroup(SettingsText.preview, nil, [preview])

        addGroup(SettingsText.terminal, nil, [
            cursorShapeRow,
            switchRow(\.cursorBlinking, SettingsText.blinkCursor, help: SettingsText.blinkCursorHelp),
            switchRow(\.fontThicken, SettingsText.thickenFontStrokes, help: SettingsText.thickenFontStrokesHelp),
            switchRow(\.pasteProtection, SettingsText.pasteProtection, help: SettingsText.pasteProtectionHelp),
            switchRow(\.restoreTerminalHistory, SettingsText.restoreHistory, help: SettingsText.restoreHistoryHelp),
        ])
        addGroup(SettingsText.textEditing, nil, [switchRow(\.wrapLines, SettingsText.wrapLines, help: nil)])
        addGroup(SettingsText.agents, nil, [
            switchRow(
                \.remoteAgentDiscovery, SettingsText.remoteAgentDiscovery,
                help: SettingsText.remoteAgentDiscoveryHelp
            ),
        ] + agentIntegrationRows() + [
            switchRow(\.resumeAgentsOnRestore, SettingsText.resumeAgents, help: SettingsText.resumeAgentsHelp),
        ])

        gtk_widget_set_halign(resetButton, GTK_ALIGN_END)
        addGroup(nil, nil, [resetButton])

        adw_preferences_window_add(
            terminal_gtk_adw_preferences_window(window), terminal_gtk_adw_preferences_page(page)
        )
    }

    /// Ctrl+W, the GNOME key for closing a window — ⌘W on macOS — and
    /// Escape, as a dialog closes. Bubble phase on the window, so a focused
    /// search entry or open combo popover takes Escape first. The window is
    /// not an application window, so the app's own accelerators (Ctrl+Shift+W
    /// and the rest) never fire in it.
    private func installCloseShortcuts() {
        let controller = gtk_shortcut_controller_new()!
        let typed = terminal_gtk_shortcut_controller(UnsafeMutableRawPointer(controller))
        for trigger in ["<Control>w", "Escape"] {
            let shortcut = gtk_shortcut_new(
                gtk_shortcut_trigger_parse_string(trigger), gtk_named_action_new("window.close")
            )
            gtk_shortcut_controller_add_shortcut(typed, shortcut)
        }
        gtk_widget_add_controller(window, terminal_gtk_event_controller(UnsafeMutableRawPointer(controller)))
    }

    private static func actionRow(_ title: String) -> UnsafeMutablePointer<GtkWidget> {
        let row = adw_action_row_new()!
        adw_preferences_row_set_title(terminal_gtk_adw_preferences_row(row), title)
        return row
    }

    private static func addSuffix(_ control: UnsafeMutablePointer<GtkWidget>, to row: UnsafeMutablePointer<GtkWidget>) {
        let typed = terminal_gtk_adw_action_row(row)
        adw_action_row_add_suffix(typed, control)
        adw_action_row_set_activatable_widget(typed, control)
    }

    private static func suffixRow(
        _ title: String, _ control: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget> {
        let row = actionRow(title)
        addSuffix(control, to: row)
        return row
    }

    private static func comboRow(_ title: String, items: [String]) -> UnsafeMutablePointer<GtkWidget> {
        let list = gtk_string_list_new(nil)!
        for item in items { gtk_string_list_append(list, item) }
        let row = comboRow(title, model: list)
        g_object_unref(UnsafeMutableRawPointer(list))
        return row
    }

    private static func comboRow(_ title: String, model: OpaquePointer) -> UnsafeMutablePointer<GtkWidget> {
        let row = adw_combo_row_new()!
        adw_preferences_row_set_title(terminal_gtk_adw_preferences_row(row), title)
        adw_combo_row_set_model(terminal_gtk_adw_combo_row(row), terminal_g_list_model(UnsafeMutableRawPointer(model)))
        return row
    }

    private static func spinButton(
        _ range: ClosedRange<Double>, accessibleLabel: String
    ) -> UnsafeMutablePointer<GtkWidget> {
        // Whole points, as the macOS slider and stepper step. The range is
        // the model's, so the control clamps exactly where the model does.
        let spin = gtk_spin_button_new_with_range(range.lowerBound, range.upperBound, 1)!
        gtk_spin_button_set_digits(terminal_gtk_spin_button(spin), 0)
        gtk_spin_button_set_numeric(terminal_gtk_spin_button(spin), 1)
        gtk_widget_set_valign(spin, GTK_ALIGN_CENTER)
        Widgets.setAccessibleLabel(spin, accessibleLabel)
        return spin
    }

    /// A row with a switch for one on/off setting, its macOS help text as
    /// the subtitle.
    private func switchRow(
        _ keyPath: ReferenceWritableKeyPath<AppSettings, Bool>, _ title: String, help: String?
    ) -> UnsafeMutablePointer<GtkWidget> {
        let row = Self.actionRow(title)
        if let help { adw_action_row_set_subtitle(terminal_gtk_adw_action_row(row), help) }
        let control = gtk_switch_new()!
        gtk_widget_set_valign(control, GTK_ALIGN_CENTER)
        Widgets.setAccessibleLabel(control, title)
        Self.addSuffix(control, to: row)
        switches[keyPath] = control
        return row
    }

    /// "Let coding agents coordinate panes" and, under it, why the last
    /// change did not happen or Codex's install did not finish — shown with
    /// the setting off too, as macOS does: a removal that failed leaves
    /// Terminal's plugin in Codex.
    private func agentIntegrationRows() -> [UnsafeMutablePointer<GtkWidget>] {
        guard let control = Self.agentIntegrations else { return [] }
        let row = Self.actionRow(SettingsText.agentIntegrations)
        adw_action_row_set_subtitle(terminal_gtk_adw_action_row(row), SettingsText.agentIntegrationsHelp)
        let toggle = gtk_switch_new()!
        gtk_widget_set_valign(toggle, GTK_ALIGN_CENTER)
        Widgets.setAccessibleLabel(toggle, SettingsText.agentIntegrations)
        Self.addSuffix(toggle, to: row)
        GObjectSignal.onNotify(toggle, property: "active") { [weak self] in
            guard let self, !isRendering else { return }
            let isOn = gtk_switch_get_active(terminal_gtk_switch(toggle)) != 0
            guard isOn != settings.aiEnabled else { return }
            // The installers decide; the setting is recorded only once they
            // succeeded, so it never claims an install that did not happen.
            agentIntegrationsError = control.setEnabled(isOn) ?? ""
            render()
        }
        // Plain text: the reasons name paths, and a path is not markup.
        let problem = Widgets.label("", classes: [CSSClass.error], wraps: true)
        gtk_widget_set_margin_start(problem, 12)
        gtk_widget_set_margin_end(problem, 12)
        gtk_widget_set_margin_top(problem, 6)
        gtk_widget_set_margin_bottom(problem, 6)
        gtk_widget_set_visible(problem, 0)
        agentIntegrationsSwitch = toggle
        agentIntegrationsProblem = problem
        return [row, problem]
    }

    // MARK: - Rows to model

    private func connectRows() {
        GObjectSignal.onNotify(themeRow, property: "selected") { [weak self] in
            guard let self, !isRendering,
                  let theme = Self.element(of: AppTheme.allCases, at: Self.selected(themeRow)),
                  settings.theme != theme
            else { return }
            settings.theme = theme
        }
        GObjectSignal.onNotify(languageRow, property: "selected") { [weak self] in
            guard let self, !isRendering,
                  let language = Self.element(of: AppLanguage.allCases, at: Self.selected(languageRow)),
                  settings.language != language
            else { return }
            settings.language = language
        }
        GObjectSignal.connect(relaunchButton, "clicked") { [weak self] in
            guard let self, let problem = Self.relaunch?() else { return }
            let parent = terminal_gtk_window(window)
            Task {
                _ = await Dialogs.confirm(
                    parent: parent, title: SettingsText.relaunchFailed, body: problem,
                    buttons: [DialogButton(SettingsText.ok, role: .cancel, isDefault: true)], type: GTK_MESSAGE_ERROR
                )
            }
        }
        GObjectSignal.onNotify(toolbarRow, property: "selected") { [weak self] in
            guard let self, !isRendering,
                  let visibility = Self.element(of: ToolbarVisibility.allCases, at: Self.selected(toolbarRow)),
                  settings.toolbarVisibility != visibility
            else { return }
            settings.toolbarVisibility = visibility
        }
        GObjectSignal.onNotify(darkThemeRow, property: "selected") { [weak self] in
            guard let self, !isRendering, let name = selectedName(darkThemeRow, in: darkThemeNames),
                  settings.themeDark != name
            else { return }
            settings.themeDark = name
        }
        GObjectSignal.onNotify(lightThemeRow, property: "selected") { [weak self] in
            guard let self, !isRendering, let name = selectedName(lightThemeRow, in: lightThemeNames),
                  settings.themeLight != name
            else { return }
            settings.themeLight = name
        }
        GObjectSignal.onNotify(cursorShapeRow, property: "selected") { [weak self] in
            guard let self, !isRendering,
                  let shape = Self.element(of: TerminalCursorShape.allCases, at: Self.selected(cursorShapeRow)),
                  settings.cursorShape != shape
            else { return }
            settings.cursorShape = shape
        }
        GObjectSignal.onNotify(fontButton, property: "font-desc") { [weak self] in
            guard let self, !isRendering, let family = chosenFamily() else { return }
            // The bundled family is the empty setting, as the macOS picker
            // tags it, so the file stays the same as a Mac would write it.
            let value = family == PaneFont.bundledFamily ? "" : family
            if settings.fontFamily != value { settings.fontFamily = value }
        }
        GObjectSignal.connect(fontSizeSpin, "value-changed") { [weak self] in
            guard let self, !isRendering else { return }
            let value = gtk_spin_button_get_value(terminal_gtk_spin_button(fontSizeSpin))
            if settings.fontSize != value { settings.fontSize = value }
        }
        GObjectSignal.connect(sidebarFontSizeSpin, "value-changed") { [weak self] in
            guard let self, !isRendering else { return }
            let value = gtk_spin_button_get_value(terminal_gtk_spin_button(sidebarFontSizeSpin))
            if settings.sidebarFontSize != value { settings.sidebarFontSize = value }
        }
        for (keyPath, control) in switches {
            GObjectSignal.onNotify(control, property: "active") { [weak self] in
                guard let self, !isRendering else { return }
                let isOn = gtk_switch_get_active(terminal_gtk_switch(control)) != 0
                if settings[keyPath: keyPath] != isOn { settings[keyPath: keyPath] = isOn }
            }
        }
        GObjectSignal.connect(resetButton, "clicked") { [weak self] in
            guard let self else { return }
            settings.resetToDefaults()
            // The model cannot uninstall; macOS's reset turns the agent
            // integrations off too, and so does this.
            if settings.aiEnabled, let control = Self.agentIntegrations {
                agentIntegrationsError = control.setEnabled(false) ?? ""
                render()
            }
        }
    }

    private static func selected(_ row: UnsafeMutablePointer<GtkWidget>) -> UInt32 {
        adw_combo_row_get_selected(terminal_gtk_adw_combo_row(row))
    }

    private static func element<T>(of all: [T], at index: UInt32) -> T? {
        index < all.count ? all[Int(index)] : nil
    }

    private func selectedName(_ row: UnsafeMutablePointer<GtkWidget>, in list: OpaquePointer) -> String? {
        let index = Self.selected(row)
        guard index < g_list_model_get_n_items(terminal_g_list_model(UnsafeMutableRawPointer(list))),
              let name = gtk_string_list_get_string(list, index)
        else { return nil }
        return String(cString: name)
    }

    /// The family the font button holds, from its description: set both by
    /// the chooser dialog and by `render`.
    func chosenFamily() -> String? {
        guard let description = gtk_font_chooser_get_font_desc(terminal_gtk_font_chooser(fontButton)) else {
            return nil
        }
        defer { pango_font_description_free(description) }
        return pango_font_description_get_family(description).map { String(cString: $0) }
    }

    // MARK: - Model to rows

    /// Moves every row to the model's value. Each setter is skipped when the
    /// row already shows it, so nothing a user is touching is reset under
    /// them.
    private func render() {
        isRendering = true
        defer { isRendering = false }

        if let toggle = agentIntegrationsSwitch, let problem = agentIntegrationsProblem {
            let isOn: gboolean = settings.aiEnabled ? 1 : 0
            if gtk_switch_get_active(terminal_gtk_switch(toggle)) != isOn {
                gtk_switch_set_active(terminal_gtk_switch(toggle), isOn)
            }
            let text = [agentIntegrationsError, Self.agentIntegrations?.problem() ?? ""]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            gtk_label_set_text(terminal_gtk_label(problem), text)
            gtk_widget_set_visible(problem, text.isEmpty ? 0 : 1)
        }

        setSelected(themeRow, AppTheme.allCases.firstIndex(of: settings.theme))
        setSelected(languageRow, AppLanguage.allCases.firstIndex(of: settings.language))
        gtk_widget_set_visible(relaunchRow, settings.languageRequiresRelaunch ? 1 : 0)
        gtk_widget_set_visible(relaunchButton, Self.relaunch == nil ? 0 : 1)
        setSelected(toolbarRow, ToolbarVisibility.allCases.firstIndex(of: settings.toolbarVisibility))
        let toolbarHelp = SettingsText.description(of: settings.toolbarVisibility)
        if adw_action_row_get_subtitle(terminal_gtk_adw_action_row(toolbarRow)).map({ String(cString: $0) }) != toolbarHelp {
            adw_action_row_set_subtitle(terminal_gtk_adw_action_row(toolbarRow), toolbarHelp)
        }
        renderThemePicker(darkThemeRow, list: darkThemeNames, selected: settings.themeDark, dark: true)
        renderThemePicker(lightThemeRow, list: lightThemeNames, selected: settings.themeLight, dark: false)
        themePreview.show(dark: settings.themeDark, light: settings.themeLight)
        setSelected(cursorShapeRow, TerminalCursorShape.allCases.firstIndex(of: settings.cursorShape))

        let family = settings.fontFamily.isEmpty ? PaneFont.bundledFamily : settings.fontFamily
        if chosenFamily() != family {
            let description = pango_font_description_new()!
            pango_font_description_set_family(description, family)
            pango_font_description_set_size(description, Int32(settings.fontSize * Double(PANGO_SCALE)))
            gtk_font_chooser_set_font_desc(terminal_gtk_font_chooser(fontButton), description)
            pango_font_description_free(description)
        }
        let subtitle = settings.fontFamily.isEmpty ? SettingsText.bundled(PaneFont.bundledFamily) : ""
        adw_action_row_set_subtitle(terminal_gtk_adw_action_row(familyRow), subtitle)

        setValue(fontSizeSpin, settings.fontSize)
        setValue(sidebarFontSizeSpin, settings.sidebarFontSize)
        for (keyPath, control) in switches {
            let isOn: gboolean = settings[keyPath: keyPath] ? 1 : 0
            if gtk_switch_get_active(terminal_gtk_switch(control)) != isOn {
                gtk_switch_set_active(terminal_gtk_switch(control), isOn)
            }
        }
        // The family the pane would really draw with: an unknown or
        // missing one falls back as `PaneFont` resolves it.
        renderPreview(family: PaneFont(family: settings.fontFamily, size: CGFloat(settings.fontSize)).family)
        gtk_widget_set_sensitive(resetButton, isAtDefaults ? 0 : 1)
    }

    private func setSelected(_ row: UnsafeMutablePointer<GtkWidget>, _ index: Int?) {
        guard let index, Self.selected(row) != UInt32(index) else { return }
        adw_combo_row_set_selected(terminal_gtk_adw_combo_row(row), UInt32(index))
    }

    private func setValue(_ spin: UnsafeMutablePointer<GtkWidget>, _ value: Double) {
        let typed = terminal_gtk_spin_button(spin)
        if gtk_spin_button_get_value(typed) != value { gtk_spin_button_set_value(typed, value) }
    }

    /// Rebuilds a theme picker's list only when its entries change — a saved
    /// name the catalog no longer has comes and goes — and notes such a
    /// name. `AppSettings` replaces a name Settings does not offer when it
    /// loads, so that takes a `ThemeNames` entry the catalog has lost.
    private func renderThemePicker(
        _ row: UnsafeMutablePointer<GtkWidget>, list: OpaquePointer, selected: String, dark: Bool
    ) {
        let names = ThemeCatalog.pickerNames(selected: selected, dark: dark)
        let model = terminal_g_list_model(UnsafeMutableRawPointer(list))
        let count = g_list_model_get_n_items(model)
        let current = (0..<count).map { String(cString: gtk_string_list_get_string(list, $0)) }
        if current != names {
            withCStrings(names) { gtk_string_list_splice(list, 0, count, $0) }
        }
        setSelected(row, names.firstIndex(of: selected))
        let note = ThemeCatalog.isDrawable(selected, dark: dark) ? "" : SettingsText.themeUnavailable
        adw_action_row_set_subtitle(terminal_gtk_adw_action_row(row), note)
    }

    /// The preview in the chosen family and size, through the same symbols
    /// fallback the pane uses. Pango attributes rather than CSS, so a family
    /// name is never pasted into a stylesheet.
    private func renderPreview(family: String) {
        for (label, line) in zip(previewLabels, Self.previewLines) {
            let description = pango_font_description_new()!
            pango_font_description_set_family(description, "\(family),\(PaneFont.symbolsFamily)")
            pango_font_description_set_absolute_size(description, settings.fontSize * Double(PANGO_SCALE))
            pango_font_description_set_weight(description, line.bold ? PANGO_WEIGHT_BOLD : PANGO_WEIGHT_NORMAL)
            let attributes = pango_attr_list_new()!
            pango_attr_list_insert(attributes, pango_attr_font_desc_new(description))
            gtk_label_set_attributes(terminal_gtk_label(label), attributes)
            pango_attr_list_unref(attributes)
            pango_font_description_free(description)
        }
    }

    /// Whether `Reset to Defaults` would change nothing — every setting it
    /// resets, including the macOS-only ones a shared file may carry.
    var isAtDefaults: Bool {
        settings.fontFamily.isEmpty
            && settings.fontSize == AppSettings.defaultFontSize
            && settings.sidebarFontSize == AppSettings.defaultSidebarFontSize
            && !settings.fontThicken
            && settings.theme == .system
            && settings.language == .system
            && settings.themeDark == ThemeNames.defaultDark
            && settings.themeLight == ThemeNames.defaultLight
            && settings.toolbarVisibility == AppSettings.defaultToolbarVisibility
            && settings.cursorShape == .block
            && settings.cursorBlinking
            && !settings.macosOptionAsAlt
            && !settings.pasteProtection
            && !settings.wrapLines
            && settings.compareLineBlame
            && !settings.restoreTerminalHistory
            && settings.remoteAgentDiscovery
            && settings.resumeAgentsOnRestore
            && (!settings.aiEnabled || Self.agentIntegrations == nil)
            && settings.terminalBackend == AppSettings.fallbackTerminalBackend
            && !settings.denyProtectedFolders
    }
}

/// What the settings window needs of the app's agent integration
/// installers, which live in a piece it does not import.
public struct AgentIntegrationsControl {
    /// Installs or removes the integrations and, on success, records the
    /// setting. Nil on success; otherwise the reason, for the window.
    public var setEnabled: @MainActor (_ enabled: Bool) -> String?
    /// Why Codex's background install or removal did not finish; nil when
    /// it did.
    public var problem: @MainActor () -> String?

    public init(
        setEnabled: @escaping @MainActor (_ enabled: Bool) -> String?,
        problem: @escaping @MainActor () -> String? = { nil }
    ) {
        self.setEnabled = setEnabled
        self.problem = problem
    }
}

/// A NULL-terminated array of C strings, valid during `body`.
private func withCStrings<Result>(
    _ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>) -> Result
) -> Result {
    let copies = strings.map { strdup($0) }
    defer { copies.forEach { free($0) } }
    let array: [UnsafePointer<CChar>?] = copies.map { UnsafePointer($0) } + [nil]
    return array.withUnsafeBufferPointer { body($0.baseAddress!) }
}
