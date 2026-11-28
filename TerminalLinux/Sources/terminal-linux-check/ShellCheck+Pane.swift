//
//  ShellCheck+Pane.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import TerminalPane

extension ShellCheck {
    /// The three additions the shell needed from `TerminalPane`, on a pane of
    /// the check's own, outside the app's windows:
    /// - `startShell(grid:)` runs the shell with no allocation and no GL, and
    ///   the first allocation then sizes the grid to the widget;
    /// - `setCursorStyle(shape:blinking:)` reaches a pane whose shell has not
    ///   started, and a running one;
    /// - the window watch follows the pane: taken out of a window and kept,
    ///   it survives that window's destruction; in a window that is
    ///   destroyed, it closes and tells its delegate.
    func paneAdditions() async throws {
        let delegate = PaneCloseRecorder()
        let pane = TerminalPane(
            launch: TerminalPaneLaunch(command: ["/bin/bash", "--noprofile", "--norc"], environment: ["PS1": "$ "])
        )
        pane.delegate = delegate
        defer { pane.close() }

        pane.setCursorStyle(shape: 2, blinking: false)
        pane.startShell()
        let session = try unwrap(pane.session, "a session after startShell")
        expect(pane.geometry == nil, "startShell runs the shell with no allocation")
        let grid = session.withSnapshot { ($0.columns, $0.rows) }
        expect(grid.map { $0.0 == 80 && $0.1 == 24 } ?? false, "at 80×24 (\(String(describing: grid)))")
        expect(
            session.withSnapshot { ($0.cursor_shape, $0.cursor_blinking) }.map { $0.0 == 2 && !$0.1 } ?? false,
            "with the cursor style set before it started"
        )
        try await until("the unshown shell's prompt", timeout: 10) {
            session.visibleLines().contains { $0.hasPrefix("$") }
        }
        expect(true, "and the shell runs")
        pane.startShell()
        expect(pane.session === session, "a second startShell is a no-op")
        pane.setCursorStyle(shape: 1, blinking: true)
        expect(
            session.withSnapshot { ($0.cursor_shape, $0.cursor_blinking) }.map { $0.0 == 1 && $0.1 } ?? false,
            "setCursorStyle reaches the running shell"
        )

        let first = gtk_window_new()!
        gtk_window_set_default_size(terminal_gtk_window(first), 500, 300)
        gtk_window_set_child(terminal_gtk_window(first), pane.widget)
        gtk_window_present(terminal_gtk_window(first))
        try await until("the first allocation") { pane.geometry != nil }
        let geometry = try unwrap(pane.geometry, "the geometry")
        try await until("the grid to follow the widget") {
            session.withSnapshot { $0.columns == geometry.columns && $0.rows == geometry.rows } ?? false
        }
        expect(true, "the first allocation resizes the grid to the widget (\(geometry.columns)×\(geometry.rows))")

        // Out of the first window and kept: that window going must not end it.
        gtk_window_set_child(terminal_gtk_window(first), nil)
        await settle(0.1)
        gtk_window_destroy(terminal_gtk_window(first))
        await settle(0.1)
        expect(
            !pane.isClosed && !session.isClosed && delegate.closes.isEmpty,
            "a pane taken out of its window survives that window's destruction"
        )

        let second = gtk_window_new()!
        gtk_window_set_child(terminal_gtk_window(second), pane.widget)
        gtk_window_present(terminal_gtk_window(second))
        try await until("the pane in the second window") {
            gtk_widget_get_root(pane.drawingArea).map { UnsafeMutableRawPointer($0) } == UnsafeMutableRawPointer(second)
        }
        let pid = try unwrap(session.childPID, "the shell's pid")
        gtk_window_destroy(terminal_gtk_window(second))
        try await until("the pane to close with its window") { pane.isClosed }
        expect(delegate.closes == [true], "and the delegate hears it, with the process still alive (\(delegate.closes))")
        expect(await ProcessProbe.waitForExit(pid, timeout: 5, waiter: waiter), "and its shell is gone (pid \(pid))")
    }
}

final class PaneCloseRecorder: TerminalPaneDelegate {
    var closes: [Bool] = []

    func terminalPaneDidClose(_ pane: TerminalPane, processAlive: Bool) {
        closes.append(processAlive)
    }
}
