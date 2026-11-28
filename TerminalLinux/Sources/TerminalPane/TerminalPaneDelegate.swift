//
//  TerminalPaneDelegate.swift
//  TerminalLinux
//

import Foundation

/// What a pane reports to whoever owns it: the Linux counterpart of the
/// macOS `TerminalBackendEvents`, minus find (no find UI yet) and link
/// targets (pointer work), plus the progress reports the macOS view draws
/// itself. Every method has a default that does nothing, so an owner
/// implements only what it shows.
///
/// Called on the main actor, never from inside GTK's snapshot of the pane, so
/// an implementation may change widgets — including destroying the pane's
/// window from `terminalPaneDidClose`.
public protocol TerminalPaneDelegate: AnyObject {
    /// OSC 0/2. Never empty: a program resetting its title reports nothing.
    func terminalPane(_ pane: TerminalPane, didChangeTitle title: String)
    /// OSC 7, or — until the shell sends one — the foreground process's
    /// directory, polled while the pane has focus.
    func terminalPane(_ pane: TerminalPane, didChangeWorkingDirectory directory: TerminalWorkingDirectory)
    /// The cell size in points, after a font or scale change.
    func terminalPane(_ pane: TerminalPane, didChangeCellSize size: CGSize)
    func terminalPaneDidRingBell(_ pane: TerminalPane)
    /// OSC 133 prompt and command marks.
    func terminalPane(_ pane: TerminalPane, didReportShellIntegration event: TerminalPaneShellEvent)
    /// The pane is done. `processAlive` is false when the shell exited and
    /// the bridge has reaped it; true when the pane ended a live shell
    /// because its window was destroyed (hung up, killed 120 ms later if it
    /// ignored that). Reported once.
    func terminalPaneDidClose(_ pane: TerminalPane, processAlive: Bool)
    /// OSC 9 / OSC 777 notifications. The title is empty for the forms that
    /// carry only a body, as on macOS.
    func terminalPane(_ pane: TerminalPane, didRequestDesktopNotification title: String, body: String)
    /// OSC 9;4. `percent` is nil when the program omitted it.
    func terminalPane(_ pane: TerminalPane, didReportProgress state: TerminalPaneProgressState, percent: Int?)
    /// The viewport moved within the scrollback, or the scrollback grew.
    func terminalPane(_ pane: TerminalPane, didScroll position: TerminalPaneScrollPosition)
    /// The shell could not be started at all. The pane stays empty.
    func terminalPane(_ pane: TerminalPane, didFailToStart error: Error)
}

public extension TerminalPaneDelegate {
    func terminalPane(_ pane: TerminalPane, didChangeTitle title: String) {}
    func terminalPane(_ pane: TerminalPane, didChangeWorkingDirectory directory: TerminalWorkingDirectory) {}
    func terminalPane(_ pane: TerminalPane, didChangeCellSize size: CGSize) {}
    func terminalPaneDidRingBell(_ pane: TerminalPane) {}
    func terminalPane(_ pane: TerminalPane, didReportShellIntegration event: TerminalPaneShellEvent) {}
    func terminalPaneDidClose(_ pane: TerminalPane, processAlive: Bool) {}
    func terminalPane(_ pane: TerminalPane, didRequestDesktopNotification title: String, body: String) {}
    func terminalPane(_ pane: TerminalPane, didReportProgress state: TerminalPaneProgressState, percent: Int?) {}
    func terminalPane(_ pane: TerminalPane, didScroll position: TerminalPaneScrollPosition) {}
    func terminalPane(_ pane: TerminalPane, didFailToStart error: Error) {}
}

/// The macOS `TerminalShellIntegrationEvent`. Alacritty extracts all four
/// semantic marks at the PTY boundary; it measures no duration, so the
/// owner times commands itself, as `TerminalSession` does.
public enum TerminalPaneShellEvent: Equatable, Sendable {
    case promptStart
    case commandStart
    case commandExecuting
    case commandFinished(exitCode: Int?)
}

/// OSC 9;4 states, in the bridge's numbering.
public enum TerminalPaneProgressState: UInt8, Sendable {
    case remove = 0
    case set = 1
    case error = 2
    case indeterminate = 3
    case pause = 4
}

/// Where the viewport sits in the scrollback, the macOS
/// `TerminalScrollPosition`: rows from the oldest line down, which is how a
/// scrollbar measures.
public struct TerminalPaneScrollPosition: Equatable, Sendable {
    public var totalRows: Int
    public var viewportRows: Int
    /// The first visible row, counted from the oldest.
    public var topRow: Int

    public init(totalRows: Int, viewportRows: Int, topRow: Int) {
        self.totalRows = totalRows
        self.viewportRows = viewportRows
        self.topRow = topRow
    }

    /// From a snapshot's counts. `displayOffset` counts up as the viewport
    /// moves back; the scrollbar measures down from the oldest row.
    public init(totalLines: Int, screenLines: Int, displayOffset: Int) {
        let history = max(totalLines - screenLines, 0)
        self.init(
            totalRows: totalLines, viewportRows: screenLines,
            topRow: history - min(displayOffset, history)
        )
    }
}

/// A program's OSC 52 request to read the clipboard, handed to the owner of
/// clipboard policy. It must be resolved exactly once, approved or not, so
/// the bridge can drop it; a request nobody resolves holds the program's read
/// open until the pane closes.
public struct TerminalPaneClipboardRequest {
    public let requestID: UInt64
    private let resolver: @MainActor (String, Bool) -> Void

    init(requestID: UInt64, resolver: @escaping @MainActor (String, Bool) -> Void) {
        self.requestID = requestID
        self.resolver = resolver
    }

    /// Answers the program: `contents` when `approved`, nothing otherwise.
    public func resolve(contents: String, approved: Bool) {
        resolver(contents, approved)
    }
}
