//
//  ShellCheck+WindowContext.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellEditor
import ShellSettings
import TerminalApp
import WorkspaceModel

/// The window a request is for, carried rather than looked up again, with
/// two windows and focus moving between them: Settings is the app's and
/// survives any one window; a prompt sits over the window whose document it
/// is, which comes forward first, whichever window is in front when its
/// turn comes; a prompt blocks only its own window — real keys and clicks
/// reach the other, and not the one under the prompt — so another window's
/// close and prompts go ahead, closing the asking window again shows its
/// prompt, and a Quit joins the prompt already open rather than asking
/// twice, holding a second launch's directory meanwhile; the menu's
/// numbered tabs and projects act on what they named, and the open menu
/// closes when they move; a new window the desktop refused the keyboard is
/// not where the keys go.
extension ShellCheck {
    func windowContext() async throws {
        let shell = try await liveShell()
        let first = try unwrap(shell.windows.first, "the first window")
        try await settingsFollowsTheWindowAsking(shell, first: first)
        try await aNewWindowRefusedTheKeyboard(shell, first: first)

        activate("new-window")
        try await until("a second window") { shell.windows.count == 2 }
        let second = shell.windows[1]
        try await until("the second window to map") { gtk_widget_get_mapped(second.window.widget) != 0 }
        try await focus(second, x: 890)
        try await menuEntriesActOnWhatTheyNamed(second)

        let directory = "\(root)/work/context"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for name in ["a1.txt", "a2.txt", "b1.txt"] {
            FileManager.default.createFile(atPath: "\(directory)/\(name)", contents: Data("\(name)\n".utf8))
        }
        try await focus(first)
        let projectA = first.workspace.openDirectories([directory])[0]
        let a1 = try await dirtyFile(projectA.openFile("\(directory)/a1.txt"), in: first)
        let a2 = try await dirtyFile(projectA.openFile("\(directory)/a2.txt"), in: first)
        try await focus(second, x: 890)
        let projectB = second.workspace.openDirectories([directory])[0]
        let b1 = try await dirtyFile(projectB.openFile("\(directory)/b1.txt"), in: second)

        try await promptAfterFocusMoved(shell, first: first, second: second, project: projectA)
        try await promptsBlockOnlyTheirWindow(shell, first: first, second: second, project: projectB, file: b1)
        try await quitJoinsTheOpenPrompt(shell, first: first, second: second, files: [a1, a2], other: b1)
        try await aCloseThatCannotBeSavedSaysSo(shell, remaining: second)
    }

    /// The shell left by the step before, or a fresh one.
    private func liveShell() async throws -> AppShell {
        if let current = shell, !current.isQuitting { return current }
        return try await relaunch()
    }

    // MARK: - Settings

