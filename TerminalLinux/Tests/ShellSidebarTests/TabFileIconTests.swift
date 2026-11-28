//
//  TabFileIconTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellSidebar

/// The file-type icons of the strip's tabs and the switcher's cards: a file
/// or a diff shows its own coloured icon, as on macOS; a terminal and a
/// comparison keep their symbols.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct TabFileIconTests {
    @Test func aFileTabShowsItsFilesIconInTheAppearanceOfTheMoment() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let contents = FakeContentFactory()
        let tabs = ProjectTabsView(workspace: workspace, makeTabContent: contents.factory)
        let window = host(Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.tabBar, tabs.widget]))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        drainMainLoop()
        let project = try #require(workspace.selectedProject)
        let pages = try #require(tabs.pages(for: project))
        let terminalTab = try #require(project.tabs.first)

        // Opened, not read: the icon is the name's alone.
        let path = "/nowhere/web/next.config.js"
        let file = project.openFile(path)
        drainMainLoop()
        let fileTab = try #require(project.tabs.first { $0.focusedContent?.id == file.id })
        let manager = adw_style_manager_get_default()
        let original = adw_style_manager_get_color_scheme(manager)
        defer {
            adw_style_manager_set_color_scheme(manager, original)
            drainMainLoop()
        }
        let scale = gtk_widget_get_scale_factor(pages.tabViewWidget)
        for (scheme, variant) in [(ADW_COLOR_SCHEME_FORCE_DARK, "next"), (ADW_COLOR_SCHEME_FORCE_LIGHT, "next_light")] {
            adw_style_manager_set_color_scheme(manager, scheme)
            drainMainLoop()
            let icon = try #require(pages.page(for: fileTab.id).flatMap(adw_tab_page_get_icon))
            #expect(icon == FileTypeIcons.texture(for: FileTypeIcons.Key(variant: variant, size: 16, scale: scale)),
                    "\(variant)")
        }

        // A terminal keeps the theme's terminal symbol.
        let terminalIcon = try #require(pages.page(for: terminalTab.id).flatMap(adw_tab_page_get_icon))
        #expect(!Self.isTexture(terminalIcon))
        let names = g_themed_icon_get_names(terminalIcon)
        #expect(names?[0].map { String(cString: $0) } == ContentKind.terminal.iconName)

        // The switcher's card names the same path.
        #expect(TabCard.icon(for: fileTab.focusedContent) == .file(path: path))
        #expect(TabCard.icon(for: terminalTab.focusedContent) == .named(ContentKind.terminal.iconName))
    }

    /// A window moved to a display of another scale: the tab's icon is drawn
    /// again for it, rather than the old texture stretched.
    @Test func aFileTabsIconFollowsTheDisplaysScale() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let (workspace, _) = makeWorkspace(projects: 1)
        let tabs = ProjectTabsView(workspace: workspace, makeTabContent: FakeContentFactory().factory)
        let window = host(Widgets.box(GTK_ORIENTATION_VERTICAL, [tabs.tabBar, tabs.widget]))
        defer { gtk_window_destroy(terminal_gtk_window(window)) }
        drainMainLoop()
        let project = try #require(workspace.selectedProject)
        let pages = try #require(tabs.pages(for: project))
        let file = project.openFile("/nowhere/Sources/main.rs")
        drainMainLoop()
        let fileTab = try #require(project.tabs.first { $0.focusedContent?.id == file.id })
        let scale = gtk_widget_get_scale_factor(pages.tabViewWidget)
        func icon() -> OpaquePointer? { pages.page(for: fileTab.id).flatMap(adw_tab_page_get_icon) }
        #expect(icon() == FileTypeIcons.texture(for: FileTypeIcons.Key(variant: "rust", size: 16, scale: scale)))

        // As GTK says it when the window lands on the other display.
        pages.scaleFactor = { scale + 1 }
        g_object_notify(UnsafeMutableRawPointer(pages.tabViewWidget).assumingMemoryBound(to: GObject.self), "scale-factor")
        drainMainLoop()
        let redrawn = try #require(icon())
        #expect(redrawn == FileTypeIcons.texture(for: FileTypeIcons.Key(variant: "rust", size: 16, scale: scale + 1)))
        #expect(gdk_texture_get_width(redrawn) == 16 * (scale + 1))
    }

    /// A comparison spans a tree: its card keeps the comparison symbol, as
    /// macOS's switcher does; a Git panel diff shows its file's icon.
    @Test func aComparisonKeepsItsSymbolAndADiffShowsItsFile() {
        let diff = CompareTab(repositoryPath: "/srv/app", path: "Sources/main.swift", sides: .unstaged)
        let compare = CompareTab(repositoryPath: "/srv/app", path: "Sources/main.swift", sides: .revision(oid: "abc", name: "main"))
        #expect(TabCard.icon(for: .diff(diff)) == .file(path: diff.path))
        #expect(TabCard.icon(for: .compare(compare)) == .named(ContentKind.compare.iconName))
        #expect(TabCard.icon(for: nil) == .named(ContentKind.terminal.iconName))
    }

    private static func isTexture(_ icon: OpaquePointer) -> Bool {
        g_type_check_instance_is_a(UnsafeMutablePointer<GTypeInstance>(icon), gdk_texture_get_type()) != 0
    }
}
