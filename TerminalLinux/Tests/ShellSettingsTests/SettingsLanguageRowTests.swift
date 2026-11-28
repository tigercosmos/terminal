//
//  SettingsLanguageRowTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkTestSupport
import Testing
import WorkspaceModel

@testable import ShellSettings

/// Settings → Appearance → Language and its Relaunch Terminal row, as
/// macOS's form has them: built but never presented, driven through the
/// rows' own setters. The relaunch is the app's (`SettingsWindow.relaunch`);
/// here a recorder stands in.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct SettingsLanguageRowTests {
    private func selected(_ row: UnsafeMutablePointer<GtkWidget>) -> UInt32 {
        adw_combo_row_get_selected(terminal_gtk_adw_combo_row(row))
    }

    private func items(_ row: UnsafeMutablePointer<GtkWidget>) -> [String] {
        let model = adw_combo_row_get_model(terminal_gtk_adw_combo_row(row))!
        return (0..<g_list_model_get_n_items(model)).map { index in
            let item = g_list_model_get_item(model, index)!
            defer { g_object_unref(item) }
            return String(cString: gtk_string_object_get_string(terminal_gtk_string_object(item)))
        }
    }

    private func isVisible(_ widget: UnsafeMutablePointer<GtkWidget>) -> Bool {
        gtk_widget_get_visible(widget) != 0
    }

    @Test func choosingALanguageSavesItAndOffersTheRelaunch() throws {
        let temporary = TemporaryPaths()
        let problemsBefore = LogWatch.problems.count
        let settings = try temporary.settings()
        var relaunches = 0
        SettingsWindow.relaunch = {
            relaunches += 1
            return nil
        }
        let window = SettingsWindow(settings: settings, parent: nil)
        defer {
            window.close()
            SettingsWindow.relaunch = nil
            drainMainLoop()
            #expect(LogWatch.problems.count == problemsBefore, "GLib warnings: \(LogWatch.problems)")
        }
        let row = window.languageRow

        // macOS's four, in its order, each by its own name.
        #expect(items(row) == ["System Default", "English", "简体中文", "日本語"])
        #expect(selected(row) == 0)
        #expect(!isVisible(window.relaunchRow), "nothing to relaunch for while the running language is chosen")
        #expect(window.isAtDefaults)

        adw_combo_row_set_selected(terminal_gtk_adw_combo_row(row), 3)
        #expect(settings.language == .japanese)
        drainMainLoop()
        #expect(try temporary.fileText().contains("AppleLanguages = [\"ja\"]\n"))
        #expect(isVisible(window.relaunchRow) && isVisible(window.relaunchButton))
        #expect(!window.isAtDefaults)

        terminal_button_emit_clicked(terminal_gtk_button(window.relaunchButton))
        #expect(relaunches == 1, "Relaunch Terminal runs the app's relaunch")

        // Back to the language it is running in: nothing waits any more.
        settings.language = .system
        drainMainLoop()
        #expect(selected(row) == 0)
        #expect(!isVisible(window.relaunchRow))

        settings.language = .simplifiedChinese
        settings.resetToDefaults()
        drainMainLoop()
        #expect(selected(row) == 0 && settings.language == .system, "Reset to Defaults resets the language")
        #expect(window.isAtDefaults)
    }

    /// Without the app's relaunch there is no button to press; the note
    /// still says what the choice waits for.
    @Test func withoutTheAppsRelaunchTheButtonIsHidden() throws {
        let temporary = TemporaryPaths()
        let settings = try temporary.settings(writing: "font-size = 13\nAppleLanguages = [\"en\"]\n")
        SettingsWindow.relaunch = nil
        let window = SettingsWindow(settings: settings, parent: nil)
        defer {
            window.close()
            drainMainLoop()
        }
        #expect(selected(window.languageRow) == 1)
        settings.language = .japanese
        drainMainLoop()
        #expect(isVisible(window.relaunchRow))
        #expect(!isVisible(window.relaunchButton))
    }
}
