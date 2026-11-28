//
//  SettingsWindowTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkTestSupport
import PaneGlyphs
import Testing
import WorkspaceModel

@testable import ShellSettings

/// The settings window, built but never presented. Rows are driven through
/// their widgets' own setters — the calls a click ends in — and the model is
/// changed directly to see the rows follow.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct SettingsWindowTests {
    /// A window over a private settings file, closed when the test ends.
    private func withWindow(
        writing text: String? = nil, _ body: (SettingsWindow, AppSettings, TemporaryPaths) throws -> Void
    ) throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let problemsBefore = LogWatch.problems.count
        let settings = try temporary.settings(writing: text)
        let window = SettingsWindow(settings: settings, parent: nil)
        defer {
            window.close()
            drainMainLoop()
            #expect(LogWatch.problems.count == problemsBefore, "GLib warnings: \(LogWatch.problems)")
        }
        try body(window, settings, temporary)
    }

    private func selected(_ row: UnsafeMutablePointer<GtkWidget>) -> UInt32 {
        adw_combo_row_get_selected(terminal_gtk_adw_combo_row(row))
    }

    private func select(_ row: UnsafeMutablePointer<GtkWidget>, _ index: UInt32) {
        adw_combo_row_set_selected(terminal_gtk_adw_combo_row(row), index)
    }

    private func items(_ row: UnsafeMutablePointer<GtkWidget>) -> [String] {
        let model = adw_combo_row_get_model(terminal_gtk_adw_combo_row(row))!
        return (0..<g_list_model_get_n_items(model)).map { index in
            let item = g_list_model_get_item(model, index)!
            defer { g_object_unref(item) }
            return String(cString: gtk_string_object_get_string(terminal_gtk_string_object(item)))
        }
    }

    private func spinValue(_ spin: UnsafeMutablePointer<GtkWidget>) -> Double {
        gtk_spin_button_get_value(terminal_gtk_spin_button(spin))
    }

    private func setSpin(_ spin: UnsafeMutablePointer<GtkWidget>, _ value: Double) {
        gtk_spin_button_set_value(terminal_gtk_spin_button(spin), value)
    }

    private func isOn(_ control: UnsafeMutablePointer<GtkWidget>) -> Bool {
        gtk_switch_get_active(terminal_gtk_switch(control)) != 0
    }

    private func subtitle(_ row: UnsafeMutablePointer<GtkWidget>) -> String {
        adw_action_row_get_subtitle(terminal_gtk_adw_action_row(row)).map { String(cString: $0) } ?? ""
    }

    // MARK: - Rows reflect and write

    @Test func everySwitchReflectsAndWritesItsSetting() throws {
        try withWindow { window, settings, temporary in
            let expected: Set<ReferenceWritableKeyPath<AppSettings, Bool>> = [
                \.cursorBlinking, \.fontThicken, \.pasteProtection, \.restoreTerminalHistory, \.wrapLines,
                \.remoteAgentDiscovery, \.resumeAgentsOnRestore,
            ]
            #expect(Set(window.switches.keys) == expected)
            for (keyPath, control) in window.switches {
                let initial = settings[keyPath: keyPath]
                #expect(isOn(control) == initial)

                gtk_switch_set_active(terminal_gtk_switch(control), initial ? 0 : 1)
                #expect(settings[keyPath: keyPath] == !initial)
                drainMainLoop()
                #expect(isOn(control) == !initial)

                settings[keyPath: keyPath] = initial
                drainMainLoop()
                #expect(isOn(control) == initial)
            }
            settings.pasteProtection = true
            let file1 = try temporary.fileText()
            #expect(file1.contains("terminal.paste-protection = true\n"))
        }
    }

    @Test func theComboRowsReflectAndWriteTheirSettings() throws {
        try withWindow { window, settings, temporary in
            #expect(items(window.themeRow) == ["System", "Light", "Dark"])
            #expect(selected(window.themeRow) == 0)
            select(window.themeRow, 2)
            #expect(settings.theme == .dark)
            settings.theme = .light
            drainMainLoop()
            #expect(selected(window.themeRow) == 1)
            let file2 = try temporary.fileText()
            #expect(file2.contains("theme = \"light\"\n"))

            #expect(items(window.cursorShapeRow) == ["Block", "Bar", "Underline"])
            #expect(selected(window.cursorShapeRow) == 0)
            select(window.cursorShapeRow, 1)
            #expect(settings.cursorShape == .bar)
            settings.cursorShape = .underline
            drainMainLoop()
            #expect(selected(window.cursorShapeRow) == 2)

            #expect(items(window.darkThemeRow) == ThemeNames.dark)
            #expect(items(window.lightThemeRow) == ThemeNames.light)
            #expect(selected(window.darkThemeRow) == 0)
            #expect(subtitle(window.darkThemeRow).isEmpty)
        }
    }

    /// macOS's two pickers: the catalog per appearance, in its order, the
    /// file's choice selected, a choice written at once.
    @Test func eachPickerOffersItsAppearancesCatalog() throws {
        try withWindow(writing: "theme-dark = \"Dracula\"\nfont-size = 13\n") { window, settings, temporary in
            #expect(items(window.darkThemeRow) == ThemeNames.dark)
            #expect(selected(window.darkThemeRow) == UInt32(ThemeNames.dark.firstIndex(of: "Dracula")!))
            #expect(subtitle(window.darkThemeRow).isEmpty)

            select(window.darkThemeRow, UInt32(ThemeNames.dark.firstIndex(of: "Nord")!))
            #expect(settings.themeDark == "Nord")
            let file = try temporary.fileText()
            #expect(file.contains("theme-dark = \"Nord\""))
            select(window.lightThemeRow, UInt32(ThemeNames.light.firstIndex(of: "Tomorrow")!))
            #expect(settings.themeLight == "Tomorrow")

            settings.themeLight = "GitHub"
            drainMainLoop()
            #expect(items(window.lightThemeRow) == ThemeNames.light)
            #expect(selected(window.lightThemeRow) == UInt32(ThemeNames.light.firstIndex(of: "GitHub")!))
            // The miniatures under the pickers show the two choices.
            #expect(window.themePreview.names.dark == "Nord")
            #expect(window.themePreview.names.light == "GitHub")
        }
    }

    @Test func theSizesReflectWriteAndClamp() throws {
        try withWindow { window, settings, temporary in
            #expect(spinValue(window.fontSizeSpin) == 13)
            #expect(spinValue(window.sidebarFontSizeSpin) == 13)

            setSpin(window.fontSizeSpin, 18)
            #expect(settings.fontSize == 18)
            let file3 = try temporary.fileText()
            #expect(file3.contains("font-size = 18\n"))
            setSpin(window.sidebarFontSizeSpin, 11)
            #expect(settings.sidebarFontSize == 11)

            // The control's range is the model's: past it, the value the
            // model gets is the bound.
            setSpin(window.fontSizeSpin, 100)
            #expect(settings.fontSize == AppSettings.fontSizeRange.upperBound)
            setSpin(window.sidebarFontSizeSpin, 1)
            #expect(settings.sidebarFontSize == AppSettings.sidebarFontSizeRange.lowerBound)

            // The model's own clamping (zoom) shows in the row.
            settings.resetFontSize()
            for _ in 0..<30 { settings.adjustFontSize(by: 1) }
            drainMainLoop()
            #expect(spinValue(window.fontSizeSpin) == AppSettings.fontSizeRange.upperBound)
            settings.adjustFontSize(by: -5)
            drainMainLoop()
            #expect(spinValue(window.fontSizeSpin) == 27)
        }
    }

    @Test func theFontFamilyReflectsAndWrites() throws {
        try withWindow { window, settings, temporary in
            // Empty is the bundled family, named as macOS names it.
            #expect(window.chosenFamily() == PaneFont.bundledFamily)
            #expect(subtitle(window.familyRow) == "\(PaneFont.bundledFamily) (Bundled)")

            let description = pango_font_description_from_string("DejaVu Sans Mono 13")!
            gtk_font_chooser_set_font_desc(terminal_gtk_font_chooser(window.fontButton), description)
            pango_font_description_free(description)
            #expect(settings.fontFamily == "DejaVu Sans Mono")
            let file4 = try temporary.fileText()
            #expect(file4.contains("font-family = \"DejaVu Sans Mono\"\n"))
            drainMainLoop()
            #expect(subtitle(window.familyRow).isEmpty)

            // Choosing the bundled family writes the empty setting back.
            let bundled = pango_font_description_from_string("\(PaneFont.bundledFamily) 13")!
            gtk_font_chooser_set_font_desc(terminal_gtk_font_chooser(window.fontButton), bundled)
            pango_font_description_free(bundled)
            #expect(settings.fontFamily.isEmpty)
            let file5 = try temporary.fileText()
            #expect(!file5.contains("font-family"))

            settings.fontFamily = "Liberation Mono"
            drainMainLoop()
            #expect(window.chosenFamily() == "Liberation Mono")
            // Following the model wrote nothing back.
            #expect(settings.fontFamily == "Liberation Mono")
        }
    }

    // MARK: - The model drives the rows

    @Test func resetToDefaultsMovesEveryRowAndDisablesItself() throws {
        try withWindow { window, settings, temporary in
            #expect(window.isAtDefaults)
            #expect(gtk_widget_get_sensitive(window.resetButton) == 0)

            select(window.themeRow, 2)
            select(window.cursorShapeRow, 2)
            setSpin(window.fontSizeSpin, 20)
            for control in window.switches.values {
                gtk_switch_set_active(terminal_gtk_switch(control), isOn(control) ? 0 : 1)
            }
            drainMainLoop()
            #expect(!window.isAtDefaults)
            #expect(gtk_widget_get_sensitive(window.resetButton) != 0)

            click(window.resetButton)
            drainMainLoop()
            #expect(window.isAtDefaults)
            #expect(selected(window.themeRow) == 0)
            #expect(selected(window.cursorShapeRow) == 0)
            #expect(spinValue(window.fontSizeSpin) == 13)
            for (keyPath, control) in window.switches {
                #expect(isOn(control) == settings[keyPath: keyPath])
            }
            #expect(gtk_widget_get_sensitive(window.resetButton) == 0)
            let file6 = try temporary.fileText()
            #expect(file6 == "font-size = 13\n")
        }
    }

    @Test func theWindowIsTheOnlyOneAndLeavesWhenClosed() throws {
        let temporary = TemporaryPaths()
        defer { temporary.remove() }
        let settings = try temporary.settings()
        weak var released: SettingsWindow?
        do {
            let window = SettingsWindow(settings: settings, parent: nil)
            released = window
            #expect(SettingsWindow.current === window)
            #expect(String(cString: gtk_window_get_title(terminal_gtk_window(window.window))) == "Settings")
            // Ctrl+W and Escape name the window's own close action, which
            // GtkWindow's class installs, parameterless. (Running it needs a
            // realized window, which these tests never make.)
            let parameter = try #require(terminal_widget_class_dup_action_parameter_type(window.window, "window.close"))
            #expect(String(cString: parameter).isEmpty)
            g_free(parameter)
            window.close()
        }
        drainMainLoop()
        #expect(SettingsWindow.current == nil)
        // The window owned its controller; destroying the window freed it.
        #expect(released == nil)
    }
    /// Settings is the app's, not one window's: asked for from a second
    /// window it moves over that one, and no window closing takes it along
    /// — another may be using it.
    @Test func itMovesToTheWindowAskingAndOutlivesTheWindowsItSatOver() throws {
        let temporary = TemporaryPaths()
        let settings = try temporary.settings()
        let first = try #require(terminal_gtk_window(gtk_window_new()))
        let second = try #require(terminal_gtk_window(gtk_window_new()))
        let opened = SettingsWindow.present(settings: settings, parent: first)
        let gtkWindow = terminal_gtk_window(opened.window)
        #expect(gtk_window_get_transient_for(gtkWindow) == first)
        #expect(gtk_window_get_destroy_with_parent(gtkWindow) == 0, "not destroyed with the window it opened over")
        #expect(gtk_window_get_modal(gtkWindow) == 0, "nor holding the app's other windows while open")

        let again = SettingsWindow.present(settings: settings, parent: second)
        #expect(again === opened, "still the one window")
        #expect(gtk_window_get_transient_for(gtkWindow) == second, "over the window that asked last")

        gtk_window_destroy(second)
        drainMainLoop()
        #expect(SettingsWindow.current === opened, "the window it sat over closing leaves it open")
        SettingsWindow.present(settings: settings, parent: first)
        gtk_window_destroy(first)
        drainMainLoop()
        #expect(SettingsWindow.current === opened, "and so does the one it first opened over")
        opened.close()
        drainMainLoop()
        #expect(SettingsWindow.current == nil)
    }

    /// The app names the window it moves to when its own closes.
    @Test func itMovesToTheSuccessorWhenItsWindowCloses() throws {
        let temporary = TemporaryPaths()
        let settings = try temporary.settings()
        let first = try #require(terminal_gtk_window(gtk_window_new()))
        let second = try #require(terminal_gtk_window(gtk_window_new()))
        let window = SettingsWindow(settings: settings, parent: first)
        window.parentWillClose(second, successor: first)
        #expect(window.parent == first, "another window closing changes nothing")
        window.parentWillClose(first, successor: second)
        #expect(window.parent == second)
        window.close()
        gtk_window_destroy(first)
        gtk_window_destroy(second)
        drainMainLoop()
    }

    /// Each app window is a window group of its own, and Settings is in the
    /// group of the window it sits over. A move while Settings' own modal
    /// alert is open would leave the alert's hold on input in the old
    /// group — Settings taking keys under its alert, the old window blocked
    /// by it — so the move waits for the alert to close, hidden or gone.
    @Test func aMoveWaitsForItsOwnModalAlertToClose() throws {
        let temporary = TemporaryPaths()
        let settings = try temporary.settings()
        let windows = try (0..<3).map { _ in try #require(terminal_gtk_window(gtk_window_new())) }
        for window in windows {
            let group = gtk_window_group_new()!
            gtk_window_group_add_window(group, window)
            g_object_unref(UnsafeMutableRawPointer(group))
        }
        let opened = SettingsWindow(settings: settings, parent: windows[0])
        let own = terminal_gtk_window(opened.window)
        #expect(gtk_window_get_group(own) == gtk_window_get_group(windows[0]), "in the group of the window it is over")

        func alert() throws -> UnsafeMutablePointer<GtkWindow> {
            let alert = try #require(terminal_gtk_window(gtk_window_new()))
            gtk_window_set_transient_for(alert, own)
            gtk_window_set_modal(alert, 1)
            gtk_widget_set_visible(terminal_gtk_widget(alert), 1)
            return alert
        }
        let first = try alert()
        opened.parentWillClose(windows[0], successor: windows[1])
        #expect(opened.isMovePending && opened.parent == windows[0], "it stays while its alert is open")
        // The window it is to move to closes too, before the alert does.
        opened.parentWillClose(windows[1], successor: windows[2])
        #expect(opened.isMovePending && opened.parent == windows[0])
        gtk_window_destroy(first)
        drainMainLoop()
        #expect(!opened.isMovePending && opened.parent == windows[2], "and moves once the alert has gone")
        #expect(gtk_window_get_group(own) == gtk_window_get_group(windows[2]), "into that window's group")

        // An alert hidden rather than destroyed — a chooser kept for next
        // time — lets the move go ahead too.
        let second = try alert()
        #expect(SettingsWindow.reusing(settings: settings, parent: windows[1]) === opened)
        #expect(opened.isMovePending && opened.parent == windows[2])
        gtk_widget_set_visible(terminal_gtk_widget(second), 0)
        drainMainLoop()
        #expect(!opened.isMovePending && opened.parent == windows[1])
        // With no alert open, a move is at once.
        opened.parentWillClose(windows[1], successor: windows[0])
        #expect(!opened.isMovePending && opened.parent == windows[0])

        gtk_window_destroy(second)
        opened.close()
        windows.forEach { gtk_window_destroy($0) }
        drainMainLoop()
    }

    // MARK: - The agent integrations

    @Test func theAgentIntegrationsSwitchRunsTheInstallersAndSaysWhyNot() throws {
        defer { SettingsWindow.agentIntegrations = nil }
        try withWindow { window, _, _ in
            #expect(window.agentIntegrationsSwitch == nil)
        }
        var calls: [Bool] = []
        var refusal: String?
        var codexProblem: String?
        var recorded: AppSettings?
        SettingsWindow.agentIntegrations = AgentIntegrationsControl(
            setEnabled: { enabled in
                calls.append(enabled)
                if let refusal { return refusal }
                recorded?.recordAIEnabled(enabled)
                return nil
            },
            problem: { codexProblem }
        )
        try withWindow { window, settings, temporary in
            recorded = settings
            let control = try #require(window.agentIntegrationsSwitch)
            let problem = try #require(window.agentIntegrationsProblem)
            #expect(!isOn(control))
            #expect(gtk_widget_get_visible(problem) == 0)

            gtk_switch_set_active(terminal_gtk_switch(control), 1)
            drainMainLoop()
            #expect(calls == [true])
            #expect(settings.aiEnabled)
            #expect(isOn(control))
            #expect(try temporary.fileText().contains("ai.enabled = true"))
            #expect(!window.isAtDefaults)

            // Refused: the setting stays, the switch goes back, the reason shows.
            refusal = "~/.config/opencode/plugins/terminal-agent-state.js is not managed by Terminal"
            gtk_switch_set_active(terminal_gtk_switch(control), 0)
            drainMainLoop()
            #expect(calls == [true, false])
            #expect(settings.aiEnabled)
            #expect(isOn(control))
            #expect(gtk_widget_get_visible(problem) != 0)
            #expect(String(cString: gtk_label_get_text(terminal_gtk_label(problem))) == refusal)

            // Codex's background problem, told after the fact.
            refusal = nil
            codexProblem = "`codex plugin add` failed: boom"
            SettingsWindow.agentIntegrationsChanged()
            #expect(String(cString: gtk_label_get_text(terminal_gtk_label(problem))).hasSuffix("boom"))

            // Reset to Defaults turns them off too, as on macOS.
            click(window.resetButton)
            drainMainLoop()
            #expect(calls.last == false)
            #expect(!settings.aiEnabled)
            #expect(!isOn(control))
        }
    }
}

