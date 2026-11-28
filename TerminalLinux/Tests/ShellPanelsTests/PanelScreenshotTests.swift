//
//  PanelScreenshotTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import TerminalCore
import WorkspaceFakes
import WorkspaceModel

@testable import ShellPanels

/// Pictures of the frame for a person to look at, not assertions: the one
/// test here that presents a window, so it runs only when asked to, with
/// `SHELL_PANELS_SHOTS=<directory>`, and never on the desktop's display
/// (`:0`). Run it on an isolated Xvfb:
/// `DISPLAY=:82 GDK_BACKEND=x11 SHELL_PANELS_SHOTS=/tmp/shots swift test --filter PanelScreenshotTests`.
///
/// The window is drawn by its own renderer into a texture (GSK), so nothing
/// reads the X server back.
@Suite(.serialized, .enabled("SHELL_PANELS_SHOTS names a directory, on an isolated display") {
    await GtkTestDisplay.shotsDirectory(from: "SHELL_PANELS_SHOTS") != nil && TestDisplay.check()
})
struct PanelScreenshotTests {
    @Test func frame() throws {
        let directory = try #require(GtkTestDisplay.shotsDirectory(from: "SHELL_PANELS_SHOTS"))
        try takeShots(in: directory)
    }
}

extension PanelScreenshotTests {
    private func takeShots(in directory: String) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let styles = try #require(StyleSheets())
        styles.loadStatic(".\(CSSClass.sidebar) { background-color: @sidebar_bg; } .terminal-content { background-color: @term_bg; }")

        let dirs = try Directories()
        let (workspace, factory) = makeWorkspace()
        factory.cd(workspace.selectedSession, to: dirs.repoSub)
        let host = PanelHost(workspace: workspace)
        host.services.confirmHandler = { _ in false }
        for kind in [RightPanel.files, .git, .compare] {
            host.register(ContentPanel(kind))
        }
        let toggle = host.makeToggleButton()
        let header = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [Widgets.label("header", classes: [CSSClass.dimLabel]), toggle])
        gtk_widget_set_halign(header, GTK_ALIGN_END)
        let panes = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: ["terminal-content"])
        gtk_widget_set_hexpand(panes, 1)
        let row = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [panes, host.widget])
        gtk_widget_set_vexpand(row, 1)
        let content = Widgets.box(GTK_ORIENTATION_VERTICAL, [header, row])

        let window = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(window), 760, 460)
        gtk_window_set_child(terminal_gtk_window(window), content)
        gtk_window_present(terminal_gtk_window(window))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }

        let manager = adw_style_manager_get_default()
        for (scheme, name) in [(ADW_COLOR_SCHEME_FORCE_LIGHT, "light"), (ADW_COLOR_SCHEME_FORCE_DARK, "dark")] {
            adw_style_manager_set_color_scheme(manager, scheme)
            styles.apply(scheme == ADW_COLOR_SCHEME_FORCE_DARK
                ? ThemeColors(terminalBackground: "#1e1e1e", terminalForeground: "#d4d4d4", accent: "#3584e4",
                              added: "#2ec27e", removed: "#e01b24", sidebarBackground: "#252526")
                : ThemeColors(terminalBackground: "#ffffff", terminalForeground: "#1e1e1e", accent: "#3584e4",
                              added: "#26a269", removed: "#c01c28", sidebarBackground: "#f3f3f3"))

            workspace.isRightPanelVisible = true
            workspace.rightPanel = .files
            // Each time the main loop runs a moment first, so the window
            // maps, lays out and draws — synchronously, so no other suite's
            // test runs while the window is up.
            drainMainLoop(forMilliseconds: 400)
            #expect(WidgetSnapshot.savePNG(of: window, to: "\(directory)/frame-files-\(name).png"))

            workspace.rightPanel = .git
            host.width = 360
            drainMainLoop(forMilliseconds: 300)
            #expect(WidgetSnapshot.savePNG(of: window, to: "\(directory)/frame-git-wide-\(name).png"))

            workspace.rightPanel = .info
            host.width = PanelHost.defaultWidth
            drainMainLoop(forMilliseconds: 300)
            #expect(WidgetSnapshot.savePNG(of: window, to: "\(directory)/frame-empty-\(name).png"))

            workspace.isRightPanelVisible = false
            drainMainLoop(forMilliseconds: 300)
            #expect(WidgetSnapshot.savePNG(of: window, to: "\(directory)/frame-hidden-\(name).png"))
        }
        host.close()
    }
}

/// A panel with something in it, so the pictures show the frame around
/// content: a header line and a few rows.
private final class ContentPanel: Panel {
    let widget: UnsafeMutablePointer<GtkWidget>
    let kind: RightPanel
    var title: String { PanelKind.title(of: kind) }
    var iconName: String { PanelKind.iconName(of: kind) }
    private let header: UnsafeMutablePointer<GtkWidget>

    init(_ kind: RightPanel) {
        self.kind = kind
        header = Widgets.label("", classes: [CSSClass.heading])
        let rows = ["README.md", "Sources", "Tests", "Package.swift"].map { Widgets.label($0) }
        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 4, [header] + rows)
        gtk_widget_set_margin_start(widget, 10)
        gtk_widget_set_margin_end(widget, 10)
        gtk_widget_set_margin_top(widget, 8)
    }

    func follow(_ location: PanelLocation?) {
        let name = location?.localPath.map { ($0 as NSString).lastPathComponent } ?? "—"
        gtk_label_set_text(terminal_gtk_label(header), "\(title): \(name)")
    }

    func setActive(_ isActive: Bool) {}
}