    /// Settings opened from one window, asked for again from another, and
    /// both windows it sat over closing while the app runs on.
    private func settingsFollowsTheWindowAsking(_ shell: AppShell, first: AppWindow) async throws {
        SettingsWindow.current?.close()
        let wasFront = shell.frontWindow
        activate("new-window")
        // In the same turn, before the server has moved the keyboard: what
        // a command issued right after New Window acts on.
        expect(
            shell.windows.count == 2 && wasFront !== shell.windows[1] && shell.frontWindow === shell.windows[1],
            "New Window's window is the front one as soon as it opens, before it is active"
        )
        try await until("another window") { shell.windows.count == 2 }
        let other = shell.windows[1]
        try await until("it to map") { gtk_widget_get_mapped(other.window.widget) != 0 }
        try await focus(other, x: 890)
        let settings = try await openSettings()
        expect(settings.parent == other.window.window, "Settings opens over the window it was asked from")
        try await focus(first)
        let again = try await openSettings()
        expect(
            again === settings && settings.parent == first.window.window,
            "asked from another window, the one Settings window moves over it"
        )

        // Back over the other window, which then closes — while an alert of
        // Settings' own is open over it, as the relaunch alert would be.
        try await focus(other, x: 890)
        _ = try await openSettings()
        expect(settings.parent == other.window.window, "and back")
        let settingsWindow = terminal_gtk_window(settings.window)
        expect(
            gtk_window_get_group(settingsWindow) == gtk_window_get_group(other.window.window)
                && gtk_window_get_group(other.window.window) != gtk_window_get_group(first.window.window),
            "each window is a window group of its own, and Settings is in the group of the window it is over"
        )
        Task { @MainActor in
            _ = await Dialogs.confirm(
                parent: settingsWindow, title: "Settings' own alert", body: "",
                buttons: [DialogButton("OK", role: .cancel, isDefault: true)], type: GTK_MESSAGE_ERROR
            )
        }
        func settingsAlert() -> UnsafeMutablePointer<GtkWindow>? {
            otherWindows().first { gtk_window_get_transient_for($0) == settingsWindow && gtk_window_get_modal($0) != 0 }
        }
        try await until("Settings' alert") { settingsAlert() != nil }
        let alert = try unwrap(settingsAlert(), "Settings' alert")
        gtk_window_close(other.window.window)
        try await until("the other window to close") { shell.windows.count == 1 && other.window.isDestroyed }
        await settle(0.3)
        expect(
            SettingsWindow.current === settings && gtk_widget_get_visible(settings.window) != 0,
            "the window Settings sat over closing leaves Settings open for the others"
        )
        expect(
            settings.isMovePending && settings.parent != first.window.window,
            "while its own alert is open it stays out of the window now in front, which its alert would hold"
        )
        gtk_dialog_response(terminal_gtk_dialog(alert), 0)
        try await until("Settings' alert to go") { settingsAlert() == nil }
        await settle(0.2)
        expect(
            !settings.isMovePending && settings.parent == first.window.window
                && gtk_window_get_group(settingsWindow) == gtk_window_get_group(first.window.window),
            "once the alert closes, Settings moves over the window now in front, into its group"
        )
        settings.close()
        try await until("Settings to close") { SettingsWindow.current == nil }
    }

    // MARK: - A key before New Window's window has the keyboard

