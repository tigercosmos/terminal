//
//  CompareScreenshotTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import WorkspaceModel

@testable import PanelCompare

/// Pictures of the panel for a person to look at, not assertions: the one
/// test here that presents a window, so it runs only when asked to, with
/// `COMPARE_PANEL_SHOTS=<directory>`, and never on the desktop's display.
/// Run it on an isolated Xvfb:
/// `DISPLAY=:89 GDK_BACKEND=x11 COMPARE_PANEL_SHOTS=/tmp/shots swift test --filter CompareScreenshotTests`.
///
/// The window is drawn by its own renderer into a texture (GSK), so nothing
/// reads the X server back.
@Suite(.serialized, .enabled("COMPARE_PANEL_SHOTS names a directory, on an isolated display") {
    await GtkTestDisplay.shotsDirectory(from: "COMPARE_PANEL_SHOTS") != nil && TestDisplay.check()
})
struct CompareScreenshotTests {
    @Test func panel() async throws {
        let directory = try #require(GtkTestDisplay.shotsDirectory(from: "COMPARE_PANEL_SHOTS"))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let styles = try #require(StyleSheets())
        _ = styles.loadStatic(".\(CSSClass.sidebar) { background-color: @sidebar_bg; } .content { background-color: @term_bg; }")

        let repo = try TestRepo.withChanges()
        try repo.write("Tests/Helpers/App.swift", "// a second App.swift, so the directory shows\n")
        try repo.write("assets/logo.bin", "\u{0}\u{1}binary")
        let services = PanelServices(workspace: Workspace())
        services.confirmHandler = { _ in false }
        let panel = ComparePanel(services: services)

        let panes = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: ["content"])
        gtk_widget_set_hexpand(panes, 1)
        let side = Widgets.box(GTK_ORIENTATION_VERTICAL, [panel.widget], classes: [CSSClass.sidebar])
        gtk_widget_set_size_request(side, 300, -1)
        let row = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [panes, side])
        let window = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(window), 560, 560)
        gtk_window_set_child(terminal_gtk_window(window), row)
        gtk_window_present(terminal_gtk_window(window))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }

        let manager = adw_style_manager_get_default()
        var first = true
        for (scheme, name) in [(ADW_COLOR_SCHEME_FORCE_DARK, "dark"), (ADW_COLOR_SCHEME_FORCE_LIGHT, "light")] {
            adw_style_manager_set_color_scheme(manager, scheme)
            _ = styles.apply(scheme == ADW_COLOR_SCHEME_FORCE_DARK
                ? ThemeColors(terminalBackground: "#1e1e1e", terminalForeground: "#d4d4d4", accent: "#3584e4",
                              added: "#2ec27e", removed: "#e01b24", sidebarBackground: "#252526")
                : ThemeColors(terminalBackground: "#ffffff", terminalForeground: "#1e1e1e", accent: "#3584e4",
                              added: "#26a269", removed: "#c01c28", sidebarBackground: "#f3f3f3"))
            if first {
                first = false
                panel.follow(localLocation(try Sandbox.directory("plain")))
                panel.setActive(true)
                _ = await waitUntil { !panel.model.isRefreshing && panel.model.hasResolvedList }
                await settle()
                snapshot(window, to: "\(directory)/compare-no-repo-\(name).png")

                panel.follow(localLocation(repo.path))
                _ = await waitUntil { panel.model.isRepo && !panel.model.isRefreshing }
            }
            panel.clearTarget()
            await settle()
            snapshot(window, to: "\(directory)/compare-prompt-\(name).png")

            panel.openPicker()
            await settle()
            snapshot(window, to: "\(directory)/compare-picker-\(name).png")
            panel.setPickerQuery("ma")
            await settle()
            snapshot(window, to: "\(directory)/compare-picker-query-\(name).png")

            panel.choose(.branch("main"))
            _ = await waitUntil { panel.model.target != nil && panel.model.hasResolvedList && !panel.model.isRefreshing }
            _ = await waitUntil { !panel.counts.isEmpty }
            await settle()
            snapshot(window, to: "\(directory)/compare-list-\(name).png")

            panel.setShowFilter(true)
            var filter = CompareFilter()
            filter.query = "needle("
            filter.useRegex = true
            panel.setFilter(filter)
            filter.include = "*.swift"
            panel.setFilter(filter)
            _ = await waitUntil { panel.globPassing != nil }
            await settle()
            snapshot(window, to: "\(directory)/compare-filter-\(name).png")
            filter.include = "*.nothing"
            panel.setFilter(filter)
            _ = await waitUntil { panel.fileStore.count == 0 }
            await settle()
            snapshot(window, to: "\(directory)/compare-filter-empty-\(name).png")
            panel.setShowFilter(false)

            panel.model.lastError = "fatal: unable to read tree 0123456789abcdef: the object is missing from this repository, so nothing was reverted. Review it and try again."
            await settle()
            snapshot(window, to: "\(directory)/compare-error-\(name).png")
            panel.model.lastError = nil

            // The row menu, opened from the keyboard path.
            if let entry = panel.model.entries.first(where: { $0.path == "Sources/App.swift" }),
               let row = panel.boundRows.values.first(where: { $0.item?.path == entry.path }) {
                let popover = panel.showMenu(for: entry, at: (40, 10), in: row.root)
                await settle()
                // A popover is a surface of its own, outside the window's
                // drawing: pictured by itself.
                if let popover { snapshot(popover, to: "\(directory)/compare-menu-\(name).png") }
                // On this test's own display: its clipboard is the Xvfb's.
                #expect(Widgets.activateAction(panel.widget, "compare.copy-relative-path"))
                if let popover { gtk_popover_popdown(terminal_gtk_popover(popover)) }
                await settle()
            }
        }
        panel.workspaceWillClose()
    }

    /// Runs the main loop and the main actor for a moment, so the window
    /// maps, lays out and draws.
    private func settle() async {
        await spin(400)
    }

    private func snapshot(_ widget: UnsafeMutablePointer<GtkWidget>, to path: String) {
        #expect(WidgetSnapshot.savePNG(of: widget, to: path))
    }
}
