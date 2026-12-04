//
//  ShellCheck+Small.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellEditor
import ShellSettings
import TerminalApp
import TerminalResources
import WorkspaceModel

extension ShellCheck {
    // MARK: - The menu, the FPS badge and the language setting

    /// The primary menu holds macOS's entries — the Find submenu, Save, Next
    /// Agent Needing Attention, the projects and tabs by name — rebuilt each
    /// time it opens; the FPS badge shows from the palette, counts only
    /// while it shows in an active window; Settings' Language waits for a
    /// relaunch and says so; the lookups follow the language the launch
    /// applies.
    func menuBadgeAndLanguage() async throws {
        let shell = try unwrap(shell, "the shell")
        let input = try unwrap(input, "the injector")
        let first = try unwrap(workspace.projects.first, "a project")
        let name = first.name

        // A name with an underscore, which a menu would read as a mnemonic.
        first.rename(to: "menu_check")
        try await placeAndFocusWindow()
        var labels = try await openPrimaryMenu()
        let project = try unwrap(workspace.selectedProject, "the selected project")
        let tabTitles = project.tabs.prefix(9).enumerated().map { index, tab in
            tab.displayTitle ?? AppText.tabNumber(index + 1)
        }
        for entry in ["Find", "Find…", "Find and Replace…", "Find Next", "Find Previous", "Save", "Close Pane",
                      "Next Agent Needing Attention", "Projects", "Tabs"] {
            expect(labels.contains(entry), "the menu has \(entry)")
        }
        expect(
            labels.contains("menu_check") && workspace.projects.prefix(9).allSatisfy { labels.contains($0.name) },
            "the Projects submenu names every project, underscores kept (\(workspace.projects.map(\.name)))"
        )
        expect(tabTitles.allSatisfy(labels.contains), "the Tabs submenu names the project's tabs (\(tabTitles))")
        // Each runs by the tab's or project's ID, an action GTK has no key
        // for, so the key beside it is drawn from the numbered command's.
        let shownKeys = try primaryMenuEntryKeys()
        let wantedKeys = tabTitles.enumerated().map { index, title in
            (title, ActionTable.label(forAccel: "<Control>\(index + 1)") ?? "?")
        } + workspace.projects.prefix(9).enumerated().map { index, project in
            (project.name, ActionTable.label(forAccel: "<Alt>\(index + 1)") ?? "?")
        }
        expect(
            wantedKeys.allSatisfy { wanted in shownKeys.contains { $0.text == wanted.0 && $0.key == wanted.1 } },
            "each named tab and project shows the Ctrl+N or Alt+N that selects it (\(shownKeys.filter { !$0.key.isEmpty }))"
        )
        try await shoot("primary-menu", focus: false, extra: (width: 360, minHeight: 900))
        try await closePrimaryMenu()
        first.rename(to: name)
        labels = try await openPrimaryMenu()
        expect(labels.contains(name) && !labels.contains("menu_check"), "and opened again it follows a rename")
        try await closePrimaryMenu()

        // The FPS badge, from the palette as a user shows it.
        let badge = window.fpsBadge
        expect(gtk_widget_get_visible(badge.widget) == 0 && !badge.isCounting, "the FPS badge is hidden at launch")
        // The key straight after the menu closed: GTK 4.6 left the menu,
        // closed by a call with the keyboard inside it, taking every key
        // until `FocusRepairs` gave the keyboard back.
        input.tap(UInt(Character("p").asciiValue!), holding: [Keysym.altL])
        try await until("the palette from Alt+P right after the menu closed") { [self] in paletteWindow() != nil }
        expect(true, "Alt+P right after the menu closes opens the palette")
        let palette = try unwrap(paletteWindow(), "the palette's window")
        input.focus(try unwrap(xid(of: palette), "the palette's X window"))
        try await until("the palette to be active") { gtk_window_is_active(palette) != 0 }
        input.type("show fps")
        await settle(0.3)
        input.tap(Keysym.returnKey)
        try await until("the badge") { [self] in workspace.isFPSCounterVisible && gtk_widget_get_visible(badge.widget) != 0 }
        try await until("the palette to close") { [self] in paletteWindow() == nil }
        try await placeAndFocusWindow()
        try await until("a rate", timeout: 6) { badge.isCounting && badge.fps > 0 }
        let reading = Self.labelText(badge.widget)
        expect(
            (1...1000).contains(badge.fps) && reading == "\(badge.fps) fps",
            "Show FPS Counter shows the window's frame rate (\(reading))"
        )
        try await shoot("fps-badge")

        // Settings' language row, which also takes the keyboard from the
        // main window: the badge stops counting while it is inactive.
        activate("settings")
        try await until("the settings window") {
            SettingsWindow.current.map { gtk_widget_get_visible($0.window) != 0 } ?? false
        }
        let settingsWindow = try unwrap(SettingsWindow.current, "the settings window")
        let settingsXID = try unwrap(xid(of: terminal_gtk_window(settingsWindow.window)), "its X window")
        input.moveWindow(settingsXID, toX: Int(gtk_widget_get_width(window.widget)) + 20, y: 0)
        input.focus(settingsXID)
        try await until("the main window to be inactive") { [self] in gtk_window_is_active(window.window) == 0 }
        try await until("the badge to pause") { !badge.isCounting }
        expect(badge.fps == 0, "the badge stops counting while the window is inactive")

        let note = "Relaunch Terminal to apply the language change."
        expect(label("Language", in: settingsWindow.window) != nil, "Settings has macOS's Language row")
        expect(label(note, in: settingsWindow.window) == nil, "with nothing to relaunch for at first")
        shell.settings.language = .japanese
        try await until("the relaunch row") { [self] in
            label(note, in: settingsWindow.window) != nil && label("Relaunch Terminal", in: settingsWindow.window) != nil
                && label("日本語", in: settingsWindow.window) != nil
        }
        let file = (try? String(contentsOf: paths.settingsFile, encoding: .utf8)) ?? ""
        expect(
            file.contains("AppleLanguages = [\"ja\"]\n"),
            "choosing 日本語 saves it under macOS's key and offers Relaunch Terminal"
        )
        try await shoot("settings-language")
        shell.settings.language = .system
        try await until("the relaunch row to go") { [self] in label(note, in: settingsWindow.window) == nil }
        expect(!((try? String(contentsOf: paths.settingsFile, encoding: .utf8)) ?? "").contains("AppleLanguages"),
               "and choosing the system's again removes the key and the row")
        settingsWindow.close()
        try await until("the settings window to close") { SettingsWindow.current == nil }
        try await placeAndFocusWindow()
        try await until("the badge to count again") { badge.isCounting }
        activate("toggle-fps-counter")
        try await until("the badge to hide") { gtk_widget_get_visible(badge.widget) == 0 }
        expect(!badge.isCounting, "Hide FPS Counter hides the badge and stops its frame callback")

        // What the launch does with a saved language, in this process for a
        // moment: every lookup answers in it, and the check's own language
        // comes back.
        AppLocalization.useLanguage("ja")
        let japanese = AppText.tabsMenu
        CheckEnvironment.useCheckLanguage()
        expect(japanese == "タブ" && AppText.tabsMenu == "Tabs", "the language hook reaches every lookup (\(japanese))")

        // The Settings window opened in each language, as after a relaunch
        // into it: its title once stayed English while its rows were
        // translated — macOS's catalog has no plain "Settings" to carry over.
        for (language, name, title, languageRow) in [
            ("ja", "japanese", "設定", "言語"), ("zh-Hans", "chinese", "设置", "语言"),
        ] {
            try await checkSettings(in: language, named: name, title: title, languageRow: languageRow)
        }
    }

