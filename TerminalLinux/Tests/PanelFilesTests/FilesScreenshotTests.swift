//
//  FilesScreenshotTests.swift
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
import WorkspaceFakes
import WorkspaceModel

@testable import PanelFiles

/// Pictures of the panel for a person to look at, not assertions: the one
/// suite here that presents a window, so it runs only when asked to, with
/// `PANEL_FILES_SHOTS=<directory>`, and never on the desktop's display
/// (`:0`). Run it on an isolated Xvfb:
/// `DISPLAY=:87 GDK_BACKEND=x11 PANEL_FILES_SHOTS=/tmp/shots swift test --filter FilesScreenshotTests`.
///
/// The window is drawn by its own renderer into a texture (GSK), so nothing
/// reads the X server back — except for the context menu, a popover on a
/// surface of its own, which `xwd` reads from the isolated server only.
///
/// Nested in `FilesPanelTests`, whose `.serialized` it inherits: it spins the
/// main loop across `await`s, and another suite's widgets must not be built
/// in between.
extension FilesPanelTests {
@Suite(.enabled("PANEL_FILES_SHOTS names a directory, on an isolated display") {
    await GtkTestDisplay.shotsDirectory(from: "PANEL_FILES_SHOTS") != nil && TestDisplay.check()
})
struct Screenshots {
    @Test func panel() async throws {
        let directory = try #require(GtkTestDisplay.shotsDirectory(from: "PANEL_FILES_SHOTS"))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let styles = try #require(StyleSheets())
        styles.loadStatic("""
        .\(CSSClass.sidebar) { background-color: @sidebar_bg; font-size: 13px; }
        .terminal-content { background-color: @term_bg; }
        """)

        // A repository with something in every state.
        let root = try TestSandbox.directory("terminal")
        try git(["init", "-q"], in: root)
        try makeTree(at: root, [
            "Sources/App/main.swift", "Sources/App/Window.swift", "Sources/Core/Model.swift",
            "Tests/ModelTests.swift", "README.md", "Package.swift", ".gitignore", ".editorconfig",
            "docs/guide.md",
        ])
        try "build/\n".write(toFile: root + "/.gitignore", atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: root)
        try git(["commit", "-q", "-m", "first"], in: root)
        try "changed\n".write(toFile: root + "/Sources/App/Window.swift", atomically: true, encoding: .utf8)
        try "changed\n".write(toFile: root + "/README.md", atomically: true, encoding: .utf8)
        try makeTree(at: root, ["Sources/App/Sidebar.swift", "build/app.o", "notes <draft> \u{202E}txt.md"])
        try "new staged\n".write(toFile: root + "/Sources/Core/Store.swift", atomically: true, encoding: .utf8)
        try git(["add", "Sources/Core/Store.swift"], in: root)

        let (workspace, factory) = makeWorkspace()
        factory.cd(workspace.selectedSession, to: root)
        let host = PanelHost(workspace: workspace)
        let panel = FilesPanel(services: host.services)
        host.services.revealHandler = { _ in }
        host.services.openFileHandler = { file, _ in workspace.openFile(file) }
        host.services.confirmHandler = { _ in false }
        panel.copyText = { _ in }
        host.register(panel)

        let panes = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: ["terminal-content"])
        gtk_widget_set_hexpand(panes, 1)
        let content = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [panes, host.widget])
        let window = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(window), 620, 560)
        gtk_window_set_child(terminal_gtk_window(window), content)
        gtk_window_present(terminal_gtk_window(window))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        workspace.rightPanel = .files
        workspace.isRightPanelVisible = true
        host.width = 280
        await spin(400)
        await until("git status") { panel.gitStatus.hasResolvedStatus && !panel.gitStatus.isRefreshing }

        func toggle(_ relative: String) {
            if let entry = panel.store.elements.first(where: { $0.path == root + "/" + relative }) {
                panel.toggle(entry.item)
            }
        }
        toggle("Sources")
        toggle("Sources/App")
        toggle("Sources/Core")
        workspace.openFile(root + "/Sources/App/Window.swift")

        let manager = adw_style_manager_get_default()
        for (scheme, name) in [(ADW_COLOR_SCHEME_FORCE_LIGHT, "light"), (ADW_COLOR_SCHEME_FORCE_DARK, "dark")] {
            adw_style_manager_set_color_scheme(manager, scheme)
            styles.apply(scheme == ADW_COLOR_SCHEME_FORCE_DARK
                ? ThemeColors(terminalBackground: "#1e1e1e", terminalForeground: "#d4d4d4", accent: "#3584e4",
                              added: "#2ec27e", removed: "#e01b24", sidebarBackground: "#252526")
                : ThemeColors(terminalBackground: "#ffffff", terminalForeground: "#1e1e1e", accent: "#3584e4",
                              added: "#26a269", removed: "#c01c28", sidebarBackground: "#f3f3f3"))
            await spin(400)
            snapshot(window, to: "\(directory)/files-tree-\(name).png")
        }

        // The context menu of a folder, read back from the isolated server.
        var popover: UnsafeMutablePointer<GtkWidget>?
        if let row = panel.row(forPath: root + "/Sources") {
            popover = panel.showMenu(for: .row(row.entry!.item), at: (40, 20), in: row.root)
        }
        // A popover is a surface of its own, drawn on its own frame clock.
        if let popover { gtk_widget_queue_draw(popover) }
        #expect(popover != nil)
        await spin(1000)
        captureServer(width: 620, height: 560, to: "\(directory)/files-menu-dark.png")
        // The popover drawn by its own renderer too, in case the server
        // read raced its first frame.
        if let popover { snapshot(popover, to: "\(directory)/files-menu-popover-dark.png") }
        if let popover { gtk_popover_popdown(terminal_gtk_popover(popover)) }
        await spin(200)

        // Renaming in place.
        if let entry = panel.store.elements.first(where: { $0.path == root + "/README.md" }) {
            panel.model?.beginRename(entry.item)
            panel.refreshRows()
            panel.focusRow(atPath: entry.path)
        }
        await spin(400)
        snapshot(window, to: "\(directory)/files-rename-dark.png")
        if let row = panel.row(forPath: root + "/README.md") { row.finish(apply: false) }

        // A new folder's field at the top level.
        panel.model?.beginNewFolder(in: root)
        panel.focusRow(atPath: root + "/\u{1}draft")
        await spin(400)
        snapshot(window, to: "\(directory)/files-new-folder-dark.png")
        if let row = panel.row(forPath: root + "/\u{1}draft") { row.finish(apply: false) }
        await spin(200)

        // Nothing to follow: no project, or one with no terminal.
        panel.follow(nil)
        await spin(400)
        snapshot(window, to: "\(directory)/files-empty-dark.png")
        host.close()
    }

    /// At the display's scale (`GDK_SCALE=2`), so a picture shows what a
    /// HiDPI screen does: the icons are decoded for it.
    private func snapshot(_ widget: UnsafeMutablePointer<GtkWidget>, to path: String) {
        #expect(WidgetSnapshot.savePNG(of: widget, to: path, scale: gtk_widget_get_scale_factor(widget)))
    }

    /// The server's top-left corner, where the unmanaged window sits, via
    /// `xwd` and `ffmpeg` — on the isolated display the suite checked.
    private func captureServer(width: Int, height: Int, to path: String) {
        guard GtkTestDisplay.namesPrivateDisplay, let display = ProcessInfo.processInfo.environment["DISPLAY"] else { return }
        let dump = path + ".xwd"
        let xwd = Process()
        xwd.executableURL = URL(fileURLWithPath: "/usr/bin/xwd")
        xwd.arguments = ["-root", "-silent", "-display", display, "-out", dump]
        let convert = Process()
        convert.executableURL = URL(fileURLWithPath: "/usr/bin/ffmpeg")
        convert.arguments = ["-loglevel", "error", "-y", "-i", dump, "-vf", "crop=\(width):\(height):0:0", path]
        for process in [xwd, convert] {
            guard (try? process.runWithDefaultSignals()) != nil else { return }
            process.waitUntilExit()
        }
    }
}

}
