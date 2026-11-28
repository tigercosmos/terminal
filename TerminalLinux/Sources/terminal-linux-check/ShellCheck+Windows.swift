//
//  ShellCheck+Windows.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellEditor
import TerminalApp
import WorkspaceModel

/// More than one window: New Window, a project in each, commands on the
/// window the user is in, an agent in the second window reached by the
/// attention jump from the first, a notification's click finding its window,
/// a quit that asks about an unsaved document in a window behind, both
/// windows back with their projects and sizes after a relaunch, one window
/// closed while the other's terminals keep running, and Close Pane in an
/// empty window that closes it rather than quitting.
extension ShellCheck {
    static let firstWindowSize = (width: 880, height: 680)
    static let secondWindowSize = (width: 900, height: 640)

    func windows() async throws {
        var shell: AppShell
        if let current = self.shell, !current.isQuitting {
            shell = current
        } else {
            shell = try await relaunch()
        }
        let input = try unwrap(input, "the injector")
        try windowStateFormat()
        expect(shell.windows.count == 1, "the check starts with one window")
        let first = try unwrap(shell.windows.first, "the first window")
        for name in ["w1", "w2", "w2-agent"] {
            try FileManager.default.createDirectory(atPath: "\(root)/work/\(name)", withIntermediateDirectories: true)
        }
        let alpha = first.workspace.openDirectories(["\(root)/work/w1"])[0]
        try await focus(first)

        // New Window, from its key.
        expect(isActionEnabled("new-window"), "New Window is enabled")
        input.tap(UInt(Character("n").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL, Keysym.altL])
        try await until("a second window") { shell.windows.count == 2 }
        let second = shell.windows[1]
        expect(shell.frontWindow === second, "the new window is the front one, from the moment it opens")
        expect(
            second.workspace.projects.count == 1 && second.workspace !== first.workspace,
            "with a workspace of its own and one fresh project, as macOS opens"
        )
        try await until("the second window to map") { gtk_widget_get_mapped(second.window.widget) != 0 }
        try await focus(second, x: 820)
        let beta = second.workspace.openDirectories(["\(root)/work/w2"])[0]
        let betaSession = try unwrap(beta.sessions.first, "the second window's terminal")
        try await untilPrompt(betaSession, "the second window's prompt")

        // Commands act on the window the user is in — in whichever of its
        // projects is selected there, which focus coming back may change.
        func tabs(_ window: AppWindow) -> Int { window.workspace.projects.reduce(0) { $0 + $1.tabs.count } }
        let before = (first: tabs(first), second: tabs(second))
        activate("new-session")
        try await until("a tab in the second window") { tabs(second) == before.second + 1 }
        expect(tabs(first) == before.first, "New Session in the second window leaves the first alone")
        try await focus(first)
        expect(shell.frontWindow === first, "the first window is in front again once active")
        activate("new-session")
        try await until("a tab in the first window") { tabs(first) == before.first + 1 }
        expect(tabs(second) == before.second + 1, "and from the first window, the first")

        // Each window its own size.
        for (window, size) in [(first, Self.firstWindowSize), (second, Self.secondWindowSize)] {
            let xid = try unwrap(xid(of: window.window.window), "the window's X id")
            input.resizeWindow(xid, width: size.width, height: size.height)
            try await until("the window to take \(size)") { [self] in defaultSize(of: window.window.window) == size }
        }
        input.moveWindow(try unwrap(xid(of: second.window.window), "the second X id"), toX: 890, y: 0)
        expect(true, "each window takes a size of its own")
        await settle(0.5)
        captureScreen("two-windows")

        try await menuClosedInTheWindowBehind(shell, first: first, second: second)
        try await agentInAnotherWindow(shell, first: first, second: second)
        try await notificationFindsItsWindow(shell, first: first, second: second, session: alpha.sessions[0])

        // An unsaved document in the window behind is asked about at quit.
        let path = "\(root)/work/w2/notes.txt"
        FileManager.default.createFile(atPath: path, contents: Data("one\n".utf8))
        let notes = beta.openFile(path)
        try await until("the file's editor") { [self] in fileSurface(notes).map { gtk_widget_get_mapped($0.sourceView) != 0 } ?? false }
        let editor = try unwrap(fileSurface(notes), "the editor")
        try await focus(second, x: 890)
        editor.focus()
        try await until("the editor's keyboard") { gtk_window_get_focus(second.window.window) == editor.sourceView }
        input.type("x")
        try await until("unsaved") { notes.isDirty }
        try await focus(first)
        var quitHappened = false
        shell.onQuit = { quitHappened = true }
        activate("quit")
        try await until("the prompt over the second window") { NestedDisplay.dialog(over: second.window.window) != nil }
        var dialog = try unwrap(NestedDisplay.dialog(over: second.window.window), "the prompt")
        expect(
            NestedDisplay.labels(in: dialog).contains(EditorText.saveChangesTitle(notes.name)),
            "Quit from the first window asks about the unsaved file in the second, over it"
        )
        expect(shell.frontWindow === second, "with the second window brought to the front")
        captureScreen("unsaved-in-second-window")
        gtk_dialog_response(terminal_gtk_dialog(dialog), 0)
        try await until("the prompt to go") { NestedDisplay.dialog(over: second.window.window) == nil }
        await settle(0.2)
        expect(
            !quitHappened && !shell.isQuitting && shell.windows.count == 2 && notes.isDirty,
            "Cancel keeps both windows, the edits and the terminals"
        )

        // Quit for real: Don't Save.
        let names = shell.windows.map { $0.workspace.projects.map(\.name) }
        let shells = shell.windows.flatMap { $0.workspace.projects.flatMap(\.sessions) }.compactMap { surface($0)?.childPID }
        try await focus(first)
        activate("quit")
        try await until("the prompt again") { NestedDisplay.dialog(over: second.window.window) != nil }
        dialog = try unwrap(NestedDisplay.dialog(over: second.window.window), "the prompt")
        gtk_dialog_response(terminal_gtk_dialog(dialog), 1)
        try await until("the quit") { quitHappened }
        expect(first.window.isDestroyed && second.window.isDestroyed, "Don't Save, and the quit takes both windows down")
        let saved = SessionSnapshotFile.load(from: paths.sessionSnapshotFile)
        expect(saved.count == 2, "the snapshot holds both windows")
        let states = WindowState.loadAll(from: paths)
        expect(
            states.map { ($0.width, $0.height) }.elementsEqual(
                [Self.firstWindowSize, Self.secondWindowSize], by: { $0 == $1 }
            ),
            "and each window's size (\(states.map { "\($0.width)×\($0.height)" }))"
        )
        for pid in shells {
            expect(await ProcessProbe.waitForExit(pid, timeout: 5, waiter: waiter), "quitting ended shell \(pid)")
        }
        self.shell = nil
        // A saved window with nothing to show between the two, with a size
        // of its own: it opens no window at the relaunch, and its size goes
        // with it rather than to the window after it.
        try insertEmptySavedWindow(at: 1, width: 1_111, height: 777)

        // Both come back.
        shell = try await relaunch()
        expect(shell.windows.count == 2, "the relaunch opens both windows")
        expect(
            shell.windows.map { $0.workspace.projects.map(\.name) } == names,
            "each with its own projects (\(shell.windows.map { $0.workspace.projects.map(\.name) }))"
        )
        let sizes = shell.windows.map { defaultSize(of: $0.window.window) }
        expect(
            sizes.elementsEqual([Self.firstWindowSize, Self.secondWindowSize], by: { $0 == $1 }),
            "and its own size (\(sizes))"
        )
        expect(shell.frontWindow === shell.windows[0], "the first window in front")
        try await until("the second window to map") {
            shell.windows.count == 2 && gtk_widget_get_mapped(shell.windows[1].window.widget) != 0
        }
        try await closingOneWindow(shell)
        try await closePaneInAnEmptyWindow(shell)
    }

