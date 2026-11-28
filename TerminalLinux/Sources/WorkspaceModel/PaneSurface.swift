//
//  PaneSurface.swift
//  TerminalLinux
//

import Foundation
import TerminalCore

// MARK: - The surface contract

/// What the workspace needs from the thing that draws one pane, with no
/// toolkit in it — the Linux counterpart of the macOS `TerminalBackendSurface`
/// minus everything that only a view needs.
///
/// The app creates surfaces (see `PaneSurfaceFactory`) and the model owns
/// them: a content object (`TerminalSession`, `FileTab`, `CompareTab`) holds
/// its surface strongly from creation until the content closes, and the split
/// layout only borrows the widget behind it. So a surface — and the PTY,
/// scrollback and selection inside it — lives exactly as long as its pane is
/// in the model, however often the layout reparents the widget.
///
/// Every member is called on the main actor.
public protocol PaneSurface: AnyObject {
    /// Where the surface sends what it has to report. Set once by the model
    /// when it adopts the surface, before any event can matter; a surface
    /// reports nothing while it is nil. Called on the main actor, never from
    /// inside GTK's snapshot of the widget, so the model may change the layout
    /// — including closing this very pane — from inside the call.
    var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)? { get set }

    /// True only while the app is active, its window is focused, and this
    /// surface holds keyboard focus. Decides whether a bell also notifies.
    var hasFocus: Bool { get }

    /// Moves keyboard focus into the surface. The split layout calls this
    /// when the model's focused pane changes; the surface then reports
    /// `.focusChanged(true)`, which the model takes as a no-op.
    func focus()

    /// Ends whatever the surface runs and releases it. Idempotent. A terminal
    /// ends its job the way macOS does — SIGHUP, then SIGKILL 120 ms later if
    /// it is still there — without waiting for it. Events the surface reports
    /// after this are ignored, so it need not suppress them.
    func close()
}

/// A pane running a terminal: the surface contract plus the text in and out
/// that automation, agents and the history store need, and find.
///
/// The Linux `TerminalPane` adopts this through a thin adapter in the app:
/// the adapter is the pane's `TerminalPaneDelegate` and turns each delegate
/// call into a `PaneSurfaceEvent`; the methods below map onto `TerminalPane`
/// and its `AlacrittySession` one to one (see each method).
public protocol TerminalPaneSurface: PaneSurface, TerminalFindSurface {
    /// The process the PTY started — the launch shim, which `exec`s the
    /// shell, so the same PID as the shell. Nil before the first allocation
    /// spawns it and after it exits. `AlacrittySession.childPID`.
    var childPID: Int32? { get }
    /// The PTY's foreground process group leader: the shell at a prompt, the
    /// job it runs otherwise. `AlacrittySession.foregroundPID`.
    var foregroundPID: Int32? { get }

    /// Writes `text` to the PTY as typed input: a newline in it is Return and
    /// runs the line. Never wrapped in bracketed-paste markers — the macOS
    /// `sendTypedText`. `AlacrittySession.write(_:)`.
    func sendText(_ text: String)
    /// Delivers `text` as a paste: inside bracketed-paste markers when the
    /// program asked for them, so a line editor takes its newlines as text.
    /// `TerminalPane.paste(_:)`.
    func sendPaste(_ text: String)
    /// The selected text, or nil with no selection. `TerminalPane.selectionText()`.
    func selectionText() -> String?
    /// Plain text of the viewport, at most `maxLines` lines of `maxColumns`
    /// characters, without walking the scrollback. Nil before the shell
    /// starts. Backs `terminal +pane read` and the tab switcher's previews.
    func readVisibleText(maxLines: Int, maxColumns: Int) -> String?
    /// The screen and scrollback as a VT stream, at most `maxLines` lines,
    /// for the history store; nil when there is nothing to save.
    /// `AlacrittySession.bufferText(scrollbackOnly:)` plus a line cap.
    func exportScrollback(maxLines: Int) -> String?
    /// The newest `lines` lines of that VT stream: its last `lines` pieces
    /// between newline bytes, without building the rest — what `pane.read`
    /// reads, so a read costs the lines asked for and not the scrollback.
    /// Nil when there is no terminal. `AlacrittySession.bufferTailText`.
    /// Defaults to `exportScrollback(maxLines:)`.
    func exportRecentLines(_ lines: Int) -> String?
    /// Whether the primary screen has rows above the viewport: false on the
    /// alternate screen, which keeps none. What tells history capture a
    /// full-screen program from a shell with output worth saving.
    /// `AlacrittySession.hasScrollback`. Defaults to false, which only makes
    /// capture more conservative: see `TerminalSession.serializedHistory`.
    var hasPrimaryScrollback: Bool { get }
    /// Clears screen and scrollback and has the shell redraw its prompt.
    /// `AlacrittySession.clear()`.
    func clear()
}

public extension TerminalPaneSurface {
    var hasPrimaryScrollback: Bool { false }

    func exportRecentLines(_ lines: Int) -> String? {
        exportScrollback(maxLines: lines)
    }
}

