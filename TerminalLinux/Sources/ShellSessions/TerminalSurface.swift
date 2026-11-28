//
//  TerminalSurface.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import CTerminalAlacritty
import Foundation
import GtkInterop
import PaneClipboardGtk
import PanePointerGtk
import ShellInterfaces
import SurfacePointer
import TerminalCore
import TerminalPane
import WorkspaceModel

/// One terminal as the workspace sees it: a `TerminalPane` with its pointer
/// handling and clipboard, behind the model's `TerminalPaneSurface` — the
/// Linux counterpart of the macOS `TerminalHostView` with its backend view.
///
/// The surface is the pane's delegate and turns each of its reports into a
/// `PaneSurfaceEvent`. Around the pane, in `widget`, it shows the overlay
/// scrollbar, the OSC 9;4 progress bar, the terminal find bar and, when the
/// shell could not start, a status page saying why.
///
/// Ownership: the session owns the surface (`TerminalSession.surface`), the
/// surface owns the pane, its attachments, the find bar, and a reference on
/// `widget`. The split layout only borrows `widget`, unparenting and
/// re-parenting it as the tree changes — the shell keeps running throughout,
/// in another window too. `close()` is what ends the shell; the pane also
/// ends it on its own when the window it is in is destroyed, and reports
/// that (`terminalPaneDidClose`) — but never a `close()` made from here.
///
/// Lifetime of the shell: the pane starts it on its first size allocation,
/// so a terminal never shown has no process yet. See
/// `TerminalSurfaceFactory.startUnshown` for terminals that must start while
/// hidden.
///
/// Threading: main actor.
public final class TerminalSurface: TerminalPaneSurface, PaneSurfaceWidget, TerminalPaneDelegate {
    /// A `GtkOverlay`: the pane, or the status page in its place, under the
    /// progress bar, the scrollbar and the find bar, in that order from the
    /// bottom. What the split layout parents.
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let pane: TerminalPane
    /// Mouse reports, selection, scrolling and links.
    public let pointer: PanePointerAttachment
    /// Copy, paste, the prompts, the context menu and file drops.
    public let clipboard: PaneClipboard
    public let findBar: TerminalFindBar
    /// The thumb along the right edge, the macOS `OverlayScrollbarView`.
    public let scrollbar: TerminalOverlayScrollbar
    /// The OSC 9;4 bar along the top edge.
    public let progressBar: TerminalProgressBar
    /// The session this surface draws; weak, since the session owns it.
    public private(set) weak var session: TerminalSession?