    /// New Window's window is the front one on the app's word until it has
    /// the keyboard — but a key typed meanwhile in the window that still
    /// has it comes from there, and acts there: what happens for good when
    /// a desktop refuses the new window the keyboard. The key is sent in the
    /// same turn as New Window, so the server delivers it to the first
    /// window ahead of the new window's map and focus request, which GTK has
    /// not sent yet. (With no window manager the new window always gets the
    /// keyboard in the end, so the time limit for one that never does is
    /// `OpeningWindowTests`'.)
    private func aNewWindowRefusedTheKeyboard(_ shell: AppShell, first: AppWindow) async throws {
        let input = try unwrap(input, "the injector")
        func tabs(_ window: AppWindow) -> Int { window.workspace.projects.reduce(0) { $0 + $1.tabs.count } }
        try await focus(first)
        let before = tabs(first)
        activate("new-window")
        let opened = try unwrap(shell.windows.last, "New Window's window")
        let openedTabs = tabs(opened)
        expect(shell.windows.count == 2 && shell.frontWindow === opened, "New Window's window is the front one at once")
        input.tap(UInt(Character("t").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("New Session from the key") { tabs(first) != before || tabs(opened) != openedTabs }
        expect(
            tabs(first) == before + 1 && tabs(opened) == openedTabs,
            "a key typed in the window that still has the keyboard acts there, not on the window just opened"
        )
        if let project = first.workspace.selectedProject, let tab = project.selectedTab, tabs(first) == before + 1 {
            project.close(tab)
        }
        try await until("New Window's window to map") { gtk_widget_get_mapped(opened.window.widget) != 0 }
        gtk_window_close(opened.window.window)
        try await until("the extra window to close") { shell.windows.count == 1 && opened.window.isDestroyed }
        try await focus(first)
    }

    // MARK: - Activating while a quit asks

    /// The app activated — a second launch with nothing to open — while the
    /// failed-save question is open and not in front: the question comes
    /// forward, rather than a launch that seems to do nothing. A real key
    /// in the window first, so GDK presents with a time the server takes.
    func activatingBringsTheQuestionForward(_ shell: AppShell, dialog: UnsafeMutablePointer<GtkWindow>) async throws {
        let input = try unwrap(input, "the injector")
        input.focus(try unwrap(xid(of: window.window), "the window's X id"))
        try await until("the question to lose the keyboard") { gtk_window_is_active(dialog) == 0 }
        input.tap(Keysym.shiftL)
        await settle(0.2)
        shell.open(handedOver: [])
        try await until("the question to come forward") { gtk_window_is_active(dialog) != 0 }
        expect(true, "activating the app while the failed-save question is open brings the question forward")
    }

    /// Settings, from the front window, by its key — as the user asks, so
    /// GDK presents it with that key's time: an action run with no event
    /// would present it with the last input's, older than the focus moves
    /// made here since, and X would refuse it the keyboard. Once it is up
    /// with the keyboard — which, with no window manager, it takes a moment
    /// after it maps, and which would undo a focus move made before.
    private func openSettings() async throws -> SettingsWindow {
        let input = try unwrap(input, "the injector")
        input.tap(UInt(Character(",").asciiValue!), holding: [Keysym.controlL])
        try await until("the settings window to have the keyboard") {
            SettingsWindow.current.map {
                gtk_widget_get_mapped($0.window) != 0 && gtk_window_is_active(terminal_gtk_window($0.window)) != 0
            } ?? false
        }
        await settle(0.2)
        return try unwrap(SettingsWindow.current, "the settings window")
    }

    // MARK: - The menu

    /// The menu's numbered entries, built while three tabs and three
    /// projects are there, clicked after the first of each has gone.
    private func menuEntriesActOnWhatTheyNamed(_ window: AppWindow) async throws {
        let workspace = window.workspace
        let names = ["menu-p1", "menu-p2", "menu-p3"]
        for name in names {
            try FileManager.default.createDirectory(atPath: "\(root)/work/\(name)", withIntermediateDirectories: true)
        }
        let projects = workspace.openDirectories(names.map { "\(root)/work/\($0)" })
        let project = projects[2]
        project.newSession()
        project.newSession()
        try await until("three tabs") { project.tabs.count == 3 }
        for (tab, title) in zip(project.tabs, ["alpha", "beta", "gamma"]) { tab.rename(to: title) }
        let beta = project.tabs[1]
        let menu = AppCommands.primaryMenu(for: workspace)
        let tabEntry = try unwrap(Self.menuEntry(labelled: "beta", in: menu), "the menu's entry for tab beta")
        let projectEntry = try unwrap(Self.menuEntry(labelled: "menu-p2", in: menu), "the menu's entry for menu-p2")

        // The real menu, open: a change that leaves its numbered entries
        // where they are keeps it open; one that moves them closes it,
        // since each shows the key of the place it was built at.
        let button = terminal_gtk_menu_button(window.window.menuButton)
        func openMenu() -> UnsafeMutablePointer<GtkWidget>? {
            descendants(of: window.window.menuButton, type: gtk_popover_menu_get_type()).first { gtk_widget_get_mapped($0) != 0 }
        }
        gtk_menu_button_popup(button)
        try await until("the primary menu to open") { openMenu() != nil }
        project.tabs[2].rename(to: "gamma renamed")
        await settle(0.3)
        expect(openMenu() != nil, "a tab renamed keeps the open menu open: its keys still select what they label")
        captureScreen("menu-open-before-a-tab-closes")

        // The first tab's shell exits while the menu is open.
        project.close(project.tabs[0])
        try await until("the first tab to close") { project.tabs.count == 2 }
        try await until("the menu to close") { openMenu() == nil }
        expect(true, "a tab it numbers closing closes the open menu, whose Alt+2 would now select another tab")
        activate(menuEntry: tabEntry)
        try await until("a tab to be selected") { project.selectedTabID == beta.id }
        await settle(0.2)
        expect(project.selectedTabID == beta.id, "a menu entry built for tab beta selects beta after a tab before it closed")

        workspace.close(projects[0])
        try await until("the first project to close") { !workspace.projects.contains { $0 === projects[0] } }
        activate(menuEntry: projectEntry)
        await settle(0.2)
        expect(
            workspace.selectedProject === projects[1],
            "and the entry for project menu-p2 selects it after a project before it closed"
        )
        // An entry for what has gone does nothing.
        let selected = workspace.selectedProjectID
        let goneEntry = try unwrap(Self.menuEntry(labelled: "menu-p1", in: menu), "the entry for menu-p1")
        activate(menuEntry: goneEntry)
        await settle(0.2)
        expect(workspace.selectedProjectID == selected, "and one for a project that has closed does nothing")
        projects.dropFirst().forEach(workspace.close)
        try await until("the menu's projects to close") { !workspace.projects.contains { $0 === projects[2] } }
    }

    private static func menuEntry(labelled label: String, in items: [MenuItem]) -> (action: String, target: String?)? {
        for item in items {
            switch item {
            case let .action(text, action, target) where text == label:
                return (action, target)
            case .action:
                continue
            case .section(let inner, _), .submenu(_, let inner):
                if let found = menuEntry(labelled: label, in: inner) { return found }
            }
        }
        return nil
    }

    /// Runs a menu entry's action as GTK does when it is clicked: with its
    /// target, if it has one.
    private func activate(menuEntry entry: (action: String, target: String?)) {
        let name = entry.action.hasPrefix("app.") ? String(entry.action.dropFirst(4)) : entry.action
        g_action_group_activate_action(
            terminal_g_action_group(UnsafeMutableRawPointer(application)), name, entry.target.map { g_variant_new_string($0) }
        )
    }

    // MARK: - Prompts

    /// `file`, once its editor is up, with an edit not saved.
    private func dirtyFile(_ file: FileTab, in window: AppWindow) async throws -> FileTab {
        try await until("\(file.name)'s editor") { [self] in
            fileSurface(file).map { gtk_widget_get_mapped($0.sourceView) != 0 } ?? false
        }
        let view = try unwrap(fileSurface(file)?.sourceView, "the editor's view")
        let buffer = gtk_text_view_get_buffer(terminal_gtk_text_view(view))
        gtk_text_buffer_insert_at_cursor(buffer, "edited ", -1)
        try await until("\(file.name) to be unsaved") { file.isDirty }
        return file
    }

    /// Every prompt open over `window`.
    private func dialogs(over window: AppWindow) -> [UnsafeMutablePointer<GtkWindow>] {
        var found: [UnsafeMutablePointer<GtkWindow>] = []
        let toplevels = gtk_window_list_toplevels()
        defer { g_list_free(toplevels) }
        var node = toplevels
        while let current = node {
            if let candidate = current.pointee.data.flatMap({ terminal_gtk_window($0) }),
               gtk_window_get_transient_for(candidate) == window.window.window,
               gtk_widget_get_visible(terminal_gtk_widget(candidate)) != 0,
               SettingsWindow.current.map({ terminal_gtk_window($0.window) != candidate }) ?? true {
                found.append(candidate)
            }
            node = current.pointee.next
        }
        return found
    }

    private func untilPrompt(over window: AppWindow, naming file: FileTab) async throws -> UnsafeMutablePointer<GtkWindow> {
        let title = EditorText.saveChangesTitle(file.name)
        try await until("the prompt about \(file.name)") { [self] in
            dialogs(over: window).contains { NestedDisplay.labels(in: $0).contains(title) }
        }
        return try unwrap(
            dialogs(over: window).first { NestedDisplay.labels(in: $0).contains(title) }, "the prompt about \(file.name)"
        )
    }

    /// Answers `dialog`, over `window`, with button `response`, and waits
    /// for it to go — by looking for it, never at it: it is destroyed.
    private func answer(_ dialog: UnsafeMutablePointer<GtkWindow>, over window: AppWindow, _ response: Int32) async throws {
        gtk_dialog_response(terminal_gtk_dialog(dialog), response)
        try await until("the prompt to go") { [self] in !dialogs(over: window).contains(dialog) }
        await settle(0.2)
    }

    /// A command dispatched in the first window — closing a project with
    /// two unsaved files — whose second prompt comes after the second window
    /// became the front one: still over the first, which comes forward.
    private func promptAfterFocusMoved(
        _ shell: AppShell, first: AppWindow, second: AppWindow, project: Project
    ) async throws {
        try await focus(first)
        first.workspace.close(project)
        try await until("the first prompt over the first window") { [self] in dialogs(over: first).count == 1 }
        let opening = try unwrap(dialogs(over: first).first, "the first prompt")
        try await focus(second, x: 890)
        expect(shell.frontWindow === second, "the second window is in front while the first's prompt is open")
        try await answer(opening, over: first, 1)
        try await until("the next prompt") { [self] in !dialogs(over: first).isEmpty || !dialogs(over: second).isEmpty }
        expect(
            dialogs(over: first).count == 1 && dialogs(over: second).isEmpty,
            "the command's next prompt sits over the window it was dispatched in, not the one in front"
        )
        expect(shell.frontWindow === first, "and that window comes forward for it")
        captureScreen("prompt-follows-its-window")
        try await answer(try unwrap(dialogs(over: first).first, "the second prompt"), over: first, 0)
        expect(
            first.workspace.projects.contains { $0 === project } && project.unsavedContents.count == 2,
            "Cancel keeps the project and both edits"
        )
    }

    /// The first window's close asking about its files while focus goes to
    /// the second: the second's own prompts and close go ahead over it, and
    /// closing the first again shows the prompt it waits on.
    private func promptsBlockOnlyTheirWindow(
        _ shell: AppShell, first: AppWindow, second: AppWindow, project: Project, file: FileTab
    ) async throws {
        // A terminal in each window to type into, made before the prompt:
        // a project opened during the close it asks for would be one more
        // to ask about.
        let typedFirst = try await terminalWithTheKeyboard(in: first)
        let typedSecond = try await terminalWithTheKeyboard(in: second, x: 890)
        try await focus(second, x: 890)
        gtk_window_close(first.window.window)
        try await until("the first window's close to ask") { [self] in dialogs(over: first).count == 1 }
        expect(shell.frontWindow === first, "closing a window behind brings it forward before its prompt")
        expect(!first.window.isDestroyed, "and it waits for the answer")
        try await realInputBesideAPrompt(first: first, second: second, terminals: (typedFirst, typedSecond))

        try await focus(second, x: 890)
        project.closeContent(.file(file))
        let tabPrompt = try await untilPrompt(over: second, naming: file)
        expect(
            dialogs(over: first).count == 1 && dialogs(over: second).count == 1,
            "the second window's prompt sits over the second window, while the first's stays over the first"
        )
        captureScreen("prompts-over-each-window")
        try await answer(tabPrompt, over: second, 0)

        try await focus(second, x: 890)
        gtk_window_close(second.window.window)
        let closePrompt = try await untilPrompt(over: second, naming: file)
        expect(true, "the second window's close goes ahead beside the first's prompt")
        try await answer(closePrompt, over: second, 0)
        expect(!second.window.isDestroyed && shell.windows.count == 2, "Cancel keeps the second window")

        try await focus(second, x: 890)
        gtk_window_close(first.window.window)
        await settle(0.3)
        // In front as far as the app goes; whether X gives it the keyboard
        // depends on the time GDK presents with, which a close sent with no
        // event leaves to the last input.
        expect(
            dialogs(over: first).count == 1 && !first.window.isDestroyed && shell.registry.recency.first === first,
            "closing the asking window again brings it and its one prompt forward, rather than doing nothing"
        )
    }

    /// A fresh project's terminal in `window`, at its prompt, holding the
    /// window's keyboard focus — the widget keys would reach.
    private func terminalWithTheKeyboard(in window: AppWindow, x: Int = 0) async throws -> TerminalSession {
        try await focus(window, x: x)
        let session = try unwrap(window.workspace.newProject().sessions.first, "a terminal to type into")
        try await untilPrompt(session, "the terminal's prompt")
        let area = try unwrap(surface(session)?.pane.drawingArea, "the terminal's widget")
        gtk_widget_grab_focus(area)
        try await until("the terminal to hold the window's focus") { gtk_window_get_focus(window.window.window) == area }
        return session
    }

    /// Real input, as a person's — XTest keys and clicks through the
    /// server — with a prompt open over the first window. Before each
    /// window was a GTK window group of its own, the prompt's hold on input
    /// was the whole app's: the second window took no key or click either.
    /// The steps before only moved the X focus and closed things by calls.
    private func realInputBesideAPrompt(
        first: AppWindow, second: AppWindow, terminals: (first: TerminalSession, second: TerminalSession)
    ) async throws {
        let input = try unwrap(input, "the injector")
        // The prompt out of the way of the clicks below, under the windows.
        let prompt = try unwrap(dialogs(over: first).first, "the first window's prompt")
        input.moveWindow(try unwrap(xid(of: prompt), "the prompt's X id"), toX: 200, y: 820)
        await settle(0.2)

        try await focus(second, x: 890)
        let secondArea = try unwrap(surface(terminals.second)?.pane.drawingArea, "the second terminal's widget")
        gtk_widget_grab_focus(secondArea)
        input.type("echo BESIDE-$((6*7))")
        input.tap(Keysym.returnKey)
        try await until("the second window's terminal to answer typed keys") { [self] in
            text(terminals.second).contains("BESIDE-42")
        }
        expect(true, "with a prompt open over the first window, the second window takes typed keys")
        let shown = second.workspace.isLeftSidebarVisible
        try await click(second.window.sidebarToggle)
        try await until("a click on the second window's sidebar button") { second.workspace.isLeftSidebarVisible != shown }
        expect(true, "and clicks")
        try await click(second.window.sidebarToggle)
        try await until("the second window's sidebar back") { second.workspace.isLeftSidebarVisible == shown }

        // The first window, under its prompt: letters only, which no
        // button of the prompt takes as its answer, as Return or Space
        // would.
        // The prompt shows the document it is about, so the window's
        // keyboard may be in that editor rather than the terminal: whatever
        // holds it, keys would land in one of these.
        let firstArea = try unwrap(surface(terminals.first)?.pane.drawingArea, "the first terminal's widget")
        let editors = descendants(of: first.window.widget, type: gtk_text_view_get_type())
        func typedInFirst() -> [String] {
            editors.map { view in
                let buffer = gtk_text_view_get_buffer(terminal_gtk_text_view(UnsafeMutableRawPointer(view)))
                var start = GtkTextIter()
                var end = GtkTextIter()
                gtk_text_buffer_get_bounds(buffer, &start, &end)
                return gtk_text_buffer_get_text(buffer, &start, &end, 0).map { text in
                    defer { g_free(text) }
                    return String(cString: text)
                } ?? ""
            } + [text(terminals.first)]
        }
        let focused = gtk_window_get_focus(first.window.window)
        let focusTakesText = focused == firstArea || focused.map { editors.contains($0) } == true
        let firstShown = first.workspace.isLeftSidebarVisible
        input.focus(try unwrap(xid(of: first.window.window), "the first window's X id"))
        try await until("the first window to have the X focus") { gtk_window_is_active(first.window.window) != 0 }
        input.type("zqzq")
        try await click(first.window.sidebarToggle)
        await settle(0.5)
        captureScreen("input-beside-a-prompt")
        let typed = typedInFirst().contains { $0.contains("zqzq") }
        let clicked = first.workspace.isLeftSidebarVisible != firstShown
        let prompts = dialogs(over: first).count
        expect(
            focusTakesText && !typed && !clicked && prompts == 1,
            "while the first window, under its prompt, takes neither keys nor clicks, and the prompt stays open"
                + " (its keyboard in a text widget \(focusTakesText), typed into \(typed), clicked \(clicked), prompts \(prompts))"
        )
        try await focus(second, x: 890)
    }

    /// Quit while the first window's close is still asking: joined, so no
    /// question is asked twice; the files the close let go take the window
    /// with them, and the quit then asks about the second window's.
    private func quitJoinsTheOpenPrompt(
        _ shell: AppShell, first: AppWindow, second: AppWindow, files: [FileTab], other: FileTab
    ) async throws {
        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        try await focus(second, x: 890)
        activate("quit")
        await settle(0.5)
        expect(
            dialogs(over: first).count == 1 && dialogs(over: second).isEmpty,
            "Quit while a window's close asks waits on that prompt, asking nothing twice"
        )
        // A second `terminal-linux DIR` while the quit asks: held, as while
        // the failed-save question is open, and opened if the quit is
        // cancelled — never a project opened in a window it asked about.
        let handed = "\(root)/work/handed-mid-quit"
        try FileManager.default.createDirectory(atPath: handed, withIntermediateDirectories: true)
        func holdsHanded(_ window: AppWindow) -> Bool { window.workspace.projects.contains { $0.customDirectory == handed } }
        shell.open(handedOver: [handed])
        await settle(0.3)
        expect(
            !holdsHanded(first) && !holdsHanded(second) && dialogs(over: first).count == 1,
            "a directory handed over while the quit asks waits, opening nothing behind the question"
        )
        for _ in files {
            let prompt = try unwrap(dialogs(over: first).first, "the first window's prompt")
            try await answer(prompt, over: first, 1)
            try await until("the next question") { [self] in
                first.window.isDestroyed || !dialogs(over: first).isEmpty
            }
        }
        try await until("the first window to close") { first.window.isDestroyed }
        expect(shell.windows.count == 1 && !quitHappened, "Don't Save closes the first window, as its close asked")
        let prompt = try await untilPrompt(over: second, naming: other)
        expect(true, "then the quit asks about the second window's file")
        try await answer(prompt, over: second, 0)
        await settle(0.3)
        expect(
            !quitHappened && !shell.isQuitting && !second.window.isDestroyed && other.isDirty,
            "and Cancel there keeps the second window and its edit"
        )
        try await until("the held directory to open") { holdsHanded(second) }
        expect(true, "and the cancelled quit opens the directory handed over meanwhile, in the window left")
        if let project = second.workspace.projects.first(where: { $0.customDirectory == handed }) {
            second.workspace.close(project)
        }
        let saved = SessionSnapshotFile.load(from: paths.sessionSnapshotFile)
        expect(saved.count == 1, "the snapshot holds the one window left (\(saved.count))")
        shell.onQuit = nil
    }

    /// A window closed while the snapshot cannot be written: it goes — the
    /// user closed it — the failure is said rather than passed off as
    /// saved, and the next autosave writes the snapshot without it.
    private func aCloseThatCannotBeSavedSaysSo(_ shell: AppShell, remaining: AppWindow) async throws {
        activate("new-window")
        try await until("a window to close") { shell.windows.count == 2 }
        let doomed = shell.windows[1]
        try await until("it to map") { gtk_widget_get_mapped(doomed.window.widget) != 0 }
        shell.store.flushAutosave()
        let snapshot = paths.sessionSnapshotFile
        let aside = snapshot.appendingPathExtension("aside")
        expect(SessionSnapshotFile.load(from: snapshot).count == 2, "the new window is saved")
        // Nothing can be renamed over a directory: every write fails.
        try FileManager.default.moveItem(at: snapshot, to: aside)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: false)
        let toastsBefore = recorder.toasts(in: remaining.window).count
        gtk_window_close(doomed.window.window)
        try await until("the window to close") { doomed.window.isDestroyed && shell.windows.count == 1 }
        let toasts = recorder.toasts(in: remaining.window).dropFirst(toastsBefore)
        expect(
            toasts.contains { $0.hasPrefix(AppText.windowClosedSessionNotSaved(reason: "").trimmingCharacters(in: .whitespaces)) },
            "a close whose save failed says so in the window left (\(Array(toasts)))"
        )
        // The directory goes by `rmdir`, which removes nothing but an empty
        // one; the snapshot comes back as it was, still with both windows.
        expect(rmdir(snapshot.path) == 0, "the obstacle is gone")
        try FileManager.default.moveItem(at: aside, to: snapshot)
        // The retry scheduled at the close may have run into the directory
        // still; any change brings the next.
        remaining.workspace.isLeftSidebarVisible.toggle()
        remaining.workspace.isLeftSidebarVisible.toggle()
        try await until("the next autosave to write the window out", timeout: 5) { [self] in
            SessionSnapshotFile.load(from: paths.sessionSnapshotFile).count == 1
        }
        expect(true, "and the next autosave writes the snapshot without it")
    }
}