/// Emits `GtkButton::clicked`, what a click ends in. `g_signal_emit_by_name`
/// is variadic, and GTK 4 has no `gtk_button_clicked`; `gtk_widget_activate`
/// defers the signal behind its press animation, which runs only on screen.
private func click(_ button: UnsafeMutablePointer<GtkWidget>) {
    var instance = GValue()
    g_value_init(&instance, terminal_object_type(button))
    g_value_set_object(&instance, button)
    g_signal_emitv(&instance, g_signal_lookup("clicked", terminal_object_type(button)), 0, nil)
    g_value_unset(&instance)
}

/// The family chooser's filter, on the system's own font list: what the
/// dialog lists. No display needed — Pango alone.
struct MonospaceFilterTests {
    @Test func onlyFixedPitchFamiliesPass() {
        let map = pango_cairo_font_map_new()!
        defer { g_object_unref(map) }
        var families: UnsafeMutablePointer<UnsafeMutablePointer<PangoFontFamily>?>?
        var count: Int32 = 0
        pango_font_map_list_families(map, &families, &count)
        defer { g_free(families) }
        var passed: [String: Bool] = [:]
        for index in 0..<Int(count) {
            guard let family = families?[index] else { continue }
            passed[String(cString: pango_font_family_get_name(family))] =
                terminal_font_filter_monospace(family, nil, nil) != 0
        }
        // fontconfig's aliases are listed as families too.
        #expect(passed["Monospace"] == true)
        #expect(passed["Sans"] == false)
        #expect(passed["Serif"] == false)
    }
}
