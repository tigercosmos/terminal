//
//  SettingsToolbarRowTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkTestSupport
import Testing
import WorkspaceModel

@testable import ShellSettings

/// Settings → Appearance → Toolbar: macOS's picker for the repository bar,
/// built but never presented, driven through the row's own setter.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct SettingsToolbarRowTests {
    private func selected(_ row: UnsafeMutablePointer<GtkWidget>) -> UInt32 {
        adw_combo_row_get_selected(terminal_gtk_adw_combo_row(row))
    }

    private func subtitle(_ row: UnsafeMutablePointer<GtkWidget>) -> String {
        adw_action_row_get_subtitle(terminal_gtk_adw_action_row(row)).map { String(cString: $0) } ?? ""
    }

    private func items(_ row: UnsafeMutablePointer<GtkWidget>) -> [String] {
        let model = adw_combo_row_get_model(terminal_gtk_adw_combo_row(row))!
        return (0..<g_list_model_get_n_items(model)).map { index in
            let item = g_list_model_get_item(model, index)!
            defer { g_object_unref(item) }
            return String(cString: gtk_string_object_get_string(terminal_gtk_string_object(item)))
        }
    }

    @Test func theToolbarRowReflectsWritesAndExplainsItsSetting() throws {
        let temporary = TemporaryPaths()
        let problemsBefore = LogWatch.problems.count
        let settings = try temporary.settings()
        let window = SettingsWindow(settings: settings, parent: nil)
        defer {
            window.close()
            drainMainLoop()
            #expect(LogWatch.problems.count == problemsBefore, "GLib warnings: \(LogWatch.problems)")
        }
        let row = window.toolbarRow

        // macOS's three, in its order, starting at its default, Hide.
        #expect(items(row) == ["Auto", "Always Show", "Hide"])
        #expect(selected(row) == 2)
        #expect(subtitle(row) == "Keeps the toolbar hidden")

        adw_combo_row_set_selected(terminal_gtk_adw_combo_row(row), 0)
        #expect(settings.toolbarVisibility == .auto)
        drainMainLoop()
        #expect(subtitle(row) == "Shows the toolbar only in Git repositories")
        #expect(try temporary.fileText().contains("toolbar.visibility = \"auto\"\n"))

        // The model drives the row: the bar's own Hide, a reset.
        settings.toolbarVisibility = .always
        drainMainLoop()
        #expect(selected(row) == 1)
        #expect(subtitle(row) == "Shows the toolbar in every project")
        #expect(!window.isAtDefaults)
        settings.resetToDefaults()
        drainMainLoop()
        #expect(selected(row) == 2)
        #expect(window.isAtDefaults)
    }
}
