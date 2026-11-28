//
//  ShellCheck+CloseFocus.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import ShellDiff
import ShellEditor
import ShellLayout
import TerminalCore
import WorkspaceModel

extension ShellCheck {
    // MARK: - Closing what has the keyboard

    /// Ctrl+Shift+W on a pane that has the keyboard — an editor, a diff, a
    /// comparison, a terminal — and a word typed straight after it, as a
    /// person types on: the word reaches the terminal that is selected
    /// after the close, the tab's neighbour or the split's sibling, with no
    /// click between. The panes follow the model on a later turn than the
    /// keys queued behind the close, which once went to the closed pane's
    /// widget, still the window's focus — a closed editor took the text.
    ///
    /// In a project of its own, so which tab is selected after a close is
    /// known; the project goes at the end.
    func closingFocusedContentMovesTheKeyboard() async throws {
        let input = try unwrap(input, "the injector")
        let home = try unwrap(workspace.selectedProject, "the first project")
        let directory = "\(root)/work/close-focus"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: directory)
        for (key, value) in [("user.name", "Check"), ("user.email", "check@example.invalid"), ("commit.gpgsign", "false")] {
            try git(["config", key, value], in: directory)
        }
        let notes = "\(directory)/notes.txt"
        try Data("first\n".utf8).write(to: URL(fileURLWithPath: notes))
        try git(["add", "-A"], in: directory)
        try git(["commit", "-q", "-m", "initial"], in: directory)
        let initial = try git(["rev-parse", "HEAD"], in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        try Data("first\nsecond\n".utf8).write(to: URL(fileURLWithPath: notes))

        let project = workspace.newProject(directory: directory)
        defer {
            workspace.close(project)
            workspace.select(projectID: home.id)
        }
        let terminalTab = try unwrap(project.selectedTab, "the project's terminal tab")
        let session = try unwrap(project.selectedSession, "its terminal")
        try await placeAndFocusWindow()
        try await untilGTKFocus(on: terminalTab)
        try await untilPrompt(session)

        // An editor tab of its own: its neighbour, the terminal's tab, is
        // selected after it.
        let (editorTab, _) = try await focusedEditor(project.openFile(notes), in: project)
        try await closeAndType(in: project, "a focused editor tab") { !project.tabs.contains { $0 === editorTab } }

        // An editor, a diff, a comparison and another terminal, each beside
        // the terminal: the terminal is focused after it.
        let terminalPaneID = terminalTab.focusedPaneID
        _ = try await focusedEditor(project.openFileToSide(notes), in: project)
        expect(terminalTab.allPanes.count == 2, "the editor opens beside the terminal")
        try await closeAndType(in: project, "a focused editor beside a terminal") { terminalTab.allPanes.count == 1 }

        let repository = GitDirectory(directory)
        for (name, open) in [
            ("diff", { project.openDiff(repository: repository, path: "notes.txt", staged: false, untracked: false) }),
            ("comparison", {
                project.openCompare(repository: repository, path: "notes.txt", targetOID: initial, targetName: "initial")
            }),
        ] as [(String, () -> CompareTab)] {
            let compare = open()
            let tab = try unwrap(project.selectedTab, "the \(name)'s tab")
            let diffSurface = try unwrap(compare.surface as? DiffSurface, "the \(name)'s surface")
            try await until("the \(name)'s columns") { compare.hasLoaded && diffSurface.layout != nil }
            expect(
                project.moveTab(tab.id, into: terminalTab.id, toward: .right, beside: terminalPaneID),
                "the \(name) moves beside the terminal"
            )
            // On screen, not only in the model: the strip shows the merged
            // tab's page until it has gone.
            let terminalArea = try unwrap(surface(session), "the terminal's surface").pane.drawingArea
            try await until("the \(name) to be shown beside the terminal") {
                project.selectedTabID == terminalTab.id && terminalTab.allPanes.count == 2
                    && gtk_widget_get_mapped(terminalArea) != 0
            }
            diffSurface.focus()
            try await until("the \(name) to take the keyboard") { diffSurface.hasFocus }
            try await closeAndType(in: project, "a focused \(name) beside a terminal") { terminalTab.allPanes.count == 1 }
        }

        project.split(toward: .right)
        try await until("a second terminal beside the first") { terminalTab.allPanes.count == 2 }
        try await untilPrompt(project.selectedSession, "the second terminal's prompt")
        try await untilGTKFocus(on: terminalTab)
        try await closeAndType(in: project, "a focused terminal beside another") { terminalTab.allPanes.count == 1 }

        // The keyboard on the pane's own header — Split Right, as Tab
        // reaches it — rather than in its terminal: the pane still has it.
        project.split(toward: .right)
        try await until("a second terminal again") { terminalTab.allPanes.count == 2 }
        try await untilPrompt(project.selectedSession, "its prompt")
        try await untilGTKFocus(on: terminalTab)
        let headed = try unwrap(surface(project.selectedSession), "the second terminal's surface")
        let tile = try unwrap(PaneLayoutView.tile(holding: headed.widget), "its tile")
        let button = try unwrap(
            descendants(of: tile, type: gtk_button_get_type()).first {
                gtk_widget_get_mapped($0) != 0 && gtk_widget_is_ancestor($0, headed.widget) == 0
            },
            "a button in its header"
        )
        expect(gtk_widget_grab_focus(button) != 0, "Tab's stop on the pane's header button takes the keyboard")
        try await until("the header button to have the keyboard") { gtk_widget_has_focus(button) != 0 }
        try await closeAndType(in: project, "a pane whose header button has the keyboard") {
            terminalTab.allPanes.count == 1
        }
        await settle(0.3)
        expect(terminalTab.allPanes.count == 1, "and nothing typed after it split the closed pane's header")

        // The project's last tab: an editor, alone once the terminal's tab
        // has gone. Nothing is selected after it: the window keeps no focus,
        // so what is typed reaches no closed view, and Ctrl+Shift+T opens a
        // terminal that takes keys.
        let (lastTab, lastEditor) = try await focusedEditor(project.openFile(notes), in: project)
        project.close(terminalTab)
        try await until("the terminal's tab to close") { project.tabs.count == 1 }
        project.select(tabID: lastTab.id)
        lastEditor.focus()
        try await until("the last editor to take the keyboard") { gtk_widget_has_focus(lastEditor.sourceView) != 0 }
        let text = lastEditor.buffer.text
        let marker = Self.closeFocusMarker()
        pressCloseShortcut(input)
        input.type(marker)
        try await until("the project's last tab to close") { project.tabs.isEmpty }
        await settle(0.3)
        expect(
            lastEditor.buffer.text == text,
            "what is typed straight after closing a project's last tab does not reach the closed editor "
                + "(\(lastEditor.buffer.text.debugDescription))"
        )
        input.tap(UInt(Character("t").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("Ctrl+Shift+T to open a terminal in the emptied project") { project.tabs.count == 1 }
        try await untilPrompt(project.selectedSession, "the new terminal's prompt")
        try await typeAndExpect(in: project, "Ctrl+Shift+T after the project's last tab closed")
    }

    /// Waits for `file`'s editor to show its text and take the keyboard.
    private func focusedEditor(_ file: FileTab?, in project: Project) async throws -> (PaneTab, FileSurface) {
        let editor = try unwrap(fileSurface(file), "the editor")
        try await until("the editor's text") { editor.page == .text && !editor.buffer.text.isEmpty }
        let tab = try unwrap(project.selectedTab, "the editor's tab")
        editor.focus()
        try await until("the editor to take the keyboard") { gtk_widget_has_focus(editor.sourceView) != 0 }
        return (tab, editor)
    }

    private func pressCloseShortcut(_ input: NestedInput) {
        input.tap(UInt(Character("w").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
    }

    private static func closeFocusMarker() -> String {
        "closefocus" + UUID().uuidString.prefix(8).lowercased()
    }

    /// Ctrl+Shift+W, a word typed straight after it, and the word on the
    /// screen of the terminal selected once `closed` holds; then erased.
    private func closeAndType(in project: Project, _ what: String, closed: @escaping () -> Bool) async throws {
        let input = try unwrap(input, "the injector")
        let marker = Self.closeFocusMarker()
        pressCloseShortcut(input)
        input.type(marker)
        try await until("\(what) to close") { closed() }
        try await expectTyped(marker, in: project, "closing \(what) with Ctrl+Shift+W, then typing at once")
    }

    /// A word typed now, with no click first, reaches the selected terminal.
    private func typeAndExpect(in project: Project, _ what: String) async throws {
        let input = try unwrap(input, "the injector")
        let marker = Self.closeFocusMarker()
        input.type(marker)
        try await expectTyped(marker, in: project, what)
    }

    private func expectTyped(_ marker: String, in project: Project, _ what: String) async throws {
        let input = try unwrap(input, "the injector")
        let session = try unwrap(project.selectedSession, "a terminal selected after \(what)")
        do {
            try await until("'\(marker)' to reach the terminal") { [self] in text(session).contains(marker) }
            expect(true, "\(what): the keys reach the terminal selected after it")
        } catch {
            let focus = gtk_window_get_focus(window.window)
            let name = focus.map { String(cString: terminal_object_type_name(UnsafeMutableRawPointer($0))) } ?? "nothing"
            fail("\(what): the keys never reached the terminal selected after it (the window's focus is on \(name))")
        }
        input.tap(UInt(Character("u").asciiValue!), holding: [Keysym.controlL])
        try await until("the line to clear") { [self] in !text(session).contains(marker) }
    }
}
