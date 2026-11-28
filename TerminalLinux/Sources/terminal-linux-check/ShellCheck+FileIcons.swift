//
//  ShellCheck+FileIcons.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import FileIconsGtk
import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

extension ShellCheck {
    /// macOS's coloured file-type icons wherever macOS shows them — the
    /// Files and Git panels' rows, the strip's tabs, a split pane's header,
    /// the palette's file results — each drawn from the file's own SVG for
    /// the window's scale and the appearance of the moment, while folders
    /// and terminals keep their symbols. Pictures of each in both
    /// appearances, in a project of its own that goes at the end.
    func fileTypeIcons() async throws {
        let home = try unwrap(workspace.selectedProject, "the selected project")
        let panel = (workspace.rightPanel, workspace.isRightPanelVisible)
        let projects = workspace.projects.count
        activate("new-project")
        try await until("a project for the icon steps") { [self] in workspace.projects.count == projects + 1 }
        let project = try unwrap(workspace.selectedProject, "the new project")
        project.rename(to: "icons")
        try await untilPrompt(project.selectedSession, "its first prompt")
        do {
            try await fileTypeIconSteps(in: project)
        } catch {
            if let input { input.tap(Keysym.escape) }
            await settle(0.3)
            leaveIconSteps(project, home: home, panel: panel)
            throw error
        }
        leaveIconSteps(project, home: home, panel: panel)
        try await until("the project before") { [self] in workspace.selectedProject === home }
    }

    /// The project goes, and the right panel is left as it was found: the
    /// steps after, and the relaunch, expect it.
    private func leaveIconSteps(_ project: Project, home: Project, panel: (RightPanel, Bool)) {
        workspace.rightPanel = panel.0
        workspace.isRightPanelVisible = panel.1
        workspace.close(project)
        workspace.select(projectID: home.id)
    }

