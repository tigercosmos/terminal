//
//  FilesPanelTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import WorkspaceFakes
import WorkspaceModel

@testable import PanelFiles

@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct FilesPanelTests {
    // MARK: - The rows

    @Test func treeListsFoldersFirstHidesGitAndDimsDotfiles() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let root = try TestSandbox.directory()
        try makeTree(at: root, [
            ".git/HEAD", "b.txt", "a.txt", "file10.txt", "file9.txt", "Zeta/", "alpha/inner.txt", ".env", ".config/",
        ])
        let harness = PanelHarness(root: root)
        defer { harness.close() }

        // Folders first, then files, each in Finder order (numbers by value);
        // `.git` is never listed.
        #expect(harness.outline == [
            "0|.config/", "0|alpha/", "0|Zeta/", "0|.env", "0|a.txt", "0|b.txt", "0|file9.txt", "0|file10.txt",
        ])
        #expect(labelText(harness.panel.titleLabel) == (root as NSString).lastPathComponent)
        #expect(labelText(harness.panel.subtitleLabel) == root)
        #expect(gtk_stack_get_visible_child_name(terminal_gtk_stack(harness.panel.pages)).map { String(cString: $0) } == "tree")

        let dotfile = try #require(harness.row(root + "/.env"))
        #expect(hasClass(dotfile.nameLabel, FilesStyle.hidden))
        let plain = try #require(harness.row(root + "/a.txt"))
        #expect(!hasClass(plain.nameLabel, FilesStyle.hidden))
        let folder = try #require(harness.row(root + "/alpha"))
        #expect(gtk_widget_get_opacity(folder.disclosure) == 1)
        #expect(gtk_widget_get_opacity(plain.disclosure) == 0)

        // Expanding indents the children under their folder.
        try harness.toggle(root + "/alpha")
        #expect(harness.outline.prefix(3) == ["0|.config/", "0|alpha/", "1|inner.txt"])
        let inner = try #require(harness.row(root + "/alpha/inner.txt"))
        #expect(gtk_widget_get_margin_start(inner.disclosure) == 12)
    }

    /// A file shows its coloured Material icon, as on macOS, once the
    /// decoder has it; a folder keeps the theme's folder symbol.
    @Test func filesShowTheirFileTypeIconsAndFoldersTheirSymbol() async throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["Package.swift", "notes.md", "sub/inner.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        let swift = try #require(harness.row(root + "/Package.swift"))
        let markdown = try #require(harness.row(root + "/notes.md"))
        await until("the icons decoded") {
            [swift, markdown].allSatisfy { gtk_image_get_storage_type(terminal_gtk_image($0.icon)) == GTK_IMAGE_PAINTABLE }
        }
        let scale = gtk_widget_get_scale_factor(swift.icon)
        #expect(gtk_image_get_paintable(terminal_gtk_image(swift.icon))
            == FileTypeIcons.texture(for: FileTypeIcons.key(forPath: "Package.swift", size: 14, scale: scale)))
        #expect(gtk_image_get_paintable(terminal_gtk_image(markdown.icon))
            != gtk_image_get_paintable(terminal_gtk_image(swift.icon)))
        #expect(hasClass(swift.icon, FilesStyle.materialIcon) && !hasClass(swift.icon, FilesStyle.fileIcon))
        let folder = try #require(harness.row(root + "/sub"))
        #expect(gtk_image_get_icon_name(terminal_gtk_image(folder.icon)).map { String(cString: $0) } == "folder-symbolic")
        #expect(hasClass(folder.icon, FilesStyle.folder))
    }

    /// Names are untrusted: no markup, no line breaks, no reordering.
    @Test func hostileNamesAreShownLiterally() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let root = try TestSandbox.directory()
        let names = [
            "with space.txt", "it's \"quoted\".txt", "<b>bold &lt;.txt", "line\nbreak.txt",
            "invoice\u{202E}fdp.exe", "<span size=\"99999\">big.txt", "tab\there.txt",
        ]
        try makeTree(at: root, names)
        let harness = PanelHarness(root: root)
        defer { harness.close() }

        #expect(Set(harness.panel.store.elements.map(\.item.name)) == Set(names))
        for name in names {
            let row = try #require(harness.row(root + "/" + name), "row for \(name.debugDescription)")
            let label = terminal_gtk_label(row.nameLabel)
            #expect(gtk_label_get_use_markup(label) == 0)
            #expect(labelText(row.nameLabel) == FileNameDisplay.visible(name))
            #expect(gtk_label_get_single_line_mode(label) != 0)
        }
        let spoofed = try #require(harness.row(root + "/invoice\u{202E}fdp.exe"))
        #expect(labelText(spoofed.nameLabel) == "invoice\u{FFFD}fdp.exe")
        let broken = try #require(harness.row(root + "/line\nbreak.txt"))
        #expect(labelText(broken.nameLabel) == "line\u{240A}break.txt")
    }

    // MARK: - Git

    @Test func badgesFollowStagedUnstagedUntrackedAndIgnoredChanges() async throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let root = try TestSandbox.directory("repo")
        try git(["init", "-q"], in: root)
        try makeTree(at: root, ["tracked.txt", "staged.txt", "gone.txt", "src/deep/code.swift", "src/other.txt", ".gitignore"])
        try "build/\n*.log\n".write(toFile: root + "/.gitignore", atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: root)
        try git(["commit", "-q", "-m", "first"], in: root)

        try "changed\n".write(toFile: root + "/tracked.txt", atomically: true, encoding: .utf8)
        try "staged\n".write(toFile: root + "/staged.txt", atomically: true, encoding: .utf8)
        try git(["add", "staged.txt"], in: root)
        try makeTree(at: root, ["new.txt", "build/out.o", "debug.log"])
        // Content of its own, or Git would call it `gone.txt` renamed.
        try "fresh content\n".write(toFile: root + "/fresh.txt", atomically: true, encoding: .utf8)
        try git(["add", "fresh.txt"], in: root)
        try git(["rm", "-q", "--cached", "gone.txt"], in: root)
        try "deep change\n".write(toFile: root + "/src/deep/code.swift", atomically: true, encoding: .utf8)

        let harness = PanelHarness(root: root)
        defer { harness.close() }
        await harness.waitForGit()

        func badge(_ name: String) -> String? {
            guard let row = harness.row(root + "/" + name), gtk_widget_get_visible(row.badge) != 0 else { return nil }
            return labelText(row.badge)
        }
        #expect(badge("tracked.txt") == "M")
        #expect(badge("staged.txt") == "M")
        #expect(badge("new.txt") == "U")
        #expect(badge("fresh.txt") == "A")
        #expect(badge("build") == "I")
        #expect(badge("debug.log") == "I")
        #expect(badge("src") == "M", "a folder shows what changed inside it")
        #expect(badge(".gitignore") == nil)
        // The name takes the badge's colour, so the status reads twice.
        let modified = try #require(harness.row(root + "/tracked.txt"))
        #expect(hasClass(modified.nameLabel, FilesStyle.modified))
        #expect(hasClass(modified.badge, FilesStyle.modified))
        let label = Widgets.stringProperty(try #require(modified.listItemWidget), "css-name")
        #expect(label == "row")

        // A commit clears them on the next event.
        try git(["add", "-A"], in: root)
        try git(["commit", "-q", "-m", "second"], in: root)
        harness.panel.refresh(.commandFinished)
        await harness.waitForGit()
        #expect(badge("tracked.txt") == nil)
        #expect(badge("src") == nil)
        #expect(badge("build") == "I", "ignored stays ignored")
    }

    // MARK: - Expansion and refreshes

    @Test func expansionSurvivesRefreshesAndRootChanges() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let first = try TestSandbox.directory()
        let second = try TestSandbox.directory()
        try makeTree(at: first, ["a/b/c.txt", "a/d.txt", "e/f.txt"])
        try makeTree(at: second, ["x/y.txt"])
        let harness = PanelHarness(root: first)
        defer { harness.close() }

        try harness.toggle(first + "/a")
        try harness.toggle(first + "/a/b")
        let expanded = harness.outline
        #expect(expanded == ["0|a/", "1|b/", "2|c.txt", "1|d.txt", "0|e/"])

        // Every kind of refresh re-reads without collapsing.
        for reason in [PanelRefreshReason.periodic, .commandFinished, .windowActivated, .requested] {
            harness.panel.refresh(reason)
            harness.settle()
            #expect(harness.outline == expanded, "after \(reason)")
        }

        // A file appearing in an open folder shows up in place.
        try makeTree(at: first, ["a/b/new.txt"])
        harness.panel.refresh(.periodic)
        harness.settle()
        #expect(harness.outline == ["0|a/", "1|b/", "2|c.txt", "2|new.txt", "1|d.txt", "0|e/"])

        // Away to another root and back: the folders are as they were left.
        harness.follow(second)
        harness.settle()
        #expect(harness.outline == ["0|x/"])
        harness.follow(first)
        harness.settle()
        #expect(harness.outline == ["0|a/", "1|b/", "2|c.txt", "2|new.txt", "1|d.txt", "0|e/"])

        // Hidden and shown again: the same.
        harness.panel.setActive(false)
        harness.panel.setActive(true)
        harness.settle()
        #expect(harness.outline.count == 6)
    }

    /// A refresh that finds nothing new changes nothing in the list: no row
    /// rebinds, so keyboard focus and the scroll position stay.
    @Test func refreshWithoutChangesLeavesTheListAlone() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, (0..<200).map { "file-\($0).txt" })
        let harness = PanelHarness(root: root)
        defer { harness.close() }

        final class Counter { var changes = 0 }
        let counter = Counter()
        GObjectSignal.onItemsChanged(UnsafeMutableRawPointer(harness.panel.store.model)) { _, _, _ in
            counter.changes += 1
        }
        let adjustment = gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(harness.panel.scrolled))!
        gtk_adjustment_set_value(adjustment, 900)
        harness.settle()
        let scrolled = gtk_adjustment_get_value(adjustment)
        #expect(scrolled > 0)

        for _ in 0..<3 {
            harness.panel.refresh(.periodic)
            harness.panel.refresh(.commandFinished)
            harness.settle()
        }
        #expect(counter.changes == 0)
        #expect(gtk_adjustment_get_value(adjustment) == scrolled)

        // One new file: one splice, the scroll position kept.
        try makeTree(at: root, ["file-200a.txt"])
        harness.panel.refresh(.periodic)
        harness.settle()
        #expect(counter.changes == 1)
        #expect(gtk_adjustment_get_value(adjustment) == scrolled)
    }

    // MARK: - File operations

    @Test func createRenameAndTrashThroughTheActions() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["docs/readme.md", "notes.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        let docs = try #require(harness.entry(root + "/docs")).item

        // New File… in a folder: an inline field at the top of it, which
        // Return commits; the new file opens.
        harness.run("new-file", on: .row(docs))
        #expect(harness.outline == ["0|docs/", "1|", "1|readme.md", "0|notes.txt"])
        let draft = try #require(harness.row(root + "/docs/\u{1}draft"))
        #expect(draft.isShowingField)
        gtk_editable_set_text(terminal_gtk_editable(draft.field), "it's new.txt")
        draft.finish(apply: true)
        harness.settle()
        #expect(FileManager.default.fileExists(atPath: root + "/docs/it's new.txt"))
        #expect(harness.opened.map(\.path) == [root + "/docs/it's new.txt"])
        #expect(harness.outline == ["0|docs/", "1|it's new.txt", "1|readme.md", "0|notes.txt"])

        // New Folder… at the top level, from the empty space's menu;
        // Escape-style cancel leaves nothing behind.
        harness.run("new-folder", on: .root(root))
        let folderDraft = try #require(harness.row(root + "/\u{1}draft"))
        folderDraft.finish(apply: false)
        harness.settle()
        #expect(harness.outline == ["0|docs/", "1|it's new.txt", "1|readme.md", "0|notes.txt"])
        harness.run("new-folder", on: .root(root))
        let named = try #require(harness.row(root + "/\u{1}draft"))
        gtk_editable_set_text(terminal_gtk_editable(named.field), "made")
        named.finish(apply: true)
        harness.settle()
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: root + "/made", isDirectory: &isDirectory) && isDirectory.boolValue)

        // Rename: the field holds the real name; tabs on the file follow.
        let notes = try #require(harness.entry(root + "/notes.txt")).item
        let tab = harness.workspace.openFile(root + "/notes.txt")
        harness.run("rename", on: .row(notes))
        let renaming = try #require(harness.row(root + "/notes.txt"))
        #expect(renaming.isShowingField)
        #expect(gtk_editable_get_text(terminal_gtk_editable(renaming.field)).map { String(cString: $0) } == "notes.txt")
        gtk_editable_set_text(terminal_gtk_editable(renaming.field), "renamed \"notes\".txt")
        renaming.finish(apply: true)
        harness.settle()
        #expect(!FileManager.default.fileExists(atPath: root + "/notes.txt"))
        #expect(FileManager.default.fileExists(atPath: root + "/renamed \"notes\".txt"))
        #expect(tab?.path == root + "/renamed \"notes\".txt")

        // A rename onto a taken name is refused and said.
        let renamed = try #require(harness.entry(root + "/renamed \"notes\".txt")).item
        harness.run("rename", on: .row(renamed))
        let clash = try #require(harness.row(renamed.path))
        gtk_editable_set_text(terminal_gtk_editable(clash.field), "made")
        clash.finish(apply: true)
        harness.settle()
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        #expect(harness.toasts.last?.contains("made") == true)

        // Move to Trash: into this run's Trash (XDG_DATA_HOME), with its
        // record, and out of the tree — no question asked, as on macOS.
        let readme = try #require(harness.entry(root + "/docs/readme.md")).item
        harness.run("trash", on: .row(readme))
        #expect(!FileManager.default.fileExists(atPath: root + "/docs/readme.md"))
        #expect(harness.entry(root + "/docs/readme.md") == nil)
        #expect(harness.confirmations.isEmpty)
        let trashed = try FileManager.default.contentsOfDirectory(atPath: TestSandbox.dataHome + "/Trash/files")
        #expect(trashed.contains("readme.md"))
        let info = try String(contentsOfFile: TestSandbox.dataHome + "/Trash/info/readme.md.trashinfo", encoding: .utf8)
        #expect(info.contains("Path=" + (root + "/docs/readme.md").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!))
    }

    @Test func revealOpenCopyAndDefaultAppGoThroughTheServices() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["dir/", "file.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        let file = try #require(harness.entry(root + "/file.txt")).item
        let dir = try #require(harness.entry(root + "/dir")).item

        harness.run("open", on: .row(file))
        harness.run("open-side", on: .row(file))
        #expect(harness.opened.map(\.path) == [file.path, file.path])
        #expect(harness.opened.map(\.placement) == [.tab, .side])
        harness.run("reveal", on: .row(file))
        #expect(harness.revealed == [file.path])
        harness.run("open-default", on: .row(file))
        #expect(harness.openedExternally == [file.path])
        harness.run("copy-path", on: .row(dir))
        #expect(harness.copied == [dir.path])
        #expect(!harness.isEnabled("copy-path-host", on: .row(file)), "only for a remote tree")
        #expect(!harness.isEnabled("open", on: .row(dir)))

        // The header's button reveals the root.
        emitClicked(harness.panel.revealButton)
        #expect(harness.revealed == [file.path, root])

        // Return or a double-click opens a file; a folder opens and closes.
        harness.panel.activate(try #require(harness.entry(file.path)))
        #expect(harness.opened.count == 3)
        harness.panel.activate(try #require(harness.entry(dir.path)))
        harness.settle()
        #expect(harness.panel.model?.isExpanded(dir) == true)

        // A service the app has not wired greys its item out.
        harness.services.openExternallyHandler = nil
        #expect(!harness.isEnabled("open-default", on: .row(file)))
    }

    @Test func menuOffersTheMacOSItems() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["dir/", "file.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        let file = try #require(harness.entry(root + "/file.txt")).item
        let dir = try #require(harness.entry(root + "/dir")).item

        #expect(flatten(harness.panel.menuItems(for: .row(file))).map(\.label) == [
            "Open", "Open to the Side", "Open in Default App", "Reveal in File Manager", "Copy Path", "Rename", "Move to Trash",
        ])
        #expect(flatten(harness.panel.menuItems(for: .row(dir))).map(\.label) == [
            "Open in Default App", "Reveal in File Manager", "Copy Path", "cd Here", "New File…", "New Folder…",
            "Rename", "Move to Trash",
        ])
        #expect(flatten(harness.panel.menuItems(for: .root(root))).map(\.label) == [
            "Open in Default App", "Reveal in File Manager", "Copy Path", "cd Here", "New File…", "New Folder…",
        ])
        for (_, action) in flatten(harness.panel.menuItems(for: .row(dir))) {
            #expect(action.hasPrefix("files."))
        }
    }

    // MARK: - cd Here

    @Test func cdHereTypesTheQuotedPathAndRefusesControlCharacters() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["it's here/", "bad\nname/"])
        let (workspace, factory) = makeWorkspace()
        factory.cd(workspace.selectedSession, to: root)
        let host = PanelHost(workspace: workspace)
        let harness = PanelHarness(
            root: nil, services: host.services, workspace: workspace, factory: factory, active: false,
            container: { panel in
                host.register(panel)
                return host.widget
            }
        )
        defer { harness.close() }
        workspace.rightPanel = .files
        workspace.isRightPanelVisible = true
        harness.settle()
        #expect(harness.panel.isActive)
        #expect(harness.panel.location?.localPath == root)

        let good = try #require(harness.entry(root + "/it's here")).item
        harness.run("cd", on: .row(good))
        let surface = try #require(factory.surface(for: workspace.selectedSession))
        #expect(surface.sentText.last == "cd '" + root + "/it'\\''s here'\n")

        let bad = try #require(harness.entry(root + "/bad\nname")).item
        let typed = surface.sentText.count
        harness.run("cd", on: .row(bad))
        #expect(surface.sentText.count == typed, "nothing typed")
        #expect(harness.toasts.last == FilesText.cannotTypePath("bad\u{240A}name"))
        host.close()
    }

    // MARK: - The open file

    @Test func focusedFileIsHighlightedAndRevealed() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["a/b/target.txt", "a/other.txt", "z.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        #expect(harness.outline == ["0|a/", "0|z.txt"])

        harness.workspace.openFile(root + "/a/b/target.txt")
        harness.settle()
        #expect(harness.panel.highlightedPath == root + "/a/b/target.txt")
        #expect(harness.outline == ["0|a/", "1|b/", "2|target.txt", "1|other.txt", "0|z.txt"])
        let row = try #require(harness.row(root + "/a/b/target.txt"))
        #expect(hasClass(row.root, FilesStyle.current))
        #expect(!hasClass(try #require(harness.row(root + "/z.txt")).root, FilesStyle.current))

        // Focus back on the terminal: no highlight; the folders stay open.
        harness.workspace.selectedProject?.select(tabID: harness.workspace.selectedProject!.tabs[0].id)
        harness.settle()
        #expect(harness.panel.highlightedPath == nil)
        #expect(!hasClass(row.root, FilesStyle.current))
        #expect(harness.outline.count == 5)
    }

    // MARK: - Dragging out

    @Test func dragOffersTheFileAsAFileList() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["with space & 'quote'.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        let item = try #require(harness.entry(root + "/with space & 'quote'.txt")).item

        let provider = try #require(harness.panel.dragContent(for: item))
        defer { g_object_unref(UnsafeMutableRawPointer(provider)) }
        let paths = try #require(terminal_content_provider_dup_file_paths(provider))
        defer { g_strfreev(paths) }
        #expect(paths[0].map { String(cString: $0) } == item.path)
        #expect(paths[1] == nil)

        // Other applications get it as a URI list.
        let formats = gdk_content_formats_union_serialize_mime_types(gdk_content_provider_ref_formats(provider))!
        defer { gdk_content_formats_unref(formats) }
        #expect(gdk_content_formats_contain_mime_type(formats, "text/uri-list") != 0)
    }

    // MARK: - Large directories

    /// A folder still being read shows that it is loading — the root as the
    /// panel's message, an opened folder by its icon and spoken name — and
    /// fills in when its listing lands: the window is never held for the
    /// read. The wait is zero here so a small folder shows the state too.
    /// Opt-in with `PANEL_FILES_LARGE=1`, as the 50,000-entry check below:
    /// the tests delete nothing, so each run would leave 3,000 files behind.
    @Test(.enabled("PANEL_FILES_LARGE=1 asks for the 3,000-entry folder") {
        ProcessInfo.processInfo.environment["PANEL_FILES_LARGE"] == "1"
    })
    func aFolderStillBeingReadSaysSo() async throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["sub/inner.txt", "z.txt"] + (0..<3_000).map { "many/entry-\($0).txt" })
        let harness = PanelHarness(root: nil)
        defer { harness.close() }
        harness.panel.localListingWait = 0
        harness.follow(root)
        harness.settle()
        await until("the root listing") { harness.outline == ["0|many/", "0|sub/", "0|z.txt"] }
        #expect(gtk_stack_get_visible_child_name(terminal_gtk_stack(harness.panel.pages)).map { String(cString: $0) } == "tree")

        try harness.toggle(root + "/many")
        let model = try #require(harness.panel.model)
        let many = try #require(harness.entry(root + "/many")).item
        #expect(model.isLoading(many))
        let row = try #require(harness.row(root + "/many"))
        #expect(harness.outline.count == 3)
        #expect(gtk_image_get_icon_name(terminal_gtk_image(row.icon)).map { String(cString: $0) } == "content-loading-symbolic")
        await until("the folder's listing") { harness.outline.count == 3 + 3_000 }
        harness.settle()
        #expect(!model.isLoading(many))
        #expect(gtk_image_get_icon_name(terminal_gtk_image(row.icon)).map { String(cString: $0) } == "folder-open-symbolic")

        // Revealing a file opens the folders on its way as each is read.
        harness.workspace.openFile(root + "/sub/inner.txt")
        await until("the revealed file") { harness.entry(root + "/sub/inner.txt") != nil }
        #expect(harness.panel.highlightedPath == root + "/sub/inner.txt")
    }

    /// 50,000 entries: listed once, drawn virtually, and not re-read on the
    /// timer while that would hold the main thread more than 5% of the time.
    /// Opt-in with `PANEL_FILES_LARGE=1`: the tests delete nothing, so each
    /// run would leave 50,000 files in the temporary directory.
    @Test(.enabled("PANEL_FILES_LARGE=1 asks for the 50,000-entry check") {
        ProcessInfo.processInfo.environment["PANEL_FILES_LARGE"] == "1"
    })
    func largeDirectoryIsBudgeted() async throws {
        let root = try TestSandbox.directory("large")
        for index in 0..<50_000 {
            _ = FileManager.default.createFile(atPath: root + "/entry-\(index).txt", contents: nil)
        }
        let start = Date()
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        // Read on a worker: the panel is back at once, loading.
        let shown = Date().timeIntervalSince(start)
        #expect(shown < 0.5)
        await until("the listing", timeout: 30) { harness.panel.store.count == 50_000 }
        harness.settle()
        #expect(harness.panel.store.count == 50_000)
        // Only a screenful of rows exists, however long the list.
        // GTK 4.6's list keeps at most about 200 row widgets.
        #expect(harness.panel.rows.live.count < 300)
        let budget = try #require(harness.panel.current?.budget)
        print("PanelFiles: 50,000 entries shown in \(String(format: "%.2f", shown)) s; one sync \(String(format: "%.2f", budget.lastDuration)) s")

        if budget.lastDuration >= RefreshBudget.freeThreshold {
            let before = budget.lastEnd
            harness.panel.refresh(.periodic)
            #expect(harness.panel.current?.budget.lastEnd == before, "the timer's re-read was skipped")
        }
    }

    /// Emits `clicked` as GTK does when the button is pressed, through
    /// `g_signal_emitv` since `g_signal_emit_by_name` is variadic.
    private func emitClicked(_ button: UnsafeMutablePointer<GtkWidget>) {
        let id = g_signal_lookup("clicked", terminal_object_type(button))
        var parameters = [GValue()]
        g_value_init(&parameters[0], terminal_object_type(button))
        g_value_set_object(&parameters[0], button)
        g_signal_emitv(&parameters, id, 0, nil)
        g_value_unset(&parameters[0])
        drainMainLoop()
    }
}