/// A pane showing web pages: the surface contract plus what the Browser
/// menu, the zoom keys and the tab menu ask of the focused browser. The
/// surface reports the page's title, address, loading and icon as events;
/// `BrowserTab` keeps them.
public protocol BrowserPaneSurface: PaneSurface {
    /// Moves the keyboard to the address field with its text selected —
    /// Focus Address Bar.
    func focusAddressBar()
    /// Reloads the page; does nothing for an empty browser.
    func reload()
    func stopLoading()
    /// The page's zoom, 1 for its own size. `BrowserTab` walks macOS's steps.
    var zoomLevel: Double { get set }
}

/// Creates the surface for a piece of content. The app implements it and
/// hands it to `Workspace.surfaceFactory`; the model
/// calls it once per content object, as soon as the object enters a layout —
/// a new session, a split, a restored pane. Tests leave it nil, and every
/// model operation works without a surface.
///
/// Returning nil is allowed: the pane then has no surface and the layout shows
/// a placeholder in its place. Tests whose factory makes only terminals rely
/// on that for the file, diff and compare panes a snapshot restores.
public protocol PaneSurfaceFactory: AnyObject {
    /// The terminal for `session`. Read `session.launch` for what to run and
    /// `session.id` for the environment that names it.
    func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)?
    /// The surface for a file, diff, comparison or browser pane. Never
    /// called for a session. A browser's must be a `BrowserPaneSurface`.
    func makeSurface(for content: PaneContent) -> (any PaneSurface)?
}

public extension PaneSurfaceFactory {
    func makeSurface(for content: PaneContent) -> (any PaneSurface)? { nil }
}

// MARK: - Events

/// Everything a surface reports. The terminal-only cases are ignored for
/// other content. New cases may be added; only the model switches over this,
/// so adding one breaks no one else's code.
public enum PaneSurfaceEvent: Equatable {
    /// OSC 0/2. Empty titles are not reported by a terminal; a browser
    /// reports its page's title as the page sets it, empty for none.
    case titleChanged(String)
    /// OSC 7, or the polled process directory before the shell sends one.
    case workingDirectoryChanged(PaneWorkingDirectory)
    case bell
    /// OSC 133 prompt and command marks.
    case shellIntegration(PaneShellEvent)
    /// OSC 9 / OSC 777. `title` is empty for the forms that carry only a body.
    case desktopNotification(title: String, body: String)
    /// Keyboard focus entered (true) or left (false) the surface. Focus
    /// entering — a click into the pane — makes it the focused pane of its
    /// tab, and selects that tab and project.
    case focusChanged(Bool)
    /// The pane's own context menu asked for a split beside it.
    case requestedSplit(PaneDropEdge)
    /// The process is gone. `processAlive` is false when it has already been
    /// reaped. Reported once; the model closes the pane.
    case exited(processAlive: Bool)
    /// The shell could not be started. The pane stays, showing why, until
    /// the user closes it.
    case failedToStart(message: String)
    /// Find, as `TerminalFind` hears it from the surface: a find the surface
    /// started itself (from the selection), its end, the match count, and the
    /// highlighted match. Nil while a count is not known yet.
    case findStarted(needle: String)
    case findEnded
    case findTotal(Int?)
    case findSelected(Int?)
    /// A browser's page is now at `address`, its real URL; empty for none.
    case addressChanged(String)
    /// A browser started or finished loading.
    case loadingChanged(Bool)
    /// A browser's page icon arrived or went away.
    case faviconChanged
    /// The user asked to open `url` in a new browser: from a link's context
    /// menu in a page, a page's link opened in a new window on a real click,
    /// or a URL in a terminal's context menu.
    case requestedBrowser(url: String, placement: BrowserPlacement)
}

/// Where `PaneSurfaceEvent.requestedBrowser` opens its browser.
public nonisolated enum BrowserPlacement: Equatable, Sendable {
    /// A new tab beside the selected one.
    case tab
    /// A new pane to the right of the one that asked.
    case pane
    /// A new window, with the browser as a tab of its project.
    case window
}

/// A reported working directory, after the surface's host check. The same
/// fields as the pane's `TerminalWorkingDirectory`, which this module cannot
/// import; the adapter copies them across.
public nonisolated struct PaneWorkingDirectory: Equatable, Sendable {
    public var path: String
    /// The machine the shell named; nil when it named none.
    public var host: String?
    /// True when `path` is this machine's and absolute. A path that is not
    /// local is never resolved here: it belongs to the far end of ssh.
    public var isLocal: Bool

    public init(path: String, host: String? = nil, isLocal: Bool = true) {
        self.path = path
        self.host = host
        self.isLocal = isLocal
    }
}

/// OSC 133 marks: the macOS `TerminalShellIntegrationEvent` without the
/// duration, which Alacritty does not measure — the session times commands
/// itself.
public nonisolated enum PaneShellEvent: Equatable, Sendable {
    case promptStart
    case commandStart
    case commandExecuting
    case commandFinished(exitCode: Int?)
}