    /// The smoke's second window, short of everything `windows` goes on to:
    /// New Window from its key opens a window whose terminal answers, the
    /// first window's keep running, and closing it ends only its own shell.
    /// It leaves one window, as it found it.
    func aSecondWindow() async throws {
        let shell: AppShell
        if let current = self.shell, !current.isQuitting {
            shell = current
        } else {
            shell = try await relaunch()
        }
        let input = try unwrap(input, "the injector")
        expect(shell.windows.count == 1, "one window before New Window")
        let first = try unwrap(shell.windows.first, "the first window")
        try await focus(first)
        // Every one of them running first: a relaunch just before this
        // starts the hidden ones a moment later.
        let firstSessions = first.workspace.projects.flatMap(\.sessions)
        for session in firstSessions { try await untilPrompt(session, "the first window's prompts", timeout: 15) }
        let kept = firstSessions.compactMap { surface($0)?.childPID }

        input.tap(UInt(Character("n").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL, Keysym.altL])
        try await until("a second window") { shell.windows.count == 2 }
        let second = shell.windows[1]
        try await until("the second window to map") { gtk_widget_get_mapped(second.window.widget) != 0 }
        try await focus(second, x: 890)
        let session = try unwrap(second.workspace.projects.first?.sessions.first, "the second window's terminal")
        try await untilPrompt(session, "the second window's prompt")
        try await run("echo SECOND-$((6*7))", in: session, expecting: "SECOND-42")
        expect(true, "New Window opens a window whose terminal answers")
        try await sameActionActsOnTheFocusedWindow(first: first, second: second)
        let doomed = try unwrap(surface(session)?.childPID, "the second window's shell")
        captureScreen("smoke-two-windows")

        gtk_window_close(second.window.window)
        try await until("the second window to close") { shell.windows.count == 1 && second.window.isDestroyed }
        expect(!shell.isQuitting && !first.window.isDestroyed, "closing it leaves the app and the first window")
        expect(await ProcessProbe.waitForExit(doomed, timeout: 5, waiter: waiter), "and ends its shell (pid \(doomed))")
        expect(
            kept.count == firstSessions.count && kept.allSatisfy(ProcessProbe.exists),
            "while the first window's shells (\(kept.count) of \(firstSessions.count)) run on"
        )
        try await focus(first)
    }