    private func fileTypeIconSteps(in project: Project) async throws {
        let directory = "\(root)/work/icons"
        try makeIconRepository(directory)
        let session = try unwrap(project.selectedSession, "its terminal")
        let tab = try unwrap(project.selectedTab, "its tab")
        try await run("cd \(directory) && echo IN-ICONS", in: session, expecting: "IN-ICONS")
        try await placeAndFocusWindow()
        let scale = gtk_widget_get_scale_factor(window.widget)
        func texture(_ path: String, _ size: Int32) -> OpaquePointer? {
            FileTypeIcons.texture(for: FileTypeIcons.key(forPath: path, size: size, scale: scale))
        }

        // The Files panel: a file's row draws its own icon; a folder's keeps
        // the folder symbol.
        workspace.rightPanel = .files
        workspace.isRightPanelVisible = true
        let files = try unwrap(filesPanel, "the Files panel")
        let named = ["Package.swift", "package.json", "Dockerfile", "Makefile", "README.md", "next.config.js", "Cargo.toml"]
        do {
            try await until("the icons' tree, every icon drawn", timeout: 8) { [self] in
                named.allSatisfy { name in
                    textureBeside(name, in: files.widget).map { $0 == texture("\(directory)/\(name)", 14) } ?? false
                }
            }
        } catch {
            let found = named.map { name in
                guard label(name, in: files.widget) != nil else { return "\(name): no label" }
                let storage = imagesBeside(name, in: files.widget).map { gtk_image_get_storage_type(terminal_gtk_image($0)).rawValue }
                return "\(name): image storage \(storage), expected texture \(texture("\(directory)/\(name)", 14) != nil)"
            }
            throw CheckFailure("\(error): \(found.joined(separator: "; ")); panel at \(window.panelHost.location?.localPath ?? "nowhere")")
        }
        expect(true, "the Files panel draws each file's own Material icon: \(named.joined(separator: ", "))")
        let folder = imagesBeside("src", in: files.widget)
        expect(folder.contains { iconName(of: $0) == "folder-symbolic" } && textureBeside("src", in: files.widget) == nil,
               "and a folder keeps the folder symbol")
        let distinct = Set(named.compactMap { textureBeside($0, in: files.widget) })
        expect(distinct.count == named.count, "each of those files has an icon of its own (\(distinct.count) of \(named.count))")
        try await expectAppearanceSwapsLightVariant(scale: scale) { [self] in
            textureBeside("next.config.js", in: files.widget)
        }
        try await shoot("file-icons-files")

        // The Git panel: the changed file's row, between its letter and its name.
        workspace.rightPanel = .git
        let git = try unwrap(gitPanel, "the Git panel")
        try await until("the changed files' icons", timeout: 8) { [self] in
            ["README.md", "notes.toml"].allSatisfy { name in
                textureBeside(name, in: git.widget).map { $0 == texture(name, 13) } ?? false
            }
        }
        expect(true, "the Git panel draws a changed file's icon before its name")
        try await shoot("file-icons-git")

        // Tabs and a split pane's header.
        workspace.isRightPanelVisible = false
        let next = project.openFile("\(directory)/next.config.js")
        let manifest = project.openFile("\(directory)/Package.swift")
        try await until("the file tabs' icons") { [self] in
            tabIcon(showing: next, in: project) == texture(next.path, 16)
                && tabIcon(showing: manifest, in: project) == texture(manifest.path, 16)
        }
        expect(true, "a file's tab shows the file's own icon")
        let terminalIcon = try unwrap(tabPage(of: tab, in: project).flatMap(adw_tab_page_get_icon), "the terminal tab's icon")
        expect(terminal_object_is_a(UnsafeMutableRawPointer(terminalIcon), g_themed_icon_get_type()) != 0,
               "and a terminal's tab keeps the terminal symbol")
        try await expectAppearanceSwapsLightVariant(scale: scale, size: 16) { [self] in
            tabIcon(showing: next, in: project)
        }
        let side = project.openFileToSide("\(directory)/src/main.rs")
        let fileTab = try unwrap(project.selectedTab, "the split file tab")
        try await until("the split pane's header icon") { [self] in
            fileTab.allPanes.count == 2
                && imagesBeside("main.rs", in: window.widget).contains { paintable(of: $0) == texture(side.path, 13) }
        }
        expect(true, "a split file pane's header shows the file's own icon")
        try await shoot("file-icons-tabs")

        // The palette's file results, once in each appearance, the theme
        // set before the palette opens so the keyboard stays where it is.
        let shell = try unwrap(shell, "the shell")
        let input = try unwrap(input, "the injector")
        let original = shell.settings.theme
        defer { shell.settings.theme = original }
        for (theme, suffix) in [(AppTheme.dark, "dark"), (AppTheme.light, "light")] {
            shell.settings.theme = theme
            try await until("the \(suffix) theme") { shell.appearance.isDark == (theme == .dark) }
            project.select(tabID: tab.id)
            try await placeAndFocusWindow()
            try await untilGTKFocus(on: tab)
            input.tap(UInt(Character("p").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
            try await until("the palette") { [self] in paletteWindow() != nil }
            let palette = try unwrap(paletteWindow(), "the palette's window")
            let xid = try unwrap(xid(of: palette), "the palette's X window")
            input.moveWindow(xid, toX: max(0, Int(gtk_widget_get_width(window.widget)) / 2 - 300), y: 60)
            input.focus(xid)
            try await until("the palette to be active") { gtk_window_is_active(palette) != 0 }
            input.type("app")
            let paletteWidget = terminal_gtk_widget(UnsafeMutableRawPointer(palette))!
            let expected = "\(directory)/src/App.tsx"
            try await until("the palette's file results with their icons", timeout: 8) { [self] in
                textureBeside("App.tsx", in: paletteWidget).map { $0 == texture(expected, 15) } ?? false
            }
            expect(true, "the palette draws a file result's own icon (\(suffix))")
            await settle(0.5)
            if let shots = options.shotsDirectory, let screen {
                let path = "\(shots)/file-icons-palette-\(suffix).png"
                let written = screen.capture(
                    x: 0, y: 0, width: Int(gtk_widget_get_width(window.widget)), height: Int(gtk_widget_get_height(window.widget)),
                    to: path
                )
                print(written ? "[shot] \(path)" : "[shot] could not write \(path)")
            }
            // The first Escape clears the query, the second closes it.
            input.tap(Keysym.escape)
            try await until("the query cleared") { [self] in label("App.tsx", in: paletteWidget) == nil }
            input.tap(Keysym.escape)
            try await until("the palette to close") { [self] in paletteWindow() == nil }
        }
        try await placeAndFocusWindow()
    }

    /// A repository with a file of each of several kinds, a folder, a
    /// changed file and an untracked one.
    private func makeIconRepository(_ directory: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(atPath: "\(directory)/src", withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: directory)
        for (key, value) in [
            ("user.name", "Shell Check"), ("user.email", "shell-check@example.invalid"),
            ("commit.gpgsign", "false"), ("core.hooksPath", "\(root)/work/no-hooks"),
        ] {
            try git(["config", key, value], in: directory)
        }
        for name in [
            "Package.swift", "package.json", "Dockerfile", "Makefile", "README.md", "next.config.js", "Cargo.toml",
            ".gitignore", "data.qqq", "src/main.rs", "src/App.tsx",
        ] {
            try Data("\(name)\n".utf8).write(to: URL(fileURLWithPath: "\(directory)/\(name)"))
        }
        try git(["add", "-A"], in: directory)
        try git(["commit", "-q", "-m", "icons"], in: directory)
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: "\(directory)/README.md"))
        try Data("[tool]\n".utf8).write(to: URL(fileURLWithPath: "\(directory)/notes.toml"))
    }