// MARK: - Keys, fields, states, ownership

extension FilesPanelTests {
    /// The panel's own keys parse, and none takes a key the app's command
    /// table already uses — those run first, from the application. A
    /// terminal pane's own keys (Copy's Alt+C) are left out: the pane reads
    /// them itself, and no key in the tree reaches it.
    @Test func localKeysParseAndLeaveTheAppKeysAlone() {
        let commands = FilesPanel.localShortcuts.map { ActionCommand(name: $0.action, accels: $0.accels) {} }
        #expect(ActionTable.problems(in: commands).isEmpty)
        let appKeys = Set(Command.all.filter { $0.scope != .pane }.flatMap(\.accelerators).compactMap(normalizedKey))
        for (action, accels) in FilesPanel.localShortcuts {
            for accel in accels {
                #expect(!appKeys.contains(normalizedKey(accel) ?? ""), "\(action): \(accel) is an app key")
            }
        }
    }

    @Test func leftAndRightCloseAndOpenFolders() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["a/b/c.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        let model = try #require(harness.panel.model)
        let a = try #require(harness.entry(root + "/a")).item

        #expect(harness.panel.expand(a, in: model))
        harness.settle()
        #expect(harness.outline == ["0|a/", "1|b/"])
        // Right on an open folder keeps it open.
        #expect(harness.panel.expand(a, in: model))
        harness.settle()
        #expect(harness.outline == ["0|a/", "1|b/"])
        // Left on a child row moves to its folder; on the folder, closes it.
        let b = try #require(harness.entry(root + "/a/b")).item
        #expect(harness.panel.collapseOrParent(b, in: model))
        #expect(harness.panel.collapseOrParent(a, in: model))
        harness.settle()
        #expect(harness.outline == ["0|a/"])
        // Left at the top level has nowhere to go: the key passes on.
        #expect(!harness.panel.collapseOrParent(a, in: model))
    }

