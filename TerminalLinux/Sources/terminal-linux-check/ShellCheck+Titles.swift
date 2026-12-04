//
//  ShellCheck+Titles.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import WorkspaceModel

extension ShellCheck {
    /// A program's title (OSC 2) and notification (OSC 9), printed by a real
    /// shell in a project of the step's own, closed at the end: the model
    /// keeps what the program sent, and the tab strip, the sidebar, a pane's
    /// header, the window title and the notification show it as every label
    /// shows a title (`ShownTitle`) — a right-to-left override as a visible
    /// U+FFFD, markup as the characters it is made of, and a title of
    /// thousands of characters cut to a line.
    func programTitles() async throws {
        let home = try unwrap(workspace.selectedProject, "the selected project")
        let projects = workspace.projects.count
        activate("new-project")
        try await until("a project for the title steps") { [self] in workspace.projects.count == projects + 1 }
        let project = try unwrap(workspace.selectedProject, "the new project")
        defer {
            workspace.close(project)
            workspace.select(projectID: home.id)
        }
        let session = try unwrap(project.selectedSession, "its terminal")
        let tab = try unwrap(project.selectedTab, "its tab")
        try await untilPrompt(session, "its first prompt")

        // U+202E is \342\200\256 in UTF-8, as printf spells it.
        let raw = "ab\u{202E}cd <i>&amp;</i>"
        let shown = "ab\u{FFFD}cd <i>&amp;</i>"
        surface(session)?.sendText("printf '\\033]2;ab\\342\\200\\256cd <i>&amp;</i>\\007'\n")
        try await until("the program's title") { session.title == raw }
        expect(tab.displayTitle == raw && project.name == raw, "the model keeps the title the program sent")
        try await until("the strip to show it") { [self] in stripTitle(of: tab, in: project) == shown }
        expect(
            mappedLabels(in: window.tabs.tabBar).contains(shown),
            "the strip draws the override as U+FFFD and the markup as text (\(mappedLabels(in: window.tabs.tabBar)))"
        )
        try await until("the sidebar to show it") { [self] in mappedLabels(in: window.sidebar.widget).contains(shown) }
        expect(
            !mappedLabels(in: window.sidebar.widget).contains { $0.unicodeScalars.contains("\u{202E}") },
            "the project's row shows it the same way, and nothing in the sidebar draws the override"
        )
        try await until("the window title to follow") { [self] in window.title == shown }
        expect(true, "the window title shows it the same way")
        try await shoot("program-title")

        // A pane's header, which shows once the tab is split.
        project.split(toward: .right)
        let neighbour = try unwrap(project.selectedSession, "the split's terminal")
        try await untilPrompt(neighbour, "the split's prompt")
        try await until("the first pane's header") { [self] in mappedLabels(in: window.tabs.widget).contains(shown) }
        expect(true, "a split pane's header shows the title the same way")

        // A notification, OSC 9 with the override in its text.
        let before = recorder.notifications.count
        surface(session)?.sendText("printf '\\033]9;built\\342\\200\\256 ok\\007'\n")
        try await until("the notification") { [self] in recorder.notifications.count > before }
        expect(
            recorder.notifications.last?.body == "built\u{FFFD} ok" && recorder.notifications.last?.sessionID == session.id,
            "a program's notification shows the override as U+FFFD (\(recorder.notifications.last?.body ?? ""))"
        )

        // Five thousand characters: cut to a line everywhere it shows.
        surface(session)?.sendText("printf '\\033]2;'; printf 'x%.0s' $(seq 5000); printf '\\007'\n")
        try await until("the long title") { session.title.count == 5000 }
        let cut = String(repeating: "x", count: ShownTitle.maximumScalars - 1) + "…"
        // Its pane focused, so the tab, the project and the window follow
        // it rather than the neighbour's.
        tab.focus(paneID: tab.allPanes[0].id)
        try await until("the window title to cut it") { [self] in window.title == cut }
        expect(true, "a title of 5000 characters is shown as 199 and an ellipsis in the window title")
        try await until("the sidebar and the header to cut it") { [self] in
            mappedLabels(in: window.sidebar.widget).contains(cut) && mappedLabels(in: window.tabs.widget).contains(cut)
        }
        expect(true, "and in the sidebar's row and the pane's header")
        // The strip's tab ellipsizes it, at macOS's width cap.
        let stripWidth = window.tabs.stripTab(tab.id).map { gtk_widget_get_width($0.widget) } ?? 0
        expect(
            stripTitle(of: tab, in: project) == cut && stripWidth > 0 && stripWidth < 320,
            "and in the strip, its tab no wider than the cap (\(stripWidth) pixels)"
        )
        try await shoot("program-title-long")
    }

    /// The text of every mapped label under `root`.
    private func mappedLabels(in root: UnsafeMutablePointer<GtkWidget>) -> [String] {
        descendants(of: root, type: gtk_label_get_type()).filter { gtk_widget_get_mapped($0) != 0 }.map(Self.labelText)
    }
}