    /// Opens Settings with every lookup answering in `language`, checks
    /// its title and rows, shoots it, and closes it.
    private func checkSettings(in language: String, named name: String, title: String, languageRow: String) async throws {
        let shell = try unwrap(shell, "the shell")
        AppLocalization.useLanguage(language)
        activate("settings")
        try await until("the settings window, in \(language)") {
            SettingsWindow.current.map { gtk_widget_get_visible($0.window) != 0 } ?? false
        }
        let settingsWindow = try unwrap(SettingsWindow.current, "the settings window")
        let shown = gtk_window_get_title(terminal_gtk_window(settingsWindow.window)).map { String(cString: $0) } ?? ""
        expect(shown == title && label(languageRow, in: settingsWindow.window) != nil,
               "the Settings window's title reads in \(language) with its rows (\(shown))")
        // The window looks a row's text up again whenever it renders — on
        // any setting's change, the shots' theme switches included — so the
        // language stays set until the window closes, as after a relaunch it
        // stays for the run. The Toolbar row's line once showed English
        // here: the language went back before the shots re-rendered it.
        let helpKey = switch shell.settings.toolbarVisibility {
        case .auto: "Shows the toolbar only in Git repositories"
        case .always: "Shows the toolbar in every project"
        case .hide: "Keeps the toolbar hidden"
        }
        let help = AppLocalization.string(forKey: helpKey)
        try await shoot("settings-\(name)")
        SettingsWindow.agentIntegrationsChanged()
        try await until("the Toolbar row's line in \(language)") { [self] in
            label(help, in: settingsWindow.window) != nil
        }
        expect(help != helpKey, "the Toolbar row's line reads in \(language) after the window renders again (\(help))")
        settingsWindow.close()
        try await until("the \(language) settings window to close") { SettingsWindow.current == nil }
        CheckEnvironment.useCheckLanguage()
        try await placeAndFocusWindow()
    }