    /// While a field is open the tree is not re-read under it — a re-read
    /// that moved its row would rebind the row and commit half a name — and
    /// the held-back read happens once the field closes.
    @Test func refreshesWaitForAnOpenField() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["dir/one.txt"])
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        let dir = try #require(harness.entry(root + "/dir")).item

        harness.run("new-file", on: .row(dir))
        #expect(harness.outline == ["0|dir/", "1|", "1|one.txt"])
        #expect(!harness.isEnabled("rename", on: .row(dir)), "nothing else runs while a field is open")
        try makeTree(at: root, ["dir/appeared.txt"])
        harness.panel.refresh(.periodic)
        harness.panel.refresh(.commandFinished)
        harness.settle()
        #expect(harness.outline == ["0|dir/", "1|", "1|one.txt"])

        let draft = try #require(harness.row(root + "/dir/\u{1}draft"))
        draft.finish(apply: false)
        harness.settle()
        #expect(harness.outline == ["0|dir/", "1|appeared.txt", "1|one.txt"])
    }

    @Test func nothingToFollowSaysSo() throws {
        let logged = NoNewProblems()
        defer { logged.check() }
        let harness = PanelHarness(root: nil)
        defer { harness.close() }
        #expect(labelText(harness.panel.messageLabel) == FilesText.nothingToFollow)
        #expect(gtk_stack_get_visible_child_name(terminal_gtk_stack(harness.panel.pages)).map { String(cString: $0) } == "message")
        #expect(harness.panel.store.count == 0)

        // A root, then none again: the rows go with it.
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["file.txt"])
        harness.follow(root)
        harness.settle()
        #expect(harness.panel.store.count == 1)
        harness.panel.follow(nil)
        harness.settle()
        #expect(harness.panel.store.count == 0)
        #expect(labelText(harness.panel.messageLabel) == FilesText.nothingToFollow)
    }

    /// The header says when the panels follow the terminal's job rather than
    /// the shell, as macOS's badge does.
    @Test func headerBadgeNamesAJobsWorktree() throws {
        let root = try TestSandbox.directory()
        let harness = PanelHarness(root: root)
        defer { harness.close() }
        #expect(gtk_widget_get_visible(harness.panel.rootBadge) == 0)
        harness.follow(root, source: .foreground(isWorktree: true))
        harness.settle()
        #expect(gtk_widget_get_visible(harness.panel.rootBadge) != 0)
        #expect(labelText(harness.panel.rootBadge) == FilesText.worktreeBadge)
        harness.follow(root, source: .foreground(isWorktree: false))
        harness.settle()
        #expect(labelText(harness.panel.rootBadge) == FilesText.jobBadge)
    }

    /// Hidden, the panel reads nothing; it reads where it then is on coming
    /// back.
    @Test func hiddenPanelReadsNothing() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["first.txt"])
        let harness = PanelHarness(root: root, active: false)
        defer { harness.close() }
        #expect(harness.panel.store.count == 0)
        harness.panel.refresh(.periodic)
        harness.settle()
        #expect(harness.panel.store.count == 0)
        harness.panel.setActive(true)
        harness.settle()
        #expect(harness.outline == ["0|first.txt"])
    }

    /// A Git model handed in — the app's shared one — is read, never driven.
    @Test func sharedGitModelIsNotDriven() throws {
        let shared = GitStatusModel()
        let (workspace, _) = makeWorkspace()
        let panel = FilesPanel(services: PanelServices(workspace: workspace), gitStatus: shared)
        let widget = g_object_ref_sink(panel.widget)
        defer { g_object_unref(widget) }
        #expect(panel.gitStatus === shared)
        #expect(!panel.drivesGitStatus)
        let root = try TestSandbox.directory()
        panel.follow(PanelLocation(root: .local(root), source: .shell, shellDirectory: root, projectID: UUID(), sessionID: UUID()))
        panel.setActive(true)
        #expect(shared.panelRoot == .local(""), "pointed nowhere by the Files panel")
        #expect(FilesPanel(services: PanelServices(workspace: workspace)).drivesGitStatus)
    }

    /// The widget owns the panel: destroying it frees the panel, its rows
    /// and its models.
    @Test func destroyingTheWidgetFreesThePanel() throws {
        let root = try TestSandbox.directory()
        try makeTree(at: root, ["a/b.txt", "c.txt"])
        weak var panel: FilesPanel?
        weak var model: FileTreeModel?
        do {
            let harness = PanelHarness(root: root)
            try harness.toggle(root + "/a")
            panel = harness.panel
            model = harness.panel.model
            harness.close()
        }
        drainMainLoop()
        #expect(panel == nil)
        #expect(model == nil)
    }
}

/// The key `accel` names as GTK matches it, so `<Primary>c` and
/// `<Control>c` compare equal.
func normalizedKey(_ accel: String) -> String? {
    var keyval: guint = 0
    var modifiers = GdkModifierType(rawValue: 0)
    guard gtk_accelerator_parse(accel, &keyval, &modifiers) != 0, keyval != 0 else { return nil }
    return "\(gdk_keyval_to_lower(keyval)):\(modifiers.rawValue & gtk_accelerator_get_default_mod_mask().rawValue)"
}
