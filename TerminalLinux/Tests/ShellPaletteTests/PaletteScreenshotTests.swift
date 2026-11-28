//
//  PaletteScreenshotTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellPalette

/// Pictures of the palette in light and dark, for a person to look at.
/// Runs only when `PALETTE_SHOTS_DIR` names a directory — and so only on a
/// display that variable's owner chose, never by default, and never the
/// desktop's — because it is the one test that shows windows.
@Suite(.serialized, .enabled("needs PALETTE_SHOTS_DIR and a display") {
    guard GtkTestDisplay.shotsDirectory(from: "PALETTE_SHOTS_DIR") != nil else { return false }
    return await TestDisplay.check()
})
struct PaletteScreenshotTests {
    @Test func lightAndDark() async throws {
        let directory = try #require(GtkTestDisplay.shotsDirectory(from: "PALETTE_SHOTS_DIR"))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        let root = try makeScratchDirectory("shots")
        for path in ["Sources/App/main.swift", "Sources/App/MainWindow.swift", "Sources/Model/Domain.swift",
                     "Tests/MainTests.swift", "docs/manual.md", "README.md", "Makefile"] {
            try write(path, in: root)
        }
        let (workspace, surfaces) = makeWorkspace(projects: 3)
        workspace.projects[0].rename(to: "website")
        workspace.projects[1].rename(to: "notes")
        workspace.projects[2].rename(to: "terminal")
        workspace.projects[2].setCustomDirectory(root)
        surfaces.setTitle("zsh <b>not bold</b>", of: workspace.projects[0].sessions.first)
        surfaces.cd(workspace.projects[0].sessions.first, to: AppPaths.home() + "/src/website")
        surfaces.setTitle("vim", of: workspace.projects[2].sessions.first)
        surfaces.cd(workspace.projects[2].sessions.first, to: root)
        workspace.setHook({ _ in }, for: .find)
        workspace.setHook({ _ in }, for: .settings)
        workspace.setHook({ _ in }, for: .zoomIn)
        workspace.setHook({ _ in }, for: .zoomOut)
        workspace.setHook({ _ in }, for: .zoomReset)

        let parent = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(parent), 900, 600)
        gtk_window_present(terminal_gtk_window(parent))
        defer { gtk_window_destroy(terminal_gtk_window(parent)) }
        let palette = CommandPalette(workspace: workspace) { terminal_gtk_window(parent) }
        palette.onOpenFile = { _, _ in }
        defer { palette.close() }

        // Each picture by the window's own renderer, after the main loop has
        // run a moment — alone, synchronously — so it maps, lays out and
        // draws.
        let manager = adw_style_manager_get_default()
        for (scheme, name) in [(ADW_COLOR_SCHEME_FORCE_LIGHT, "light"), (ADW_COLOR_SCHEME_FORCE_DARK, "dark")] {
            adw_style_manager_set_color_scheme(manager, scheme)
            palette.present()
            drainMainLoop(forMilliseconds: 1000)
            let window = try #require(palette.window)
            #expect(WidgetSnapshot.savePNG(of: window, to: "\(directory)/palette-\(name)-all.png"))

            palette.setQuery("main")
            await palette.indexer.waitUntilSettled()
            drainMainLoop(forMilliseconds: 1000)
            #expect(WidgetSnapshot.savePNG(of: window, to: "\(directory)/palette-\(name)-main.png"))

            palette.setQuery("qqqzzz")
            drainMainLoop(forMilliseconds: 500)
            #expect(WidgetSnapshot.savePNG(of: window, to: "\(directory)/palette-\(name)-empty.png"))
            palette.dismiss()
            drainMainLoop(forMilliseconds: 300)
        }
        adw_style_manager_set_color_scheme(manager, ADW_COLOR_SCHEME_DEFAULT)
    }
}