    /// Opens the header's menu and returns every label in it, its
    /// submenus' included.
    private func openPrimaryMenu() async throws -> [String] {
        gtk_menu_button_popup(terminal_gtk_menu_button(window.menuButton))
        try await until("the primary menu") { [self] in primaryMenuPopover() != nil }
        return widgetLabels(in: try unwrap(primaryMenuPopover(), "the menu's popover"))
    }

    private func closePrimaryMenu() async throws {
        gtk_menu_button_popdown(terminal_gtk_menu_button(window.menuButton))
        try await until("the primary menu to close") { [self] in primaryMenuPopover() == nil }
    }

    /// Every entry of the open primary menu as its text and the key drawn
    /// beside it, "" for none: a `GtkModelButton`'s labels, text first.
    private func primaryMenuEntryKeys() throws -> [(text: String, key: String)] {
        let popover = try unwrap(primaryMenuPopover(), "the menu's popover")
        return descendants(of: popover, type: g_type_from_name("GtkModelButton")).map { button in
            let texts = widgetLabels(in: button)
            return (texts.first ?? "", texts.count > 1 ? texts[texts.count - 1] : "")
        }
    }

    private func primaryMenuPopover() -> UnsafeMutablePointer<GtkWidget>? {
        descendants(of: window.menuButton, type: gtk_popover_menu_get_type()).first { gtk_widget_get_mapped($0) != 0 }
    }

    // MARK: - Folders from the file manager

