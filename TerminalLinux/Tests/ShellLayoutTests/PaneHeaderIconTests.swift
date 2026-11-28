//
//  PaneHeaderIconTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import WorkspaceModel

@testable import ShellLayout

/// A split pane's header: a file shows its own coloured icon, as macOS's
/// header; a terminal keeps the terminal symbol.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct PaneHeaderIconTests {
    @Test func aFilesHeaderShowsItsFilesIcon() async throws {
        let (workspace, _, project, tab) = makeWorkspace()
        let file = project.openFileToSide("/nowhere/Dockerfile")
        let view = PaneLayoutView(tab: tab, project: project, workspace: workspace)
        let widget = owned(view.widget)
        defer { g_object_unref(widget) }
        layOut(view.widget, width: 800, height: 600)
        drainMainLoop()

        let fileSlot = try #require(tab.allPanes.first { $0.content.id == file.id }.flatMap { view.slots[$0.id] })
        let terminalSlot = try #require(tab.allPanes.first { $0.content.id != file.id }.flatMap { view.slots[$0.id] })
        let image = terminal_gtk_image(fileSlot.headerIcon)
        let deadline = Date().addingTimeInterval(5)
        while gtk_image_get_storage_type(image) != GTK_IMAGE_PAINTABLE, Date() < deadline {
            drainMainLoop()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        #expect(gtk_image_get_paintable(image) == FileTypeIcons.texture(
            for: FileTypeIcons.key(forPath: "Dockerfile", size: 13, scale: gtk_widget_get_scale_factor(fileSlot.headerIcon))
        ))
        #expect(gtk_image_get_icon_name(terminal_gtk_image(terminalSlot.headerIcon)).map { String(cString: $0) }
            == "utilities-terminal-symbolic")
    }
}