    public var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)?
    public private(set) var isClosed = false
    /// Shown in place of the pane once the shell has failed to start.
    public private(set) var statusPage: UnsafeMutablePointer<GtkWidget>?

    private let overlay: OpaquePointer
    private let widgetReference: WidgetReference
    private let effects: TerminalSurfaceEffects
    /// Opens a file the context menu offers; see `TerminalSurfaceFactory.openFile`.
    public typealias OpenFile = @MainActor (_ file: LocatedFile, _ toSide: Bool, _ session: TerminalSession?) -> Void
    private let openFile: OpenFile?
    /// The host the menu's link was resolved on as it opened, while that
    /// link is a host file (`PaneLinkTarget.hostFile`): the file items open
    /// it there even if the terminal has left that host since.
    private var menuLinkHost: RemoteShellDestination?
    /// The same for a Ctrl-click: set as the pointer resolves the link and
    /// taken as it follows it, in the same call.
    private var clickLinkHost: RemoteShellDestination?
    /// Matches for the current needle, as `AlacrittyFind` keeps it: a step
    /// with none is not passed to the bridge.
    private var findTotal = 0
    /// Sees focus enter and leave the whole surface; owned by `widget`.
    private var focusController: OpaquePointer?
    /// Told when the surface closes, so the factory stops counting it live.
    var onClose: (@MainActor (TerminalSurface) -> Void)?

    /// - Parameters:
    ///   - launch: what the pane runs, already turned from the session's
    ///     `TerminalSessionLaunch` by the factory.
    ///   - appearance: font, palette and cursor at creation; the factory
    ///     changes them later through `apply(_:dark:)`.
    ///   - openFile: the factory's `openFile`; nil leaves the menu's file
    ///     items out.
    init(
        session: TerminalSession, launch: TerminalPaneLaunch, appearance: TerminalAppearance, dark: Bool,
        effects: TerminalSurfaceEffects,
        openFile: OpenFile? = nil
    ) {
        self.session = session
        self.effects = effects
        self.openFile = openFile
        pane = TerminalPane(
            launch: launch, font: appearance.resolvedFont, palette: appearance.palette(dark: dark),
            cursorShape: appearance.cursorShape, cursorBlinking: appearance.cursorBlinking
        )
        // The pane's observer slots stay empty until the attachments below
        // chain onto them: the pointer handling keeps whatever the slots hold
        // as it attaches, and anything assigned afterwards would replace its
        // handlers without a word.
        clipboard = PaneClipboard(pane: pane)
        clipboard.pasteProtection = appearance.pasteProtection
        pointer = PanePointerAttachment(pane: pane)
        findBar = TerminalFindBar()

        let overlayWidget = gtk_overlay_new()!
        widget = overlayWidget
        overlay = terminal_gtk_overlay(overlayWidget)!
        widgetReference = WidgetReference(sinking: overlayWidget)
        gtk_widget_set_hexpand(overlayWidget, 1)
        gtk_widget_set_vexpand(overlayWidget, 1)
        // The bars' pointer handling sits on this overlay, which sees every
        // event before the pane does; see `TerminalOverlayScrollbar`.
        scrollbar = TerminalOverlayScrollbar(host: overlayWidget, grid: pane.drawingArea)
        progressBar = TerminalProgressBar()
        gtk_overlay_set_child(overlay, pane.widget)
        gtk_overlay_add_overlay(overlay, progressBar.canvas.widget)
        gtk_overlay_add_overlay(overlay, scrollbar.canvas.widget)
        // Last, so it is drawn and picked above the scrollbar's strip.
        gtk_overlay_add_overlay(overlay, findBar.widget)

        pane.delegate = self
        scrollbar.color = Self.foreground(of: pane.palette)
        scrollbar.onScroll = { [weak self] position in
            guard let self, !isClosed else { return }
            pane.scroll(toFraction: position)
        }
        connectPointer()
        connectClipboard()
        findBar.onReturnFocus = { [weak self] in self?.focus() }
        // Focus anywhere in the surface — the grid or its find bar — is
        // focus on this pane. A controller on the overlay sees focus enter
        // and leave the whole subtree, and nothing in between.
        let focusController = gtk_event_controller_focus_new()!
        self.focusController = focusController
        GObjectSignal.connect(UnsafeMutableRawPointer(focusController), "enter") { [weak self] in
            self?.focusMoved(in: true)
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(focusController), "leave") { [weak self] in
            self?.focusMoved(in: false)
        }
        gtk_widget_add_controller(overlayWidget, focusController)
    }

    // MARK: - Joining the pane's pieces

    /// Joins the pointer handling to the clipboard and to the desktop.
    private func connectPointer() {
        // Weakly: the surface owns both, and neither should keep the other.
        pointer.publishPrimarySelection = { [weak clipboard] _ in clipboard?.publishPrimarySelection() }
        pointer.pastePrimarySelection = { [weak clipboard] in clipboard?.pastePrimarySelection() }
        pointer.showContextMenu = { [weak clipboard] point, link in
            clipboard?.showContextMenu(at: point, link: link)
        }
        let effects = effects
        pointer.openURL = { [weak self] url in
            guard let self, !isClosed else { return }
            effects.openURL(url, window)
        }
        pointer.confirmURL = { [weak self] url in
            guard let self, !isClosed else { return }
            // Agreed to: the same way out as a link that needed no asking,
            // so whoever replaces `openURL` decides for both.
            effects.confirmURL(url, window) { [weak self] in self?.pointer.openURL(url) }
        }
        pointer.openFile = { [weak self] file in
            guard let self, !isClosed else { return }
            effects.revealFile(file, window)
        }
        // A relative link resolves as the program that printed it would: in
        // the foreground job's directory, else the shell's as it reported it
        // (`TerminalSession.linkBaseDirectory`). The pane's own fallback, the
        // kernel's view of its processes, serves until the session is gone.
        let processDirectory = pointer.workingDirectory
        pointer.workingDirectory = { [weak self] in
            self?.session?.linkBaseDirectory ?? processDirectory()
        }
        // `~` is the app's home, which a throwaway `HOME` moves.
        pointer.home = { AppPaths.home() }
        // Inside ssh a Ctrl-click follows the menu's rule: a path is the
        // host's, resolved there and opened there — in a tab, since nothing
        // on this machine can reveal it. The host is the one the click found.
        pointer.linkTarget = { [weak self] value in
            guard let self else { return nil }
            let resolved = resolveLink(value)
            clickLinkHost = resolved.host
            return resolved.target
        }
        pointer.openHostFile = { [weak self] path in
            guard let self, let destination = clickLinkHost else { return }
            clickLinkHost = nil
            openHostFile(path, on: destination, toSide: false)
        }
    }

    /// The context menu's split items become the model's split request,
    /// its file items open the file through the factory's `openFile`, and
    /// its browser items — New Browser Tab and New Browser Pane on a URL —
    /// ask the model for a browser on it, as macOS's `SplitMenuTarget` does.
    ///
    /// A Ctrl-click on a file of this machine still only reveals it
    /// (`connectPointer`), as macOS's `terminalDidRequestOpenURL` does:
    /// opening it in the editor is the menu's explicit choice, never a
    /// click's. A host's file has nothing here to reveal, so a click on one
    /// opens it, as the menu's New File Tab would.
    private func connectClipboard() {
        clipboard.linkTarget = { [weak self] value in self?.menuLinkTarget(for: value) }
        clipboard.onSplit = { [weak self] direction in
            let edge: PaneDropEdge = switch direction {
            case .right: .right
            case .left: .left
            case .up: .top
            case .down: .bottom
            }
            self?.report(.requestedSplit(edge))
        }
        clipboard.onNewBrowserTab = { [weak self] url in
            self?.report(.requestedBrowser(url: url, placement: .tab))
        }
        clipboard.onNewBrowserPane = { [weak self] url in
            self?.report(.requestedBrowser(url: url, placement: .pane))
        }
        if openFile != nil {
            clipboard.onNewFileTab = { [weak self] path in self?.openMenuFile(path, toSide: false) }
            clipboard.onNewFilePane = { [weak self] path in self?.openMenuFile(path, toSide: true) }
        }
    }

    /// The menu's link: resolved as a Ctrl-click resolves it
    /// (`resolveLink`), its host kept for the file items.
    private func menuLinkTarget(for value: String) -> PaneLinkTarget? {
        let resolved = resolveLink(value)
        menuLinkHost = resolved.host
        return resolved.target
    }

    /// A link resolved where the program that printed it runs — one rule
    /// for a Ctrl-click and the context menu. Outside ssh, against the
    /// foreground job's directory, a file only when it is there. Inside
    /// ssh, on the host (`PaneLinkTarget(resolvingOnHost:)`), against the
    /// remote shell's directory, without asking this machine's disk — and
    /// `host` is that destination while the answer is a host file, fixed
    /// now so the file opens there even if the terminal leaves it before it
    /// is chosen. Inside an ssh to a host Terminal will not reach, no path
    /// is a file at all; only a URL is still followed.
    private func resolveLink(_ value: String) -> (target: PaneLinkTarget?, host: RemoteShellDestination?) {
        switch session?.linkLocation {
        case .remote(let destination, let directory):
            // A `file:` link counts as the host's only when it names no
            // host, `localhost`, or the host as the user's ssh named it —
            // the one name of it the app knows for certain. Any other host,
            // the far end's own hostname included, is refused rather than
            // guessed at: that path may be a third machine's.
            let target = PaneLinkTarget(resolvingOnHost: value, relativeTo: directory, hostNames: [destination.host])
            if case .hostFile = target { return (target, destination) }
            return (target, nil)
        case .unreachableHost:
            guard case .url(let url)? = PaneLinkTarget(resolvingOnHost: value, relativeTo: nil) else { return (nil, nil) }
            return (.url(url), nil)
        case .local, nil:
            return (PaneLinkTarget(resolving: value, relativeTo: pointer.workingDirectory(), home: AppPaths.home()), nil)
        }
    }

    /// New File Tab or Pane on the menu's link: on the machine the menu
    /// found it on.
    private func openMenuFile(_ path: String, toSide: Bool) {
        guard !isClosed, let openFile else { return }
        switch clipboard.menuLinkTarget {
        case .file:
            openFile(.local(LocalFile(path: path)), toSide, session)
        case .hostFile:
            guard let destination = menuLinkHost else { return }
            openHostFile(path, on: destination, toSide: toSide)
        case .url, nil:
            break
        }
    }

    /// Opens a host file (`PaneLinkTarget.hostFile`) on `destination`, in a
    /// tab or beside this terminal. A `~` waits for the host to name its
    /// home (`TerminalSession.hostHome(on:)`, remembered after the first
    /// time); a host that does not answer opens nothing, as its file could
    /// not be read either.
    private func openHostFile(_ path: String, on destination: RemoteShellDestination, toSide: Bool) {
        guard !isClosed, let openFile else { return }
        if !path.hasPrefix("~"), let absolute = PaneLinkTarget.hostPath(path, home: "/") {
            openFile(.remote(path: absolute, destination: destination), toSide, session)
            return
        }
        Task { [weak self] in
            let home = await Task.detached(priority: .userInitiated) {
                TerminalSession.hostHome(on: destination)
            }.value
            guard let self, !isClosed, let home, let absolute = PaneLinkTarget.hostPath(path, home: home) else { return }
            openFile(.remote(path: absolute, destination: destination), toSide, session)
        }
    }

    /// A palette's foreground, `0xRRGGBB`, as GTK's colour.
    static func foreground(of palette: AlacrittyPalette) -> GdkRGBA {
        let value = palette.foreground
        return GdkRGBA(
            red: Float((value >> 16) & 0xff) / 255, green: Float((value >> 8) & 0xff) / 255,
            blue: Float(value & 0xff) / 255, alpha: 1
        )
    }

    /// The window the surface is in, nil while it is in none.
    public var window: UnsafeMutablePointer<GtkWindow>? {
        gtk_widget_get_root(widget).flatMap { terminal_gtk_window(UnsafeMutableRawPointer($0)) }
    }

    /// Shows the session's find state in the find bar. The session creates
    /// it only once it has adopted the surface, after the factory returns,
    /// so the factory calls this on the next turn of the main loop, and the
    /// Find command calls it again before opening the bar.
    func bindFind() {
        guard let find = session?.find else { return }
        findBar.bind(find)
    }

    // MARK: - Appearance

    /// Font, palette, cursor and paste protection, for a settings change or
    /// the system switching between light and dark.
    func apply(_ appearance: TerminalAppearance, dark: Bool) {
        guard !isClosed else { return }
        pane.font = appearance.resolvedFont
        pane.palette = appearance.palette(dark: dark)
        scrollbar.color = Self.foreground(of: pane.palette)
        // Through the pane, not its session: a terminal whose shell has not
        // started yet has no session, and must still start with this cursor.
        pane.setCursorStyle(shape: appearance.cursorShape, blinking: appearance.cursorBlinking)
        pane.requestRedraw(fullDamage: true)
        clipboard.pasteProtection = appearance.pasteProtection
    }

    // MARK: - PaneSurface

    public var hasFocus: Bool {
        !isClosed && pane.hasEffectiveFocus
    }

    public func focus() {
        guard !isClosed else { return }
        gtk_widget_grab_focus(pane.drawingArea)
    }

    /// Ends the shell — hung up, then killed 120 ms later if it ignored that
    /// (`TerminalPane.close`) — and takes the attachments off the pane.
    /// `widget` stays where it is for the layout to remove.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        // Refuses any prompt still open and drops queued pastes.
        clipboard.detach()
        pointer.detach()
        // Their timers and animations end with the pane, not after it.
        scrollbar.close()
        progressBar.close()
        pane.close()
        gtk_widget_set_visible(findBar.widget, 0)
        onClose?(self)
    }

    /// Delivers `event` to the model, unless the surface has closed.
    private func report(_ event: PaneSurfaceEvent) {
        guard !isClosed else { return }
        eventHandler?(event)
    }

    /// Focus entering takes the pane's tab and project with it. Reported on
    /// the next turn of the main loop: the model may move this very widget
    /// in answer, which is no thing to do while GTK is still moving focus.
    ///
    /// An entry that no longer holds by then is dropped: the window coming
    /// back to the front (a dialog or the palette closing) re-enters the
    /// widget that had focus before, and if the model has meanwhile moved
    /// focus elsewhere — the palette opened a file — the layout has already
    /// taken GTK's focus there. Reported anyway, it would drag the model
    /// back to this terminal.
    private func focusMoved(in entered: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if entered, let focusController, gtk_event_controller_focus_contains_focus(
                terminal_gtk_event_controller_focus(UnsafeMutableRawPointer(focusController))
            ) == 0 { return }
            report(.focusChanged(entered))
        }
    }

    // MARK: - TerminalPaneSurface

    public var childPID: Int32? {
        guard let session = pane.session, !session.hasExited else { return nil }
        return session.childPID
    }

    public var foregroundPID: Int32? {
        pane.session?.foregroundPID
    }

    public func sendText(_ text: String) {
        guard !isClosed else { return }
        // As typed: the viewport returns to the bottom and the cursor shows.
        pane.commitText(text)
    }

    public func sendPaste(_ text: String) {
        guard !isClosed else { return }
        pane.paste(text)
    }

    public func selectionText() -> String? {
        pane.selectionText()
    }

    /// The bottom `maxLines` rows of the viewport, each cut at `maxColumns`
    /// cells, trailing blanks and blank rows dropped — the macOS
    /// `AlacrittyTerminalView.readVisibleText`. One snapshot; the scrollback
    /// is never walked.
    public func readVisibleText(maxLines: Int, maxColumns: Int) -> String? {
        guard let session = pane.session, !session.isClosed else { return nil }
        return session.withSnapshot { snapshot -> String in
            guard snapshot.columns > 0, snapshot.rows > 0, let cells = snapshot.cells else { return "" }
            let rows = min(snapshot.rows, max(maxLines, 1))
            let columns = min(snapshot.columns, max(maxColumns, 1))
            var lines: [String] = []
            lines.reserveCapacity(rows)
            for row in (snapshot.rows - rows)..<snapshot.rows {
                var line = ""
                for column in 0..<columns {
                    let cell = cells[row * snapshot.columns + column]
                    if cell.flags & UInt16(TERMINAL_CELL_WIDE_SPACER) != 0 { continue }
                    if cell.flags & UInt16(TERMINAL_CELL_HIDDEN) != 0 {
                        line.append(" ")
                        continue
                    }
                    if cell.text_len > 0, let text = snapshot.text {
                        let offset = Int(cell.text_offset)
                        let length = Int(cell.text_len)
                        guard offset >= 0, length >= 0, offset + length <= snapshot.text_len else { continue }
                        line += String(
                            decoding: UnsafeBufferPointer(start: text.advanced(by: offset), count: length),
                            as: UTF8.self
                        )
                    } else if let scalar = UnicodeScalar(cell.ch) {
                        line.unicodeScalars.append(scalar)
                    }
                }
                while line.last == " " || line.last == "\t" { line.removeLast() }
                lines.append(line)
            }
            while lines.last?.isEmpty == true { lines.removeLast() }
            return lines.joined(separator: "\n")
        }
    }

    /// The bridge's styled dump of screen and scrollback, cut to its last
    /// `maxLines` lines — the pieces between its newline bytes — leaving out
    /// the blank rows at its end. The session normalizes it for replay
    /// (`TerminalHistoryText.normalized`), which drops those rows too and
    /// mends an attribute run the cut started inside.
    ///
    /// Built by the bridge from the rows it needs alone (`bufferTailText`),
    /// byte for byte the end of the whole dump: closing a pane saves its
    /// history on the main thread, and converting a long scrollback there
    /// only to keep a few hundred lines of it cost tens of milliseconds. A
    /// screenful more than asked is read because the rows below the prompt
    /// are blank: cut before they are dropped, they would take the place of
    /// lines the history keeps.
    ///
    /// A program can leave more blank rows than that below its output — a
    /// screen cleared by scrolling, `yes ''` — so while the tail holds
    /// fewer than `maxLines` rows once its blank end is dropped, and the
    /// buffer has more above it, the tail is asked for again, four times
    /// as long each time. The first ask is all a normal close costs; a
    /// tail of blank rows costs a few more, and at worst the whole dump —
    /// what the export cost before it was cut to a tail — never an empty
    /// history where the old one kept the last lines written.
    ///
    /// Bytes, not `Character`s, are split: the dump ends rows with CR LF,
    /// which Swift counts as one `Character`, so a split on "\n" finds no
    /// row end at all and keeps the whole dump.
    public func exportScrollback(maxLines: Int) -> String? {
        guard maxLines > 0, let session = pane.session else { return nil }
        let (first, overflow) = maxLines.addingReportingOverflow(max(session.gridSize.rows, 0))
        var requested = overflow ? Int.max : first
        var pieces: [ArraySlice<UInt8>]
        while true {
            guard let bytes = session.bufferTailText(maxLines: requested) else { return nil }
            pieces = bytes.split(separator: 0x0A, omittingEmptySubsequences: false)
            // Fewer pieces than asked for: the whole dump is here.
            let isWhole = pieces.count < requested
            // A blank row is only its CR; the piece after the final LF is empty.
            while let last = pieces.last, last.isEmpty || last.elementsEqual([0x0D]) {
                pieces.removeLast()
            }
            guard !isWhole, pieces.count < maxLines, requested < Int.max else { break }
            let (longer, overflow) = requested.multipliedReportingOverflow(by: 4)
            requested = overflow ? Int.max : longer
        }
        guard !pieces.isEmpty else { return nil }
        if pieces.count > maxLines { pieces.removeFirst(pieces.count - maxLines) }
        return String(decoding: Array(pieces.joined(separator: [0x0A])), as: UTF8.self)
    }

    /// The dump's newest `lines` pieces between newline bytes, built by the
    /// bridge from those rows alone (`bufferTailText`): `pane.read` asks
    /// for this on the main thread, and the whole dump of a long scrollback
    /// took tens of milliseconds there, built twice per call by the length
    /// protocol.
    public func exportRecentLines(_ lines: Int) -> String? {
        guard lines > 0, let bytes = pane.session?.bufferTailText(maxLines: lines) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    public var hasPrimaryScrollback: Bool {
        pane.session?.hasScrollback ?? false
    }

    /// Clears screen and scrollback, then asks the shell to redraw its
    /// prompt at the top — the macOS `clearScreen`.
    public func clear() {
        guard !isClosed else { return }
        clipboard.clear()
    }

    // MARK: - TerminalFindSurface, the macOS `AlacrittyFind`

    public var hasSelection: Bool {
        pane.session?.hasSelection ?? false
    }

    public func beginFind(_ needle: String) {
        guard let session = pane.session else { return }
        guard !needle.isEmpty else {
            endFind()
            report(.findTotal(nil))
            report(.findSelected(nil))
            return
        }
        findTotal = session.find(needle)
        report(.findTotal(findTotal))
        // Nothing is selected until the find steps, as Ghostty reports a
        // fresh needle; `TerminalFind` then reveals the first match.
        report(.findSelected(nil))
        pane.requestRedraw(fullDamage: true)
    }

    public func endFind() {
        findTotal = 0
        pane.session?.endFind()
        pane.requestRedraw(fullDamage: true)
    }

    public func stepFind(forward: Bool) {
        guard let session = pane.session, findTotal > 0 else { return }
        report(.findSelected(session.findStep(forward: forward)))
        pane.requestRedraw(fullDamage: true)
    }

    /// Searches for the selection. The needle goes to `TerminalFind` as a
    /// find the surface started, which opens the bar with it.
    public func findSelection() {
        guard hasSelection, let needle = pane.selectionText(), !needle.isEmpty else { return }
        report(.findStarted(needle: needle))
        beginFind(needle)
    }

    // MARK: - TerminalPaneDelegate

    public func terminalPane(_ pane: TerminalPane, didChangeTitle title: String) {
        report(.titleChanged(title))
    }

    public func terminalPane(_ pane: TerminalPane, didChangeWorkingDirectory directory: TerminalWorkingDirectory) {
        report(.workingDirectoryChanged(
            PaneWorkingDirectory(path: directory.path, host: directory.host, isLocal: directory.isLocal)
        ))
    }

    public func terminalPaneDidRingBell(_ pane: TerminalPane) {
        // The sound and the notification are `SessionAlerts`', which hears
        // the bell from the model with whether this pane had focus.
        report(.bell)
    }

    public func terminalPane(_ pane: TerminalPane, didReportShellIntegration event: TerminalPaneShellEvent) {
        let mapped: PaneShellEvent = switch event {
        case .promptStart: .promptStart
        case .commandStart: .commandStart
        case .commandExecuting: .commandExecuting
        case .commandFinished(let exitCode): .commandFinished(exitCode: exitCode)
        }
        report(.shellIntegration(mapped))
    }

    /// The shell is gone. The model closes the pane on hearing it, without
    /// terminating a process that is not there; the surface lets go of the
    /// pane itself.
    public func terminalPaneDidClose(_ pane: TerminalPane, processAlive: Bool) {
        report(.exited(processAlive: processAlive))
        close()
    }

    public func terminalPane(_ pane: TerminalPane, didRequestDesktopNotification title: String, body: String) {
        report(.desktopNotification(title: title, body: body))
    }

    public func terminalPane(_ pane: TerminalPane, didReportProgress state: TerminalPaneProgressState, percent: Int?) {
        guard !isClosed else { return }
        progressBar.apply(state: state, percent: percent)
    }

    /// Also how the bar learns of output while the user is scrolled back:
    /// the pane reports the scrollback growing under a viewport that stays.
    public func terminalPane(_ pane: TerminalPane, didScroll position: TerminalPaneScrollPosition) {
        guard !isClosed else { return }
        scrollbar.update(position)
    }

    /// Shown in place of the pane, which has nothing to draw. The pane stays
    /// until the user closes it.
    public func terminalPane(_ pane: TerminalPane, didFailToStart error: Error) {
        guard !isClosed else { return }
        let message = String(describing: error)
        if statusPage == nil {
            let status = adw_status_page_new()!
            let page = terminal_gtk_adw_status_page(status)
            adw_status_page_set_icon_name(page, "utilities-terminal-symbolic")
            adw_status_page_set_title(page, SessionText.shellFailedTitle)
            // The error names the program and the reason, verbatim — escaped,
            // since the description is Pango markup and a path may hold `<`.
            adw_status_page_set_description(page, Widgets.markupEscaped(message))
            gtk_widget_set_hexpand(status, 1)
            gtk_widget_set_vexpand(status, 1)
            statusPage = status
            // The pane holds its own widget, so taking it out of the overlay
            // costs it nothing.
            gtk_overlay_set_child(overlay, status)
            gtk_widget_set_visible(findBar.widget, 0)
        }
        report(.failedToStart(message: message))
    }
}

/// Owns one reference on a widget and gives it back when it goes.
/// Nonisolated so its deinit — run wherever the surface's last reference is
/// dropped, the main thread in practice — needs no actor hop.
nonisolated final class WidgetReference: @unchecked Sendable {
    private let widget: UnsafeMutableRawPointer

    /// Takes the floating reference a new widget starts with.
    init(sinking widget: UnsafeMutablePointer<GtkWidget>) {
        self.widget = UnsafeMutableRawPointer(widget)
        g_object_ref_sink(self.widget)
    }

    deinit {
        g_object_unref(widget)
    }
}