    /// The light appearance draws `next` from its light SVG, the dark from
    /// its own; `shown` reads the texture on screen.
    private func expectAppearanceSwapsLightVariant(
        scale: Int32, size: Int32 = 14, _ shown: @escaping () -> OpaquePointer?
    ) async throws {
        let shell = try unwrap(shell, "the shell")
        let original = shell.settings.theme
        defer { shell.settings.theme = original }
        for (theme, variant) in [(AppTheme.light, "next_light"), (AppTheme.dark, "next")] {
            shell.settings.theme = theme
            let expected = FileTypeIcons.Key(variant: variant, size: size, scale: scale)
            try await until("the \(variant) drawing") { FileTypeIcons.texture(for: expected).map { shown() == $0 } ?? false }
        }
        expect(true, "the icon with a light drawing switches with the appearance (\(size) pt)")
    }

    // MARK: - Reading the icons

    /// The images in the row of every mapped label reading `text` under
    /// `root` — a name can show in a tab and a pane's header at once — as
    /// far as two boxes up from the name, where a row's icon sits beside a
    /// disclosure arrow or a status letter.
    func imagesBeside(_ text: String, in root: UnsafeMutablePointer<GtkWidget>) -> [UnsafeMutablePointer<GtkWidget>] {
        let labels = descendants(of: root, type: gtk_label_get_type()).filter {
            Self.labelText($0) == text && gtk_widget_get_mapped($0) != 0
        }
        return labels.flatMap { label -> [UnsafeMutablePointer<GtkWidget>] in
            var ancestor = gtk_widget_get_parent(label)
            for _ in 0..<2 {
                guard let current = ancestor else { return [] }
                let images = descendants(of: current, type: gtk_image_get_type()).filter {
                    gtk_widget_get_mapped($0) != 0 && gtk_image_get_storage_type(terminal_gtk_image($0)) != GTK_IMAGE_EMPTY
                }
                if !images.isEmpty { return images }
                ancestor = gtk_widget_get_parent(current)
            }
            return []
        }
    }

    /// The texture drawn beside `text`, if any image there draws one.
    func textureBeside(_ text: String, in root: UnsafeMutablePointer<GtkWidget>) -> OpaquePointer? {
        imagesBeside(text, in: root).lazy.compactMap { self.paintable(of: $0) }.first
    }

    func paintable(of image: UnsafeMutablePointer<GtkWidget>) -> OpaquePointer? {
        gtk_image_get_storage_type(terminal_gtk_image(image)) == GTK_IMAGE_PAINTABLE
            ? gtk_image_get_paintable(terminal_gtk_image(image)) : nil
    }

    func iconName(of image: UnsafeMutablePointer<GtkWidget>) -> String? {
        gtk_image_get_icon_name(terminal_gtk_image(image)).map { String(cString: $0) }
    }

    /// The page of the tab of `project` whose focused content is `file`.
    private func tabIcon(showing file: FileTab, in project: Project) -> OpaquePointer? {
        project.tabs.first { $0.focusedContent?.id == file.id }
            .flatMap { tabPage(of: $0, in: project) }
            .flatMap(adw_tab_page_get_icon)
    }

    private func tabPage(of tab: PaneTab, in project: Project) -> OpaquePointer? {
        guard workspace.selectedProject === project,
              let view = adw_tab_bar_get_view(terminal_gtk_adw_tab_bar(UnsafeMutableRawPointer(window.tabs.tabBar))),
              let index = project.tabs.firstIndex(where: { $0 === tab }), index < adw_tab_view_get_n_pages(view)
        else { return nil }
        return adw_tab_view_get_nth_page(view, Int32(index))
    }
}