    /// One app action, dispatched as a key or the menu dispatches it, with
    /// each window focused in turn: it acts on the window with the keyboard
    /// and leaves the other alone. Toggle Left Sidebar, since it changes
    /// nothing a later step reads once both are put back.
    private func sameActionActsOnTheFocusedWindow(first: AppWindow, second: AppWindow) async throws {
        let shown = (first: first.workspace.isLeftSidebarVisible, second: second.workspace.isLeftSidebarVisible)
        try await focus(second, x: 890)
        activate("toggle-left-sidebar")
        try await until("the second window's sidebar to toggle") { second.workspace.isLeftSidebarVisible != shown.second }
        try await focus(first)
        activate("toggle-left-sidebar")
        try await until("the first window's sidebar to toggle") { first.workspace.isLeftSidebarVisible != shown.first }
        expect(
            first.workspace.isLeftSidebarVisible != shown.first && second.workspace.isLeftSidebarVisible != shown.second,
            "the same action, with each window focused in turn, acts on that window and leaves the other alone"
        )
        first.workspace.isLeftSidebarVisible = shown.first
        second.workspace.isLeftSidebarVisible = shown.second
        try await focus(second, x: 890)
    }

    /// The agent steps' stand-in Claude Code in the second window: its hooks
    /// reach the app through that window's pane, and Ctrl+Shift+A from the
    /// first window goes to it, raising its window.
    private func agentInAnotherWindow(_ shell: AppShell, first: AppWindow, second: AppWindow) async throws {
        let monitor = try unwrap(shell.agents?.monitor, "the agent monitor")
        let bin = "\(root)/agentbin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: "\(bin)/claude", contents: Data(Self.fakeAgentScript.utf8), attributes: [.posixPermissions: 0o755]
        )
        let project = second.workspace.openDirectories(["\(root)/work/w2-agent"])[0]
        let agent = try unwrap(project.sessions.first, "the agent's terminal")
        try await untilPrompt(agent, "the agent pane's prompt")
        try await run(
            "\(bin)/claude 0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d \(root)/home", in: agent,
            expecting: "FAKE-AGENT-WORKING", timeout: 10
        )
        try await until("the agent to be working") { monitor.status(for: agent.id)?.phase == .working }
        expect(true, "an agent's hooks reach the app from a pane in the second window")
        try await until("the second window's Agents section") { [self] in
            widgetLabels(in: second.window.sidebar.agentsWidget).contains { $0.hasPrefix("w2-agent › ") }
        }
        expect(
            !widgetLabels(in: first.window.sidebar.agentsWidget).contains { $0.hasPrefix("w2-agent › ") },
            "it is listed in its own window's Agents section, not the first's"
        )
        try await focus(first)
        surface(agent)?.sendText("\n")
        try await until("the agent to be blocked") { monitor.status(for: agent.id)?.phase == .blocked }
        try await until("Next Agent Needing Attention in the first window") { [self] in
            shell.frontWindow === first && isActionEnabled("next-agent-attention")
        }
        input?.tap(UInt(Character("a").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("Ctrl+Shift+A to reach the second window") { second.workspace.focusedSession === agent }
        expect(true, "Ctrl+Shift+A in the first window goes to the blocked agent in the second, and presents it")
        // Whether a presented window takes the keyboard is a window
        // manager's to decide, and with none the X server may refuse a focus
        // change it finds older than its last — said, not failed. The
        // commands follow the keyboard either way.
        await settle(0.5)
        let took = gtk_window_is_active(second.window.window) != 0
        print("[note] the second window \(took ? "took" : "did not take") the keyboard")
        expect(shell.frontWindow === (took ? second : first), "the commands act on the window with the keyboard")
        captureScreen("agent-in-second-window")
        // Its turn ends and it exits; its project goes, so the relaunch has
        // no conversation to resume.
        surface(agent)?.sendText("\n")
        try await until("the agent to finish") { monitor.status(for: agent.id)?.phase != .blocked }
        surface(agent)?.sendText("\n")
        try await untilPrompt(agent, "the shell after the agent")
        second.workspace.close(project)
        try await until("the agent's project to close") { !second.workspace.projects.contains { $0 === project } }
    }

    /// `app.reveal-session`, as a notification's click sends it, with the
    /// second window in front and a session of the first.
    private func notificationFindsItsWindow(
        _ shell: AppShell, first: AppWindow, second: AppWindow, session: TerminalSession
    ) async throws {
        try await focus(second, x: 890)
        let other = first.workspace.newProject()
        try await until("another project in the first window") { first.workspace.selectedProject === other }
        g_action_group_activate_action(
            terminal_g_action_group(UnsafeMutableRawPointer(application)), "reveal-session",
            g_variant_new_string(session.id.uuidString)
        )
        try await until("the first window to select the session") { first.workspace.focusedSession === session }
        // Presented with `gtk_window_present`; whether that takes the
        // keyboard is the window manager's to decide, as above.
        expect(true, "a notification's click selects its session in the window it is in, and presents that window")
        first.workspace.close(other)
        try await until("the extra project to close") { !first.workspace.projects.contains { $0 === other } }
    }

    /// Closing the second window ends its terminals and leaves the first's
    /// running; the snapshot holds the first alone at once.
    private func closingOneWindow(_ shell: AppShell) async throws {
        let first = shell.windows[0]
        let second = shell.windows[1]
        let firstSessions = first.workspace.projects.flatMap(\.sessions)
        let secondSessions = second.workspace.projects.flatMap(\.sessions)
        for session in firstSessions + secondSessions { try await untilPrompt(session, "every restored prompt", timeout: 15) }
        let doomed = secondSessions.compactMap { surface($0)?.childPID }
        let kept = firstSessions.compactMap { surface($0)?.childPID }
        expect(!doomed.isEmpty && !kept.isEmpty, "both windows' terminals run (\(kept.count) and \(doomed.count))")
        gtk_window_close(second.window.window)
        try await until("the second window to close") { shell.windows.count == 1 && second.window.isDestroyed }
        expect(!shell.isQuitting && !first.window.isDestroyed, "closing one window leaves the app and the other")
        for pid in doomed {
            expect(await ProcessProbe.waitForExit(pid, timeout: 5, waiter: waiter), "its shell \(pid) ended")
        }
        expect(kept.allSatisfy(ProcessProbe.exists), "the first window's shells still run")
        try await focus(first)
        try await run("echo STILL-$((40+2))", in: firstSessions.last, expecting: "STILL-42")
        expect(true, "and answer")
        let saved = SessionSnapshotFile.load(from: paths.sessionSnapshotFile)
        expect(saved.count == 1, "the snapshot no longer holds the closed window (\(saved.count))")
    }

    /// New Window, its one project closed, then Ctrl+Shift+W: the window
    /// closes and the app runs on.
    private func closePaneInAnEmptyWindow(_ shell: AppShell) async throws {
        let first = try unwrap(shell.windows.first, "the first window")
        activate("new-window")
        try await until("a new window") { shell.windows.count == 2 }
        let empty = shell.windows[1]
        try await until("it to map") { gtk_widget_get_mapped(empty.window.widget) != 0 }
        try await focus(empty, x: 890)
        empty.workspace.projects.forEach(empty.workspace.close)
        try await until("no project in it") { empty.workspace.projects.isEmpty }
        shell.actions.refresh()
        expect(isActionEnabled("close-pane"), "Close Pane is enabled in a window with no project")
        input?.tap(UInt(Character("w").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("the empty window to close") { empty.window.isDestroyed }
        expect(
            !shell.isQuitting && shell.windows.count == 1 && !first.window.isDestroyed,
            "with another window open, Ctrl+Shift+W there closes that window rather than quitting"
        )
    }

    /// Puts a window with no project into the saved session at `index`,
    /// and a size for it at the same place in the saved geometry.
    private func insertEmptySavedWindow(at index: Int, width: Int, height: Int) throws {
        func insert(_ entry: [String: Any], into file: URL) throws {
            var object = try unwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any], "\(file.lastPathComponent)"
            )
            var windows = try unwrap(object["windows"] as? [Any], "the windows in \(file.lastPathComponent)")
            windows.insert(entry, at: index)
            object["windows"] = windows
            try JSONSerialization.data(withJSONObject: object).write(to: file)
        }
        try insert(["projects": [Any]()], into: paths.sessionSnapshotFile)
        try insert(["width": width, "height": height], into: WindowState.file(in: paths))
    }

    /// The window-state file with several windows, and the one-window file
    /// before it.
    private func windowStateFormat() throws {
        let file = WindowState.file(in: paths)
        let original = try? Data(contentsOf: file)
        try Data(#"{"width": 1000, "height": 700}"#.utf8).write(to: file)
        expect(WindowState.loadAll(from: paths).map(\.width) == [1000], "a one-window state file is the first window's")
        try Data(#"{"windows": [{"width": 1000, "height": 700}, 5, {"width": 800, "sidebarWidth": 300}]}"#.utf8)
            .write(to: file)
        let states = WindowState.loadAll(from: paths)
        expect(
            states.map(\.width) == [1000, WindowState.defaultSize.width, 800] && states[2].sidebarWidth == 300,
            "each window's state is read, a damaged one as the defaults"
        )
        var one = WindowState()
        one.width = 1200
        var two = WindowState()
        two.height = 900
        WindowState.saveAll([one, two], to: paths)
        expect(WindowState.loadAll(from: paths) == [one, two], "and written back in window order")
        // Nothing can be renamed over a directory: the write fails, and says
        // so, so the shell tries again at the next save (`WindowStateWriter`).
        let aside = file.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: file, to: aside)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        expect(!WindowState.saveAll([one], to: paths), "a window-state write that fails says so")
        // `rmdir` removes nothing but an empty directory.
        expect(rmdir(file.path) == 0, "the obstacle is gone")
        try FileManager.default.moveItem(at: aside, to: file)
        if let original { try original.write(to: file) }
    }

    /// No window manager: `window` is put at `x` and given the keyboard.
    func focus(_ window: AppWindow, x: Int = 0) async throws {
        guard let input, let xid = xid(of: window.window.window) else { throw CheckFailure("no X11 window") }
        input.moveWindow(xid, toX: x, y: 0)
        input.focus(xid)
        try await until("the window to become active") { gtk_window_is_active(window.window.window) != 0 }
        try await until("the window to be the front one") { [self] in shell?.frontWindow === window }
    }

    /// The whole screen, both windows on it, as `<name>.png`.
    func captureScreen(_ name: String) {
        guard let directory = options.shotsDirectory, let screen else { return }
        let path = "\(directory)/\(name).png"
        let written = screen.capture(x: 0, y: 0, width: 1800, height: 1200, to: path)
        print(written ? "[shot] \(path)" : "[shot] could not write \(path)")
    }
}
