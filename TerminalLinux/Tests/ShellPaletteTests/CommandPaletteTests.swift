//
//  CommandPaletteTests.swift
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

@testable import ShellPalette

/// The palette on windows that are never shown: the catalog it lists, its
/// keys through its own actions, running entries, and focus given back.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct CommandPaletteTests {
    /// An unshown parent window holding two focusable buttons, the first
    /// focused, standing in for the main window and its terminal.
    private final class Parent {
        let window: UnsafeMutablePointer<GtkWidget>
        let terminal: UnsafeMutablePointer<GtkWidget>
        let other: UnsafeMutablePointer<GtkWidget>

        init() {
            window = gtk_window_new()!
            terminal = gtk_button_new_with_label("terminal")!
            other = gtk_button_new_with_label("other")!
            gtk_window_set_child(terminal_gtk_window(window), Widgets.box(GTK_ORIENTATION_VERTICAL, [terminal, other]))
            gtk_widget_grab_focus(terminal)
        }

        var focus: UnsafeMutablePointer<GtkWidget>? { gtk_root_get_focus(terminal_gtk_root(window)) }

        deinit {
            MainActor.assumeIsolated { gtk_window_destroy(terminal_gtk_window(window)) }
        }
    }

    private func makePalette(_ workspace: Workspace, _ parent: Parent) -> CommandPalette {
        let palette = CommandPalette(workspace: workspace) { terminal_gtk_window(parent.window) }
        palette.presentsWindow = false
        return palette
    }

    private func activate(_ palette: CommandPalette, _ action: String) {
        #expect(Widgets.activateAction(palette.window!, "palette.\(action)"), "no palette.\(action)")
    }

    private func entryIDs(_ palette: CommandPalette) -> [String] {
        palette.store.elements.compactMap { $0.entry?.id }
    }

    // MARK: The catalog

    @Test func commandsFollowTheTableAndDisabledOnesAreGreyedOut() throws {
        let (workspace, _) = makeWorkspace()
        let commands = PaletteCatalog.commands(for: workspace)
        let byID = Dictionary(commands.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let newSession = try #require(byID["new-session"])
        #expect(newSession.title == "New Session")
        #expect(newSession.isEnabled)
        #expect(newSession.shortcut == ActionTable.label(forAccel: "<Control><Shift>t"))
        // One tab, one pane: nothing to move to, so shown but disabled.
        #expect(byID["next-tab"]?.isEnabled == false)
        #expect(byID["focus-pane-left"]?.isEnabled == false)
        #expect(byID["split-right"]?.isEnabled == true)
        // The order is the macOS palette's.
        let order = commands.map(\.id)
        #expect(order.firstIndex(of: "new-session")! < order.firstIndex(of: "split-right")!)
        // macOS's browser entries follow New Session.
        #expect(Array(order.prefix(4)) == ["new-session", "new-browser-tab", "new-browser-pane", "clear-terminal"])
        #expect(byID["new-browser-tab"]?.title == "New Browser Tab" && byID["new-browser-tab"]?.isEnabled == true)
        #expect(order.firstIndex(of: "split-right")! < order.firstIndex(of: "split-left")!)
        #expect(order.last == "close-project")
    }

    /// A feature this build lacks is omitted, not shown disabled forever.
    @Test func commandsWithoutTheirFeatureAreOmitted() {
        let (workspace, _) = makeWorkspace()
        var ids = Set(PaletteCatalog.commands(for: workspace).map(\.id))
        for missing in ["find", "settings", "save-file", "toggle-files", "toggle-sidebar", "toggle-info", "zoom-in",
                        "command-palette", "quit", "copy", "tab-switcher"] {
            #expect(!ids.contains(missing), "\(missing) is listed")
        }

        workspace.setHook({ _ in }, for: .find)
        workspace.setHook({ _ in }, for: .settings)
        workspace.availablePanels = [.files]
        ids = Set(PaletteCatalog.commands(for: workspace).map(\.id))
        #expect(ids.isSuperset(of: ["find", "settings", "toggle-files", "toggle-sidebar"]))
        #expect(!ids.contains("toggle-git"))
        #expect(!ids.contains("toggle-info"))
    }

    @Test func projectsAreListedByName() throws {
        let (workspace, _) = makeWorkspace(projects: 3)
        workspace.projects[0].rename(to: "alpha")
        workspace.projects[1].rename(to: "beta")
        workspace.projects[2].rename(to: "gamma")
        let commands = PaletteCatalog.commands(for: workspace)
        let titles = commands.map(\.title)
        #expect(titles.contains("Close Project: gamma"))
        #expect(titles.contains("Switch to Project: alpha"))
        #expect(titles.contains("Switch to Project: beta"))
        #expect(!titles.contains("Switch to Project: gamma"))
        let alpha = try #require(commands.first { $0.title == "Switch to Project: alpha" })
        #expect(alpha.shortcut == ActionTable.label(forAccel: "<Control><Alt>1"))
        alpha.action()
        #expect(workspace.selectedProject === workspace.projects[0])
    }

    @Test func sessionsShowTheirDirectoryWithHomeAbbreviated() throws {
        let (workspace, surfaces) = makeWorkspace(projects: 2)
        workspace.projects[0].rename(to: "myrepo")
        let first = try #require(workspace.projects[0].sessions.first)
        surfaces.setTitle("zsh", of: first)
        // The app's home (`$HOME` first), which the catalog abbreviates;
        // `NSHomeDirectory()` on Linux ignores a throwaway `HOME`.
        let home = AppPaths.home()
        surfaces.cd(first, to: home + "/src/myrepo")

        let sessions = PaletteCatalog.sessions(for: workspace)
        #expect(sessions.count == 2)
        #expect(sessions[0].title == "zsh")
        #expect(sessions[0].subtitle == "~/src/myrepo")
        #expect(sessions[0].searchText == "zsh myrepo ~/src/myrepo")
        #expect(PaletteCatalog.displayDirectory(home, home: home) == "~")
        #expect(PaletteCatalog.displayDirectory("/opt/x", home: home) == "/opt/x")

        sessions[0].action()
        #expect(workspace.selectedProject === workspace.projects[0])
    }

    /// A program's title and a project's name are shown as every label
    /// shows them (`ShownTitle`), and searched as they are, but no more of
    /// either than a label reads.
    @Test func titlesAreShownNeverRawAndSearchedBounded() throws {
        let (workspace, surfaces) = makeWorkspace(projects: 2)
        let first = try #require(workspace.projects[0].sessions.first)
        surfaces.setTitle("ab\u{202E}cd", of: first)
        workspace.projects[1].rename(to: "re\u{200B}po")
        workspace.select(projectID: workspace.projects[1].id)

        let sessions = PaletteCatalog.sessions(for: workspace)
        #expect(sessions[0].title == "ab\u{FFFD}cd")
        #expect(sessions[0].searchText?.hasPrefix("ab\u{202E}cd ab\u{202E}cd") == true, "the real words are searched")
        let commands = PaletteCatalog.commands(for: workspace).map(\.title)
        #expect(commands.contains("Close Project: re\u{FFFD}po"))
        #expect(commands.contains("Switch to Project: ab\u{FFFD}cd"))

        surfaces.setTitle(String(repeating: "x", count: 1_000_000), of: first)
        let long = try #require(PaletteCatalog.sessions(for: workspace).first)
        #expect(long.title.unicodeScalars.count == ShownTitle.maximumScalars && long.title.hasSuffix("…"))
        #expect((long.searchText?.utf8.count ?? .max) <= 2 * ShownTitle.maximumBytes + 2)
    }

    // MARK: The keyboard

    @Test func keysMoveThroughEnabledRowsAndWrap() throws {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        palette.present()
        #expect(palette.isPresented)
        // A header first, then the commands.
        #expect(palette.store.elements.first?.entry == nil)
        #expect(palette.selectedEntry?.id == "new-session")

        activate(palette, "move-down")
        #expect(palette.selectedEntry?.id == "new-browser-tab")
        activate(palette, "move-up")
        activate(palette, "move-up")
        // Wrapped to the last row: the one session.
        #expect(palette.selectedEntry?.section == .session)
        activate(palette, "first")
        #expect(palette.selectedEntry?.id == "new-session")
        activate(palette, "last")
        #expect(palette.selectedEntry?.section == .session)
        activate(palette, "page-up")
        activate(palette, "page-up")
        activate(palette, "page-up")
        #expect(palette.selectedEntry?.id == "new-session")
        activate(palette, "page-down")
        #expect(palette.selectedEntry?.id != "new-session")

        // Disabled rows are never selected, by any key.
        let disabled = Set(palette.store.elements.compactMap { $0.entry }.filter { !$0.isEnabled }.map(\.id))
        #expect(!disabled.isEmpty)
        activate(palette, "first")
        for _ in 0..<palette.store.count {
            activate(palette, "move-down")
            #expect(!disabled.contains(palette.selectedEntry?.id ?? ""))
        }
        palette.close()
    }

    @Test func typingFiltersAndReturnRunsTheSelection() throws {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        palette.present()
        palette.setQuery("split")
        #expect(entryIDs(palette).prefix(4) == ["split-right", "split-left", "split-down", "split-up"])
        #expect(palette.selectedEntry?.id == "split-right")

        let tab = try #require(workspace.selectedProject?.selectedTab)
        #expect(!tab.hasMultiplePanes)
        activate(palette, "run")
        #expect(tab.hasMultiplePanes)
        #expect(!palette.isPresented)
        palette.close()
    }

    @Test func returnOnNothingDoesNothingAndNoMatchesShowsTheEmptyState() {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        palette.present()
        palette.setQuery("qqqqzzzz")
        #expect(palette.store.count == 0)
        #expect(palette.selectedEntry == nil)
        activate(palette, "run")
        #expect(palette.isPresented)
        palette.close()
    }

    /// Escape clears the query first, then closes, as on macOS.
    @Test func escapeClearsThenCloses() {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        palette.present()
        palette.setQuery("split")
        activate(palette, "escape")
        #expect(palette.isPresented)
        #expect(palette.query.isEmpty)
        #expect(palette.selectedEntry?.id == "new-session")
        activate(palette, "escape")
        #expect(!palette.isPresented)
        palette.close()
    }

    /// The command hook toggles; the palette's own Ctrl+Shift+P closes it.
    @Test func theHookToggles() {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        #expect(workspace.hasHook(for: .commandPalette))
        Command.named(.commandPalette)?.run(in: workspace)
        #expect(palette.isPresented)
        Command.named(.commandPalette)?.run(in: workspace)
        #expect(!palette.isPresented)
        palette.present()
        activate(palette, "toggle")
        #expect(!palette.isPresented)
        palette.close()
        #expect(!workspace.hasHook(for: .commandPalette))
    }

    @Test func theKeysAreThePalettesOwnInTheCapturePhase() throws {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        palette.present()
        let window = try #require(palette.window)
        // Each local shortcut controller's phase and keys. GtkWindow brings
        // its own too: focus moves on the arrows and Tab in the bubble phase,
        // after the palette's, and F10 and the Inspector's keys.
        var controllersFound: [(phase: GtkPropagationPhase, triggers: [String])] = []
        let controllers = gtk_widget_observe_controllers(window)!
        for index in 0..<g_list_model_get_n_items(controllers) {
            guard let controller = g_list_model_get_item(controllers, index) else { continue }
            defer { g_object_unref(controller) }
            guard terminal_object_is_a(controller, gtk_shortcut_controller_get_type()) != 0,
                  gtk_shortcut_controller_get_scope(terminal_gtk_shortcut_controller(controller))
                    == GTK_SHORTCUT_SCOPE_LOCAL else { continue }
            var triggers: [String] = []
            let model = terminal_g_list_model(controller)
            for item in 0..<g_list_model_get_n_items(model) {
                guard let shortcut = g_list_model_get_item(model, item) else { continue }
                defer { g_object_unref(shortcut) }
                guard let trigger = gtk_shortcut_get_trigger(terminal_gtk_shortcut(shortcut)),
                      let text = gtk_shortcut_trigger_to_string(trigger) else { continue }
                triggers.append(String(cString: text))
                g_free(text)
            }
            controllersFound.append((gtk_event_controller_get_propagation_phase(OpaquePointer(controller)), triggers))
        }
        g_object_unref(UnsafeMutableRawPointer(controllers))
        let palettes = controllersFound.filter { $0.triggers.contains("<Shift><Control>p") }
        #expect(palettes.count == 1)
        let own = try #require(palettes.first)
        #expect(own.phase == GTK_PHASE_CAPTURE)
        for key in ["Down", "Up", "Page_Down", "Page_Up", "Home", "End", "Return", "Escape"] {
            #expect(own.triggers.contains(key), "\(key) is not bound: \(own.triggers)")
        }
        // No other capture-phase controller on the window (it has a few: F10,
        // the Inspector's keys) claims one of the palette's keys.
        let others = controllersFound.filter { $0.phase == GTK_PHASE_CAPTURE && !$0.triggers.contains("<Shift><Control>p") }
        let claimed = Set(own.triggers).intersection(others.flatMap(\.triggers))
        #expect(claimed.isEmpty, "also bound in the capture phase: \(claimed)")
        palette.close()
    }

    /// A title or a project changing while the palette is open re-lists it,
    /// keeping the selected row selected.
    @Test func theListFollowsTheModelWhileOpen() throws {
        let (workspace, surfaces) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        palette.present()
        let session = try #require(workspace.selectedProject?.sessions.first)
        activate(palette, "last")
        #expect(palette.selectedEntry?.id == "session-\(session.id)")
        surfaces.setTitle("htop", of: session)
        drainMainLoop()
        #expect(palette.selectedEntry?.title == "htop")
        workspace.newProject()
        drainMainLoop()
        #expect(palette.store.elements.compactMap { $0.entry }.filter { $0.section == .session }.count == 2)
        #expect(palette.selectedEntry?.id == "session-\(session.id)")
        palette.dismiss()
        // Closed, it no longer listens.
        surfaces.setTitle("closed", of: session)
        drainMainLoop()
        #expect(palette.store.elements.compactMap { $0.entry }.allSatisfy { $0.title != "closed" })
        palette.close()
    }

    // MARK: Focus

    @Test func focusComesBackToWhatHadIt() {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        #expect(parent.focus == parent.terminal)
        palette.present()
        // The palette's field has its own window's keyboard, not the parent's.
        #expect(gtk_root_get_focus(terminal_gtk_root(palette.window!)) == palette.entry
            || gtk_widget_is_ancestor(gtk_root_get_focus(terminal_gtk_root(palette.window!)), palette.entry) != 0)
        #expect(parent.focus == parent.terminal)
        // Something cleared the parent's focus while the palette was open.
        gtk_root_set_focus(terminal_gtk_root(parent.window), nil)
        palette.dismiss()
        drainMainLoop()
        #expect(parent.focus == parent.terminal)
        palette.close()
    }

    /// A command that moves focus wins over the restore, as on macOS.
    @Test func aCommandsOwnFocusChangeIsKept() {
        let (workspace, _) = makeWorkspace()
        let parent = Parent()
        workspace.setHook({ _ in gtk_widget_grab_focus(parent.other) }, for: .find)
        let palette = makePalette(workspace, parent)
        palette.present()
        palette.setQuery("find")
        #expect(palette.selectedEntry?.id == "find")
        activate(palette, "run")
        drainMainLoop()
        #expect(parent.focus == parent.other)
        palette.close()
    }

    // MARK: Files

    @Test func filesAreHiddenUntilTheAppCanOpenThem() async throws {
        let root = try makeScratchDirectory("palette-files")
        try write("src/main.swift", in: root)
        try write("notes/plan.md", in: root)
        let (workspace, surfaces) = makeWorkspace()
        workspace.selectedProject?.setCustomDirectory(root)
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        palette.present()
        palette.setQuery("main")
        #expect(palette.indexer.root == nil)
        #expect(!palette.store.elements.contains { $0.entry?.section == .file })
        palette.dismiss()

        var opened: [URL] = []
        palette.onOpenFile = { url, _ in opened.append(url) }
        // The session matches "main" through its directory, so it is the top
        // row until the files arrive.
        surfaces.cd(workspace.selectedProject?.sessions.first, to: "/srv/mainline")
        palette.present()
        palette.setQuery("main")
        #expect(palette.indexer.root == root)
        #expect(palette.selectedEntry?.section == .session)
        await palette.indexer.waitUntilSettled()
        drainMainLoop()
        let files = palette.store.elements.compactMap { $0.entry }.filter { $0.section == .file }
        #expect(files.map(\.title) == ["main.swift"])
        // The top row stays selected, and is now the best file, as macOS
        // keeps its selection index while rows arrive.
        #expect(palette.selectedEntry?.title == "main.swift")
        #expect(files.first?.subtitle == "src")
        #expect(files.first?.highlight == [0..<4])
        // The header precedes the file rows.
        #expect(palette.store.elements.contains { $0.id == "header-file" })

        palette.runSelected()
        #expect(opened == [URL(fileURLWithPath: root + "/src/main.swift")])
        #expect(!palette.isPresented)
        // Closing stopped the index; the next opening re-reads the disk.
        #expect(palette.indexer.root == nil)
        palette.close()
    }

    /// A terminal's `cd` while the palette is open moves an unpinned
    /// project's root: the old root's files go at once, the new root's are
    /// listed, and Return opens one of those — never a file of a root no
    /// longer wanted.
    @Test func filesFollowTheRootWhileOpen() async throws {
        let first = try makeScratchDirectory("palette-root-a")
        try write("src/alpha.swift", in: first)
        let second = try makeScratchDirectory("palette-root-b")
        try write("lib/beta.swift", in: second)
        let (workspace, surfaces) = makeWorkspace()
        let session = workspace.selectedProject?.sessions.first
        surfaces.cd(session, to: first)
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        var opened: [URL] = []
        palette.onOpenFile = { url, _ in opened.append(url) }
        func fileTitles() -> [String] {
            palette.store.elements.compactMap { $0.entry }.filter { $0.section == .file }.map(\.title)
        }

        palette.present()
        palette.setQuery("swift")
        #expect(palette.indexer.root == first)
        await palette.indexer.waitUntilSettled()
        drainMainLoop()
        #expect(fileTitles() == ["alpha.swift"])

        surfaces.cd(session, to: second)
        drainMainLoop()
        #expect(palette.indexer.root == second)
        #expect(!fileTitles().contains("alpha.swift"))
        await palette.indexer.waitUntilSettled()
        drainMainLoop()
        #expect(fileTitles() == ["beta.swift"])

        // A change that leaves the root where it is does not re-read it.
        let task = palette.indexer.pendingTask
        surfaces.setTitle("zsh", of: session)
        drainMainLoop()
        #expect(palette.indexer.pendingTask == task)

        let file = try #require(palette.store.elements.compactMap { $0.entry }.first { $0.section == .file })
        file.action()
        #expect(opened == [URL(fileURLWithPath: second + "/lib/beta.swift")])
        palette.dismiss()

        // Closed, a `cd` indexes nothing.
        surfaces.cd(session, to: first)
        drainMainLoop()
        #expect(palette.indexer.root == nil)
        palette.close()
    }

    /// What a result names is checked again when it is chosen: a listed
    /// file replaced since by a link out of the project — or a directory
    /// above it replaced so — is not opened, and the user is told why.
    @Test func aFileReplacedByALinkOutOfTheProjectIsNotOpened() async throws {
        let outside = try makeScratchDirectory("palette-outside")
        try write("secret.txt", in: outside)
        try write("deep/config", in: outside)
        let root = try makeScratchDirectory("palette-swap")
        try write("src/target.swift", in: root)
        try write("lib/config", in: root)
        try write("ok/kept.swift", in: root)
        let (workspace, _) = makeWorkspace()
        workspace.selectedProject?.setCustomDirectory(root)
        let parent = Parent()
        let palette = makePalette(workspace, parent)
        var opened: [URL] = []
        var messages: [String] = []
        palette.onOpenFile = { url, _ in opened.append(url) }
        palette.showMessage = { messages.append($0) }
        func entry(_ title: String) throws -> PaletteEntry {
            try #require(palette.store.elements.compactMap(\.entry).first { $0.section == .file && $0.title == title })
        }

        palette.present()
        palette.setQuery("i")
        await palette.indexer.waitUntilSettled()
        drainMainLoop()
        let target = try entry("target.swift")
        let config = try entry("config")
        let kept = try entry("kept.swift")
        // Drawn with the file's own icon, as macOS's palette.
        #expect(kept.fileIconPath == root + "/ok/kept.swift")

        // Swapped in place, by a rename over it, after it was listed.
        #expect(symlink(outside + "/secret.txt", root + "/src/link") == 0)
        #expect(rename(root + "/src/link", root + "/src/target.swift") == 0)
        target.action()
        // A directory above a listed file swapped the same way.
        #expect(rename(root + "/lib", root + "/lib-moved") == 0)
        #expect(symlink(outside + "/deep", root + "/lib") == 0)
        config.action()
        #expect(opened.isEmpty)
        #expect(messages == [
            "“src/target.swift” is no longer a file inside the project, so it was not opened.",
            "“lib/config” is no longer a file inside the project, so it was not opened.",
        ])

        // One still where it was opens as before, with what it was checked
        // to be: the document reads only that file, inside the root.
        var confinements: [FileConfinement] = []
        palette.onOpenFile = { url, confinement in
            opened.append(url)
            confinements.append(confinement)
        }
        kept.action()
        #expect(opened == [URL(fileURLWithPath: root + "/ok/kept.swift")])
        #expect(messages.count == 2)
        let confinement = try #require(confinements.first)
        #expect(confinement.root == URL(fileURLWithPath: root).resolvingSymlinksInPath().path)
        palette.close()

        // Swapped after it was chosen, before the editor reads it: the
        // document refuses, and nothing of the outside file is shown.
        #expect(symlink(outside + "/secret.txt", root + "/ok/link") == 0)
        #expect(rename(root + "/ok/link", root + "/ok/kept.swift") == 0)
        let document = FileDocument(path: root + "/ok/kept.swift", confinement: confinement)
        await document.loadIfNeeded()?.value
        #expect(document.content == .unavailable(FileConfinement.replacedMessage))
    }

    // MARK: Rows

    /// A file result shows its file's coloured icon at 15 points, as
    /// macOS's palette; a command shows its symbol at 16 when the row is
    /// reused for one.
    @Test func aFileRowShowsItsFilesIcon() async throws {
        let view = PaletteRowView()
        g_object_ref_sink(view.widget)
        defer { g_object_unref(view.widget) }
        var file = PaletteEntry(
            id: "file-/p/Package.swift", section: .file, title: "Package.swift", iconName: "text-x-generic-symbolic"
        ) {}
        file.fileIconPath = "/p/Package.swift"
        view.show(PaletteRow(entry: file))
        let image = terminal_gtk_image(view.icon)
        let deadline = Date().addingTimeInterval(5)
        while gtk_image_get_storage_type(image) != GTK_IMAGE_PAINTABLE, Date() < deadline {
            drainMainLoop()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        #expect(gtk_image_get_paintable(image) == FileTypeIcons.texture(
            for: FileTypeIcons.key(forPath: "/p/Package.swift", size: 15, scale: gtk_widget_get_scale_factor(view.icon))
        ))
        view.show(PaletteRow(entry: PaletteEntry(id: "c", section: .command, title: "New Tab", iconName: "tab-new-symbolic") {}))
        #expect(gtk_image_get_icon_name(image).map { String(cString: $0) } == "tab-new-symbolic")
        #expect(gtk_image_get_pixel_size(image) == 16)
    }

    /// Untrusted text is plain text: no markup, one line.
    @Test func rowsShowTitlesLiterally() throws {
        let view = PaletteRowView()
        let hostile = "<b>bold</b> & <span size=\"9999\">x</span>\nsecond"
        view.show(PaletteRow(entry: PaletteEntry(
            id: "x", section: .session, title: hostile, subtitle: "~/<i>dir</i>", iconName: "utilities-terminal-symbolic"
        ) {}))
        var labels: [UnsafeMutablePointer<GtkWidget>] = []
        var stack = [view.widget]
        while let widget = stack.popLast() {
            if terminal_object_is_a(UnsafeMutableRawPointer(widget), gtk_label_get_type()) != 0 { labels.append(widget) }
            var child = gtk_widget_get_first_child(widget)
            while let next = child {
                stack.append(next)
                child = gtk_widget_get_next_sibling(next)
            }
        }
        let texts = labels.map { gtk_label_get_label(terminal_gtk_label($0)).map { String(cString: $0) } ?? "" }
        #expect(texts.contains(hostile))
        #expect(texts.contains("~/<i>dir</i>"))
        for label in labels {
            #expect(gtk_label_get_use_markup(terminal_gtk_label(label)) == 0)
            #expect(gtk_label_get_single_line_mode(terminal_gtk_label(label)) != 0)
        }
        g_object_ref_sink(view.widget)
        g_object_unref(view.widget)
    }

    @Test func highlightIsAttributesOverPlainText() throws {
        let attributes = try #require(PaletteRowView.highlightAttributes("é-main.c", [2..<6]))
        defer { pango_attr_list_unref(attributes) }
        let iterator = pango_attr_list_get_iterator(attributes)!
        defer { pango_attr_iterator_destroy(iterator) }
        var start: Int32 = 0
        var end: Int32 = 0
        pango_attr_iterator_range(iterator, &start, &end)
        // "é" is two bytes: scalar 2 is byte 3.
        if start == 0 {
            pango_attr_iterator_next(iterator)
            pango_attr_iterator_range(iterator, &start, &end)
        }
        #expect(start == 3 && end == 7)
        #expect(PaletteRowView.highlightAttributes("abc", []) == nil)
    }
}
