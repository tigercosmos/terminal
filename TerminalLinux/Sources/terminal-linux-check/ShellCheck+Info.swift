//
//  ShellCheck+Info.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import CheckSupport
import Foundation
import PanelInfo
import ShellPanels
import WorkspaceModel

extension ShellCheck {
    var infoPanel: InfoPanel? { window.panelHost.panel(for: .info) as? InfoPanel }

    /// The Info panel over a terminal of its own: a `sleep` and a listener on
    /// a throwaway loopback port, both started in the pane, both listed; Copy
    /// PID from the row's menu puts the PID on the check's own clipboard (the
    /// nested server's); the row's Terminate ends the `sleep` and its row
    /// goes; the port opens through the app's URL opening and its Kill
    /// Process ends the listener.
    func infoPanelSteps() async throws {
        let home = try unwrap(workspace.selectedProject, "the first project")
        let (panel, visible, width) = (workspace.rightPanel, workspace.isRightPanelVisible, window.panelHost.width)
        let project = workspace.newProject()
        var started: [StartedProcess] = []
        defer {
            // Only the one process each PID named when it started: never 0
            // or a negative number, which would signal a group or every
            // process, nor a process that took a PID over since.
            for process in started { process.send(SIGKILL) }
            workspace.close(project)
            workspace.select(projectID: home.id)
            (workspace.rightPanel, workspace.isRightPanelVisible, window.panelHost.width) = (panel, visible, width)
        }
        let tab = try unwrap(project.selectedTab, "the Info project's tab")
        let session = try unwrap(project.selectedSession, "its terminal")
        try await untilGTKFocus(on: tab)
        try await untilPrompt(session)
        try await placeAndFocusWindow()

        workspace.isRightPanelVisible = false
        try await until("the toggle to be enabled") { [self] in isActionEnabled("toggle-info") }
        activate("toggle-info")
        try await until("the Info panel") { [self] in workspace.isRightPanelVisible && workspace.rightPanel == .info }
        let info = try unwrap(infoPanel, "the Info panel")
        try await until("the Info tab in the switcher") { [self] in label("Info", in: window.panelHost.widget) != nil }
        expect(true, "Toggle Info Panel shows the Info panel, its tab in the switcher")
        try await until("the shell's name and pid") { [self] in
            label("pid \(session.shellPID ?? -1)", in: info.widget) != nil
        }
        expect(label("No running processes", in: info.widget) != nil, "an idle shell has no processes")

        // The shell's own children, in the background so the prompt stays.
        let served = "\(root)/tmp/served"
        try FileManager.default.createDirectory(atPath: served, withIntermediateDirectories: true)
        // The echo's own line, not the command line that names it.
        surface(session)?.sendText("sleep 600 & echo SLEEP-$!\n")
        try await until("the sleep's pid") { [self] in number(after: "SLEEP-", in: session) != nil }
        let sleep = try unwrap(number(after: "SLEEP-", in: session).flatMap { $0 > 1 ? $0 : nil }, "the sleep's pid")
        started.append(StartedProcess(pid: sleep))
        surface(session)?.sendText("/usr/bin/python3 -m http.server 0 --bind 127.0.0.1 --directory \(served) & echo SERVER-$!\n")
        try await until("the listener's pid") { [self] in number(after: "SERVER-", in: session) != nil }
        let server = try unwrap(number(after: "SERVER-", in: session).flatMap { $0 > 1 ? $0 : nil }, "the listener's pid")
        started.append(StartedProcess(pid: server))
        try await until("the listener's port", timeout: 10) { [self] in servedPort(in: session) != nil }
        let port = try unwrap(servedPort(in: session), "the port")

        try await until("the sleep and the listener in the panel", timeout: 8) { [self] in
            label("\(sleep)", in: info.widget) != nil && label("\(port)", in: info.widget) != nil
        }
        expect(label("sleep", in: info.widget) != nil, "the sleep is listed under the shell, with its pid (\(sleep))")
        expect(label("\(port)", in: info.widget) != nil, "the listener's port is listed (\(port))")
        try await shoot("info-panel")

        // Copy PID, from the row's own menu.
        try await placeAndFocusWindow()
        let sleepName = try unwrap(label("sleep", in: info.widget), "the sleep's row")
        try await secondaryClick(sleepName)
        try await until("the row's menu") { [self] in label("Copy PID", in: info.widget) != nil }
        try await click(try unwrap(label("Copy PID", in: info.widget), "Copy PID"))
        try await until("the PID on the clipboard") {
            NestedDisplay.ownedText(gtk_widget_get_clipboard(info.widget)) == "\(sleep)"
        }
        expect(true, "Copy PID puts the PID on the check's own clipboard")

        // Terminate, from the row's button, which takes the figures' place
        // under the pointer.
        let input = try unwrap(input, "the injector")
        let over = try unwrap(rootCenter(of: sleepName), "a point on the sleep's row")
        input.move(toRootX: over.x, y: over.y)
        try await until("the row's Terminate button") { [self] in
            rowButton(beside: sleepName).map { gtk_widget_get_mapped($0) != 0 } ?? false
        }
        let terminate = try unwrap(rowButton(beside: sleepName), "the row's Terminate button")
        try await click(terminate)
        expect(await ProcessProbe.waitForExit(sleep, timeout: 5, waiter: waiter), "Terminate ends the sleep (pid \(sleep))")
        try await until("the sleep's row to go") { [self] in label("\(sleep)", in: info.widget) == nil }
        expect(ProcessProbe.exists(server), "and nothing else: the listener still runs")

        // The port: Open goes through the app's URL opening, Kill ends it.
        let opened = recorder.openedURLs.count
        try await click(try unwrap(label("\(port)", in: info.widget), "the port's row"))
        try await until("the port to open") { [self] in recorder.openedURLs.count > opened }
        expect(recorder.openedURLs.last == URL(string: "http://localhost:\(port)/"), "a click on the port opens http://localhost:\(port)/")
        try await secondaryClick(try unwrap(label("\(port)", in: info.widget), "the port's row"))
        let killItem = try unwrap(
            descendants(of: info.widget, type: gtk_label_get_type()).first {
                Self.labelText($0).hasPrefix("Kill Process (") && gtk_widget_get_mapped($0) != 0
            },
            "Kill Process in the port's menu"
        )
        try await click(killItem)
        expect(await ProcessProbe.waitForExit(server, timeout: 5, waiter: waiter), "Kill Process ends the listener (pid \(server))")
        try await until("the port's row to go") { [self] in label("No listening ports", in: info.widget) != nil }
        expect(true, "and its row goes")
        expect(ProcessProbe.exists(session.shellPID ?? -1), "the shell itself is never signalled")
    }

    /// The port `python3 -m http.server 0` reports it bound. Anywhere on a
    /// line: the background job may print after the next prompt.
    func servedPort(in session: TerminalSession) -> Int? {
        let marker = "Serving HTTP on 127.0.0.1 port "
        for line in text(session).split(separator: "\n") {
            guard let range = line.range(of: marker) else { continue }
            if let port = Int(line[range.upperBound...].prefix { $0.isNumber }), port > 0 { return port }
        }
        return nil
    }

    /// A real secondary click on `widget`'s centre.
    func secondaryClick(_ widget: UnsafeMutablePointer<GtkWidget>) async throws {
        let input = try unwrap(input, "the injector")
        let point = try unwrap(rootCenter(of: widget), "a point for the widget")
        input.move(toRootX: point.x, y: point.y)
        await settle(0.08)
        input.button(3, down: true)
        input.button(3, down: false)
        await settle(0.25)
    }

    /// The flat button in the same row as `label`.
    func rowButton(beside label: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget>? {
        guard let row = gtk_widget_get_parent(label) else { return nil }
        return descendants(of: row, type: gtk_button_get_type()).first
    }
}