    /// The entry declares folders, so a file manager offers Terminal in a
    /// folder's Open With; `%F` stays the one placeholder; and an entry an
    /// earlier install wrote without the key is still the command's own, so
    /// installing again upgrades it.
    func desktopEntryOpensFolders() async throws {
        let entry = DesktopEntry.contents(executable: "/opt/My Apps/terminal-linux", icon: "x")
        expect(entry.contains("\nMimeType=inode/directory;\n"), "the entry declares folders (inode/directory)")
        expect(Self.glibExec(entry) == ["/opt/My Apps/terminal-linux", "%F"], "and Exec takes them as %F, one argument each")

        let installed = try DesktopEntry.install(paths: paths, executable: "/opt/My Apps/terminal-linux")
        let current = (try? String(contentsOf: paths.desktopFile, encoding: .utf8)) ?? ""
        let marker = "\(DesktopEntry.generatedKey)="
        let body = try unwrap(current.range(of: "\n" + marker).map { String(current[..<$0.lowerBound]) + "\n" }, "the body")
        let older = body.replacingOccurrences(of: "MimeType=inode/directory;\n", with: "")
        let olderEntry = older + marker + DesktopEntry.checksum(older) + "\n"
        try Data(olderEntry.utf8).write(to: paths.desktopFile)
        expect(DesktopEntry.isGenerated(olderEntry) && !olderEntry.contains("MimeType"), "an entry from before the key is still the command's own")
        try DesktopEntry.install(paths: paths, executable: "/opt/My Apps/terminal-linux")
        let upgraded = (try? String(contentsOf: paths.desktopFile, encoding: .utf8)) ?? ""
        expect(
            upgraded.contains("\nMimeType=inode/directory;\n") && DesktopEntry.isGenerated(upgraded),
            "and installing again upgrades it (\(installed.count) files the first time)"
        )
        // The index file managers find a folder's apps through.
        let cache = paths.desktopFile.deletingLastPathComponent().appendingPathComponent("mimeinfo.cache")
        let registration = "inode/directory=\(paths.desktopFile.lastPathComponent);"
        let tool = DesktopEntry.mimeCacheTool()
        if tool != nil {
            let indexed = (try? String(contentsOf: cache, encoding: .utf8)) ?? ""
            expect(indexed.contains(registration), "installing registers Terminal for folders in the MIME cache")
        } else {
            expect(installed.contains { $0.hasPrefix("not updated \(cache.path)") }, "installing says the MIME cache could not be updated")
        }
        let removed = try DesktopEntry.uninstall(paths: paths)
        expect(!FileManager.default.fileExists(atPath: paths.desktopFile.path), "uninstalling removes the upgraded entry")
        if tool != nil {
            let indexed = (try? String(contentsOf: cache, encoding: .utf8)) ?? ""
            expect(
                !indexed.contains(registration) && removed.contains("updated \(cache.path)"),
                "and takes Terminal out of the MIME cache, which stays: it is update-desktop-database's"
            )
        }

        // Several folders, as a file manager hands them over: each a
        // directory to open, a space in a name included.
        let folders = ["\(root)/work/open-with one", "\(root)/work/open-with-two"]
        for folder in folders { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        expect(
            TerminalApplication.launchArguments(folders) == folders,
            "two folders passed as %F expands them are both opened as projects"
        )
    }

    // MARK: - The menu's own actions, and relaunching

    /// Find Next, Find and Replace and Save from the menu act on the focused
    /// terminal or editor; Relaunch Terminal goes through the quit's
    /// prompts — Cancel keeps everything and leaves a later Quit a plain
    /// quit — and then asks for the new process; the next launch runs in
    /// the saved language.
    func menuActionsAndRelaunch() async throws {
        var shell: AppShell
        if let current = self.shell, !current.isQuitting {
            shell = current
        } else {
            shell = try await relaunch()
        }
        let input = try unwrap(input, "the injector")
        if workspace.projects.isEmpty { workspace.newProject() }
        let project = try unwrap(workspace.selectedProject, "a project")
        // A terminal of its own: the agents' panes run their fake agent.
        workspace.newSession()
        let session = try unwrap(project.selectedSession, "a terminal")
        let terminal = try unwrap(surface(session), "its surface")
        try await untilPrompt(session)
        let findNext = try unwrap(Command.named(.findNext), "Find Next").name
        let findAndReplace = try unwrap(Command.named(.findAndReplace), "Find and Replace").name
        try await until("the menu's entries to follow the terminal") { [self] in
            !isActionEnabled(findNext) && isActionEnabled("menu-find-previous")
                && !isActionEnabled(findAndReplace) && !isActionEnabled("menu-save")
        }
        expect(true, "with a terminal focused, Find Previous is enabled; Find Next, until something is searched, "
               + "Find and Replace and Save are not")
        try await run("printf 'me%s\\n' nu-needle nu-needle", in: session, expecting: "menu-needle")
        activate("find")
        try await until("the terminal's find bar") { gtk_widget_get_visible(terminal.findBar.widget) != 0 }
        gtk_editable_set_text(terminal_gtk_editable(terminal.findBar.entry), "menu-needle")
        try await until("a count") { Self.labelText(terminal.findBar.countLabel).hasSuffix("2") }
        try await until("Find Next to come on with a search") { [self] in isActionEnabled(findNext) }
        let before = Self.labelText(terminal.findBar.countLabel)
        activate(findNext)
        try await until("Find Next to step") { Self.labelText(terminal.findBar.countLabel) != before }
        let after = Self.labelText(terminal.findBar.countLabel)
        activate("menu-find-previous")
        try await until("Find Previous to step back") { Self.labelText(terminal.findBar.countLabel) != after }
        expect(true, "Find Next and Find Previous from the menu step through the terminal's matches (\(before) → \(after))")
        Command.named(.findBarClose)?.run(in: workspace)
        try await until("the bar to close") { gtk_widget_get_visible(terminal.findBar.widget) == 0 }

        let path = "\(root)/work/menu-notes.txt"
        FileManager.default.createFile(atPath: path, contents: Data("alpha beta\n".utf8))
        let notes = project.openFile(path)
        try await until("the file's editor") { [self] in fileSurface(notes).map { gtk_widget_get_mapped($0.sourceView) != 0 } ?? false }
        let editor = try unwrap(fileSurface(notes), "the editor")
        try await placeAndFocusWindow()
        editor.focus()
        try await until("the editor's keyboard") { [self] in focusedWidget() == editor.sourceView }
        try await until("the menu's entries to follow the editor") { [self] in
            isActionEnabled(findNext) && isActionEnabled(findAndReplace) && isActionEnabled("menu-save")
        }
        expect(true, "with a file focused, Find and Replace and Save are enabled too")
        activate(findAndReplace)
        try await until("the replace bar") { [self] in label("Replace All", in: window.widget) != nil }
        expect(true, "Find and Replace… from the menu opens the editor's replace bar")

        editor.focus()
        try await until("the editor's keyboard") { [self] in focusedWidget() == editor.sourceView }
        input.type("x")
        try await until("unsaved") { notes.isDirty }

        // Relaunch, cancelled at the unsaved file's prompt.
        var relaunched = false
        var quitHappened = false
        shell.onRelaunch = { relaunched = true }
        shell.onQuit = { quitHappened = true }
        shell.settings.language = .japanese
        let relaunchButton = try await settingsRelaunchButton()
        terminal_button_emit_clicked(terminal_gtk_button(relaunchButton))
        // Not `untilDialog`: Settings is over the window too.
        try await until("the unsaved file's prompt") { [self] in unsavedPrompt() != nil }
        let dialog = try unwrap(unsavedPrompt(), "the prompt")
        let labels = NestedDisplay.labels(in: dialog)
        expect(
            labels.contains(EditorText.saveChangesTitle(notes.name)),
            "Relaunch Terminal with an unsaved file asks about it first (\(labels.filter { !$0.isEmpty }))"
        )
        gtk_dialog_response(terminal_gtk_dialog(dialog), 0)
        try await until("the prompt to go") { [self] in unsavedPrompt() == nil }
        await settle(0.2)
        expect(
            !relaunched && !quitHappened && !shell.isQuitting && notes.isDirty,
            "Cancel keeps the app, the edits and the terminals: no relaunch"
        )

        activate("menu-save")
        try await until("saved") { !notes.isDirty }
        expect(true, "Save from the menu saves the focused file")

        // A Quit after the cancelled relaunch is only a quit.
        SettingsWindow.current?.close()
        activate("quit")
        try await until("the quit") { quitHappened }
        expect(!relaunched, "a Quit after a cancelled relaunch does not relaunch")

        // Relaunch Terminal for real.
        shell = try await relaunch()
        expect(shell.settings.activeLanguage == .japanese, "the saved language is the next run's")
        shell.settings.language = .simplifiedChinese
        relaunched = false
        quitHappened = false
        shell.onRelaunch = { relaunched = true }
        shell.onQuit = { quitHappened = true }
        terminal_button_emit_clicked(terminal_gtk_button(try await settingsRelaunchButton()))
        try await until("the relaunch's quit") { quitHappened }
        expect(relaunched && window.isDestroyed, "Relaunch Terminal quits as Quit does, then asks for the new process")
        let executable = Relaunch.executable()
        expect(
            Relaunch.problem() == nil && FileManager.default.isExecutableFile(atPath: executable),
            "which is this program, still there to start (\(executable))"
        )
        expect(
            Relaunch.program.map { fcntl($0.descriptor, F_GETFD) & FD_CLOEXEC != 0 && $0.path == executable } == true,
            "and held open since the button, close-on-exec, for the exec to run"
        )
        expect(AppSettings.savedLanguage(paths: paths) == .simplifiedChinese, "and the launch will read 简体中文")

        shell = try await relaunch()
        expect(
            shell.settings.activeLanguage == .simplifiedChinese && !shell.settings.languageRequiresRelaunch,
            "relaunched, the language is the running one and nothing waits"
        )
        shell.settings.language = .system
    }

    /// A `GtkDialog` over the main window: the unsaved-changes prompt.
    private func unsavedPrompt() -> UnsafeMutablePointer<GtkWindow>? {
        otherWindows().first { candidate in
            gtk_window_get_transient_for(candidate) == window.window
                && terminal_object_is_a(UnsafeMutableRawPointer(candidate), gtk_dialog_get_type()) != 0
        }
    }

    /// The settings window's Relaunch Terminal button, once it shows.
    private func settingsRelaunchButton() async throws -> UnsafeMutablePointer<GtkWidget> {
        activate("settings")
        try await until("the settings window") {
            SettingsWindow.current.map { gtk_widget_get_visible($0.window) != 0 } ?? false
        }
        let settingsWindow = try unwrap(SettingsWindow.current, "the settings window")
        try await until("the relaunch button") { [self] in label("Relaunch Terminal", in: settingsWindow.window) != nil }
        let text = try unwrap(label("Relaunch Terminal", in: settingsWindow.window), "its label")
        return try unwrap(gtk_widget_get_ancestor(text, gtk_button_get_type()), "the button")
    }
}
