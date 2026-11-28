//
//  PanePointerAttachment.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import Foundation
import GtkInterop
import SurfaceKeys
import SurfacePointer
import TerminalPane
import TerminalSurface

/// Mouse, selection, scrolling and links for one `TerminalPane`: GTK's event
/// controllers feeding `SurfacePointer`'s `PointerController`, and its actions
/// carried out on the pane — the part of the macOS `AlacrittyTerminalView`
/// from `mouseDown` through `scrollWheel`.
///
/// Every decision is the controller's. This class only translates GTK's
/// signals into `PointerEvent`s and `PointerAction`s into bridge and toolkit
/// calls, and says in comments wherever GTK forced the translation to be
/// more than plain forwarding.
///
/// What belongs to someone else leaves through closures, each a safe no-op
/// until the app connects it: PRIMARY (`publishPrimarySelection`,
/// `pastePrimarySelection`), the context menu, and what a followed link
/// does. `openLink` alone has a working default — `followLink(_:)`.
///
/// Lifetime: attaching adds controllers to `pane.drawingArea` and one to the
/// window the pane is realized in, and takes over the pane's pointer slots
/// (`frameTranslationY`, `onViewportJumped`, `onPointerShapeChange`,
/// `eventObserver`). The observer slots are chained — whatever was set before
/// attaching is still called, after this — so set them first, or chain in
/// turn. `detach()` takes everything back and restores the slots; an
/// attachment that is dropped without it goes inert, since every handler
/// holds it weakly.
///
/// Threading: main actor, like GTK and the pane.
public final class PanePointerAttachment {
    public let pane: TerminalPane
    /// The state machine, readable for diagnostics: the hovered link, the
    /// sub-row offset, the pointer shape.
    public private(set) var controller: PointerController

    public var configuration: PointerConfiguration {
        get { controller.configuration }
        set { controller.configuration = newValue }
    }

    // MARK: Closures out

    /// A selection gesture ended with this text selected: offer it as the
    /// PRIMARY selection. Never called with an empty string.
    public var publishPrimarySelection: @MainActor (_ text: String) -> Void = { _ in }
    /// Middle-click: read PRIMARY and paste it with `pane.paste(_:)`, as a
    /// Ctrl+Shift+V paste would.
    public var pastePrimarySelection: @MainActor () -> Void = {}
    /// Right-click: the pane's menu at `point`, in `drawingArea`'s
    /// coordinates, with link items when `link` is set — a link is only
    /// looked up while the link modifier is held, as on macOS.
    public var showContextMenu: @MainActor (_ point: CGPoint, _ link: PointerLink?) -> Void = { _, _ in }
    /// Ctrl-click on a link. Defaults to `followLink(_:)`.
    public var openLink: @MainActor (_ link: PointerLink) -> Void = { _ in }
    /// `followLink` decided `url` may open without asking. Defaults to
    /// `gtk_show_uri` on the pane's window.
    public var openURL: @MainActor (_ url: URL) -> Void = { _ in }
    /// `followLink` decided `url` must be confirmed first: its scheme is not
    /// in `PaneLinkTarget.directlyOpenableSchemes`. Show the user the real
    /// URL — control characters visible — and open it only if they agree.
    /// The default refuses.
    public var confirmURL: @MainActor (_ url: URL) -> Void = { _ in }
    /// `followLink` resolved the link to a file or directory that exists on
    /// this machine: reveal or open it. The default does nothing.
    public var openFile: @MainActor (_ url: URL) -> Void = { _ in }
    /// What `followLink` resolves a relative path against. Defaults to the
    /// directory of the pane's foreground process, then of its shell.
    public var workingDirectory: @MainActor () -> String? = { nil }
    /// What `followLink` takes `~` for. The app sets its own home rule
    /// (`AppPaths.home()`); the default is the same rule as the pane's shell
    /// sees it, `$HOME` first and never Foundation's password-database home.
    public var home: @MainActor () -> String = { TerminalLaunchScript.shellHome([:]) }
    /// What a link value points at, replacing the resolution against
    /// `workingDirectory` and `home` when set: the app's, which inside ssh
    /// resolves on the host (`PaneLinkTarget(resolvingOnHost:)`) and never
    /// on this machine's disk. A nil answer follows nothing.
    public var linkTarget: (@MainActor (String) -> PaneLinkTarget?)?
    /// `followLink` resolved the link to a path on the host the terminal is
    /// ssh'd into (`PaneLinkTarget.hostFile`): open it there. This machine
    /// has nothing of it to reveal. The default does nothing.
    public var openHostFile: @MainActor (_ path: String) -> Void = { _ in }

    // MARK: Diagnostics

    /// Every batch of actions the controller produced, after they were
    /// carried out.
    public var actionObserver: (@MainActor ([PointerAction]) -> Void)?

    // MARK: State

    private var drawingArea: UnsafeMutablePointer<GtkWidget> { pane.drawingArea }
    private var areaControllers: [OpaquePointer] = []
    private var areaHandlers: [gulong] = []
    /// The key controller on the pane's window, and the window it is on.
    private var windowKeys: (
        window: UnsafeMutablePointer<GtkWidget>, controller: OpaquePointer, activeHandler: gulong
    )?
    private var ticks: FrameTicks?
    /// The button GTK's click gesture is tracking, kept for `released`,
    /// which can arrive after the gesture already forgot it.
    private var pressedButton: PointerButton?
    private var isDetached = false

    // The pane's slots as they were before attaching.
    private let previousFrameTranslationY: (@MainActor (Int) -> CGFloat)?
    private let previousViewportJumped: (@MainActor () -> Void)?
    private let previousPointerShapeChange: (@MainActor (String) -> Void)?
    private let previousEventObserver: (@MainActor (AlacrittySession.Event) -> Void)?

    public init(pane: TerminalPane, configuration: PointerConfiguration = PointerConfiguration()) {
        self.pane = pane
        controller = PointerController(configuration: configuration)
        previousFrameTranslationY = pane.frameTranslationY
        previousViewportJumped = pane.onViewportJumped
        previousPointerShapeChange = pane.onPointerShapeChange
        previousEventObserver = pane.eventObserver

        openLink = { [weak self] link in self?.followLink(link) }
        openURL = { [weak self] url in self?.showURI(url) }
        workingDirectory = { [weak pane] in
            guard let session = pane?.session else { return nil }
            return [session.foregroundPID, session.childPID].lazy
                .compactMap { $0.flatMap(Self.processWorkingDirectory(pid:)) }
                .first
        }

        attachPaneSlots()
        attachAreaControllers()
        attachWindowKeys()
        applyPointerShape()
    }

    /// Removes every controller and callback this attachment added, restores
    /// the pane's slots, and clears the hover and the pointer shape.
    /// Idempotent.
    public func detach() {
        guard !isDetached else { return }
        isDetached = true
        ticks?.remove()
        ticks = nil
        detachWindowKeys()
        for handler in areaHandlers { g_signal_handler_disconnect(drawingArea, handler) }
        areaHandlers.removeAll()
        // The widget holds the only reference; removing it finalizes the
        // controller, which disconnects its handlers and frees their boxes.
        for controller in areaControllers { gtk_widget_remove_controller(drawingArea, controller) }
        areaControllers.removeAll()

        pane.frameTranslationY = previousFrameTranslationY
        pane.onViewportJumped = previousViewportJumped
        pane.onPointerShapeChange = previousPointerShapeChange
        pane.eventObserver = previousEventObserver
        pane.hoveredLink = nil
        gtk_widget_set_cursor(drawingArea, nil)
        pane.requestRedraw(fullDamage: false)
    }

    // MARK: - Attaching

    private func attachPaneSlots() {
        pane.frameTranslationY = { [weak self] displayOffset in
            self?.controller.frameTranslationY(displayOffset: displayOffset) ?? 0
        }
        let viewportJumped = previousViewportJumped
        pane.onViewportJumped = { [weak self] in
            if let self {
                perform(controller.viewportJumped())
                // A page of new rows is under a pointer that did not move.
                revalidateHover()
            }
            viewportJumped?()
        }
        let pointerShapeChange = previousPointerShapeChange
        pane.onPointerShapeChange = { [weak self] name in
            self?.applyPointerShape()
            pointerShapeChange?(name)
        }
        let eventObserver = previousEventObserver
        pane.eventObserver = { [weak self] event in
            // Output scrolls the grid under a still pointer; the underline
            // must follow the text, not the cells. The pane has already
            // asked for the frame, which GTK draws after this returns.
            if event == .wakeup { self?.revalidateHover() }
            eventObserver?(event)
        }
    }

    private func attachAreaControllers() {
        let click = gtk_gesture_click_new()!
        // Every button: the controller decides what each one means.
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), 0)
        PointerSignal.onPress(click, "pressed") { [weak self] clickCount, x, y in
            self?.clickPressed(click, clickCount: Int(clickCount), at: CGPoint(x: x, y: y))
        }
        PointerSignal.onPress(click, "released") { [weak self] _, x, y in
            self?.clickReleased(click, button: nil, at: CGPoint(x: x, y: y))
        }
        // GTK 4.6 cancels the click when a second button goes down during it:
        // the second press is never reported and the first button's release
        // arrives here instead of `released`. Dropping it would leave a
        // selection drag — or a press a program was told about — open.
        PointerSignal.onUnpairedRelease(click) { [weak self] x, y, button in
            self?.clickReleased(click, button: button, at: CGPoint(x: x, y: y))
        }

        let motion = gtk_event_controller_motion_new()!
        PointerSignal.onPair(motion, "enter") { [weak self] x, y in
            guard let self else { return }
            handle(.entered(at: CGPoint(x: x, y: y), modifiers: modifiers(of: motion)))
        }
        // Motion keeps arriving while a button is held and the pointer is
        // outside the widget — GTK's implicit grab — in the widget's
        // coordinates, past its edges.
        PointerSignal.onPair(motion, "motion") { [weak self] x, y in
            guard let self else { return }
            handle(.moved(to: CGPoint(x: x, y: y), modifiers: modifiers(of: motion)))
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(motion), "leave") { [weak self] in
            self?.handle(.left)
        }

        // Not DISCRETE: a touchpad's fractions must reach the controller.
        // KINETIC makes GTK report the release velocity of a swipe.
        let scroll = gtk_event_controller_scroll_new(
            GtkEventControllerScrollFlags(
                GTK_EVENT_CONTROLLER_SCROLL_VERTICAL.rawValue | GTK_EVENT_CONTROLLER_SCROLL_KINETIC.rawValue
            )
        )!
        PointerSignal.onScroll(scroll) { [weak self] _, dy in
            self?.scrolled(scroll, dy: dy) ?? false
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(scroll), "scroll-begin") { [weak self] in
            self?.handle(.scrollBegan)
        }
        PointerSignal.onPair(scroll, "decelerate") { [weak self] _, velocityY in
            guard let self else { return }
            handle(.decelerate(velocity: velocityY, time: frameTime()))
        }

        for controller in [click, motion, scroll] {
            gtk_widget_add_controller(drawingArea, controller)
            areaControllers.append(controller)
        }

        // The modifier watch belongs to whichever window the pane is in, and
        // follows it there.
        areaHandlers.append(GObjectSignal.connect(drawingArea, "realize") { [weak self] in
            self?.attachWindowKeys()
        })
        areaHandlers.append(GObjectSignal.connect(drawingArea, "unrealize") { [weak self] in
            self?.detachWindowKeys()
        })
    }

    /// Watches the modifier keys for the whole window, as the macOS view's
    /// local `flagsChanged` monitor does: a link lights up the moment Ctrl
    /// goes down over it even when another pane has the keyboard focus.
    ///
    /// GTK 4.6's own `GtkEventControllerKey::modifiers` cannot do this: it is
    /// emitted only at the next key event and carries the state from before
    /// it, so it reports Ctrl going down when Ctrl comes back up. The state
    /// is rebuilt instead from each key event's own state, which on X11 is
    /// also from before the event, plus the modifier key the event is for.
    private func attachWindowKeys() {
        guard !isDetached, windowKeys == nil, gtk_widget_get_realized(drawingArea) != 0,
              let root = gtk_widget_get_root(drawingArea)
        else { return }
        let window = terminal_gtk_widget(UnsafeMutableRawPointer(root))!
        let keys = gtk_event_controller_key_new()!
        // Capture: seen on the way down to the focused widget, before anything
        // that might stop the key. Never claims it.
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, state in
            self?.keyChanged(keyval: keyval, state: state.rawValue, pressed: true)
            return false
        }
        GObjectSignal.onKeyReleased(keys) { [weak self] keyval, _, state in
            self?.keyChanged(keyval: keyval, state: state.rawValue, pressed: false)
        }
        gtk_widget_add_controller(window, keys)
        // A window that is not active hears no key releases, so a modifier
        // held while it lost focus would stay down forever. The macOS view
        // drops the hover for an inactive window the same way.
        let windowObject = UnsafeMutableRawPointer(window)
        let activeHandler = GObjectSignal.onNotify(windowObject, property: "is-active") { [weak self] in
            guard let self, let gtkWindow = terminal_gtk_window(windowObject),
                  gtk_window_is_active(gtkWindow) == 0
            else { return }
            modifiersChanged([])
        }
        windowKeys = (window, keys, activeHandler)
    }

    private func detachWindowKeys() {
        guard let windowKeys else { return }
        g_signal_handler_disconnect(UnsafeMutableRawPointer(windowKeys.window), windowKeys.activeHandler)
        gtk_widget_remove_controller(windowKeys.window, windowKeys.controller)
        self.windowKeys = nil
        modifiersChanged([])
    }

    // MARK: - Events in

    /// Feeds one event to the controller with the emulator's current state
    /// and carries out what it answers. Every GTK signal arrives here; it is
    /// public so a check without a touchpad can feed a smooth scroll.
    public func handle(_ event: PointerEvent) {
        guard !isDetached, let context = pane.pointerContext() else {
            // No session: nothing to scroll, and nothing to tick for.
            if case .tick = event { perform([.stopTicks]) }
            return
        }
        let pane = pane
        perform(controller.handle(event, in: context) { pane.link(at: $0) })
    }

    private func clickPressed(_ click: OpaquePointer, clickCount: Int, at point: CGPoint) {
        let gesture = UnsafeMutableRawPointer(click)
        let number = gtk_gesture_single_get_current_button(terminal_gtk_gesture_single(gesture))
        guard let button = PointerButton(gdkButton: number) else { return }
        // Claimed, so no gesture on an ancestor also acts on the press — the
        // macOS view consumes `mouseDown` the same way.
        gtk_gesture_set_state(terminal_gtk_gesture(gesture), GTK_EVENT_SEQUENCE_CLAIMED)
        pressedButton = button
        handle(.pressed(button, at: point, clickCount: clickCount, modifiers: modifiers(of: click)))
    }

    /// `button` is set for an unpaired release, which names it; `released`
    /// does not, so the pressed one is used.
    private func clickReleased(_ click: OpaquePointer, button gdkButton: UInt32?, at point: CGPoint) {
        let button = gdkButton.flatMap(PointerButton.init(gdkButton:)) ?? pressedButton
        if gdkButton == nil || button == pressedButton { pressedButton = nil }
        guard let button else { return }
        handle(.released(button, at: point, modifiers: modifiers(of: click)))
    }

    private func scrolled(_ scroll: OpaquePointer, dy: Double) -> Bool {
        guard !isDetached, pane.pointerContext() != nil else { return false }
        let modifiers = modifiers(of: scroll)
        handle(.scrolled(Self.scrollKind(dy: dy, event: currentEvent(of: scroll)), modifiers: modifiers))
        return true
    }

    /// GTK 4.6 has no scroll unit, so the kind comes from the event: a
    /// direction event is a wheel detent; a smooth one is a wheel only when
    /// the device is a mouse — X11 with XInput 2 reports a wheel as smooth
    /// steps of 1 — and continuous otherwise.
    private static func scrollKind(dy: Double, event: OpaquePointer?) -> PointerScroll {
        guard let event else { return .wheel(notches: dy) }
        if gdk_scroll_event_get_direction(event) != GDK_SCROLL_SMOOTH { return .wheel(notches: dy) }
        if let device = gdk_event_get_device(event), gdk_device_get_source(device) == GDK_SOURCE_MOUSE {
            return .wheel(notches: dy)
        }
        return .smooth(units: dy)
    }

    private func keyChanged(keyval: UInt32, state: UInt32, pressed: Bool) {
        var modifiers = PointerModifiers(gdkState: state)
        if let key = Self.modifierKeys[keyval] {
            if pressed { modifiers.insert(key) } else { modifiers.remove(key) }
        }
        modifiersChanged(modifiers)
    }

    private func modifiersChanged(_ modifiers: PointerModifiers) {
        guard modifiers != controller.modifiers else { return }
        handle(.modifiersChanged(modifiers))
    }

    /// The modifier each modifier key's keysym stands for. Meta counts as
    /// Alt, as the key path treats it.
    private static let modifierKeys: [UInt32: PointerModifiers] = [
        UInt32(GDK_KEY_Shift_L): .shift, UInt32(GDK_KEY_Shift_R): .shift,
        UInt32(GDK_KEY_Control_L): .control, UInt32(GDK_KEY_Control_R): .control,
        UInt32(GDK_KEY_Alt_L): .alt, UInt32(GDK_KEY_Alt_R): .alt,
        UInt32(GDK_KEY_Meta_L): .alt, UInt32(GDK_KEY_Meta_R): .alt,
        UInt32(GDK_KEY_Super_L): .superKey, UInt32(GDK_KEY_Super_R): .superKey,
    ]

    private func modifiers(of controller: OpaquePointer) -> PointerModifiers {
        PointerModifiers(gdkState: gtk_event_controller_get_current_event_state(controller).rawValue)
    }

    private func currentEvent(of controller: OpaquePointer) -> OpaquePointer? {
        gtk_event_controller_get_current_event(controller)
    }

    /// The pane's frame clock now, in seconds: what the ticks that follow a
    /// `decelerate` are measured on.
    private func frameTime() -> Double {
        guard let clock = gtk_widget_get_frame_clock(drawingArea) else {
            return Double(g_get_monotonic_time()) / 1_000_000
        }
        return Double(gdk_frame_clock_get_frame_time(clock)) / 1_000_000
    }

    /// Output, a scroll or a keyboard jump moved the text under a pointer
    /// that did not move.
    private func revalidateHover() {
        guard !isDetached, let context = pane.pointerContext() else { return }
        let pane = pane
        perform(controller.revalidateHover(in: context) { pane.link(at: $0) })
    }

    // MARK: - Actions out

    private func perform(_ actions: [PointerAction]) {
        guard !actions.isEmpty else { return }
        var scrolled = false
        for action in actions {
            switch action {
            case .grabFocus:
                gtk_widget_grab_focus(drawingArea)
            case .writeControl(let bytes):
                pane.session?.writeControl(bytes)
            case let .startSelection(cell, kind):
                startSelection(at: cell, kind: kind)
            case let .extendSelection(cell, kind):
                let extended = pane.session?.extendSelection(
                    line: cell.line, column: cell.column, rightHalf: cell.rightHalf
                )
                // False means there was no selection to grow — a bare click
                // leaves none — so the gesture starts one instead.
                if extended == true {
                    pane.requestRedraw(fullDamage: true)
                } else {
                    startSelection(at: cell, kind: kind)
                }
            case .updateSelection(let cell):
                pane.session?.updateSelection(line: cell.line, column: cell.column, rightHalf: cell.rightHalf)
                pane.requestRedraw(fullDamage: true)
            case .publishPrimarySelection:
                if let text = pane.selectionText(), !text.isEmpty { publishPrimarySelection(text) }
            case .pastePrimarySelection:
                pastePrimarySelection()
            case .scrollViewport(let lines):
                pane.session?.scroll(lines: Int32(clamping: lines))
                pane.requestRedraw(fullDamage: true)
                scrolled = true
            case .setSubrowOffset:
                // The rows did not move, only the shift they are drawn with;
                // the frame reads it from `frameTranslationY`.
                pane.requestRedraw(fullDamage: false)
            case let .sendCursorKeys(up, count):
                guard let session = pane.session else { break }
                let key = TerminalKeyEncoder.cursor(up: up, mode: TerminalInputMode(rawValue: session.mode))
                session.writeControl(Array(Array(repeating: key, count: count).joined()))
            case .setHoveredLink(let link):
                pane.hoveredLink = link
            case .openLink(let link):
                openLink(link)
            case let .showContextMenu(point, link):
                showContextMenu(point, link)
            case .setPointerShape:
                applyPointerShape()
            case .startTicks:
                guard ticks?.isActive != true else { break }
                ticks = FrameTicks(on: drawingArea) { [weak self] time in
                    guard let self else { return false }
                    handle(.tick(time: time))
                    return ticks?.isActive == true
                }
            case .stopTicks:
                ticks?.remove()
                ticks = nil
            }
        }
        actionObserver?(actions)
        if scrolled { revalidateHover() }
    }

    private func startSelection(at cell: PointerCell, kind: SelectionKind) {
        let kind = AlacrittySelectionKind(rawValue: kind.rawValue) ?? .simple
        pane.session?.startSelection(
            line: cell.line, column: cell.column, kind: kind, rightHalf: cell.rightHalf
        )
        pane.requestRedraw(fullDamage: true)
    }

    /// The hand over a link the open modifier would follow; otherwise the
    /// pane's own pointer, which is the text beam until a program asks for
    /// another with OSC 22.
    private func applyPointerShape() {
        guard !isDetached else { return }
        let name = controller.pointerShape == .link ? "pointer" : pane.pointerShapeName
        gtk_widget_set_cursor_from_name(drawingArea, name)
    }

    // MARK: - Links

    /// `openLink`'s default: the macOS `terminalDidRequestOpenURL` policy.
    /// A link that resolves to an existing local file goes to `openFile`, a
    /// path on the ssh host (only through `linkTarget`) to `openHostFile`;
    /// an `http`, `https` or `mailto` URL to `openURL`; any other URL to
    /// `confirmURL`, with the URL that would really open rather than the
    /// text that was clicked. Anything that resolves to neither is dropped.
    public func followLink(_ link: PointerLink) {
        let target: PaneLinkTarget?
        if let linkTarget {
            target = linkTarget(link.value)
        } else {
            target = PaneLinkTarget(resolving: link.value, relativeTo: workingDirectory(), home: home())
        }
        guard let target else { return }
        switch target {
        case .file(let url):
            openFile(url)
        case .hostFile(let path):
            openHostFile(path)
        case .url(let url):
            if target.opensWithoutAsking { openURL(url) } else { confirmURL(url) }
        }
    }

    /// The desktop's handler for the URL — the browser, the mail client —
    /// parented to the pane's window so a portal dialog lands above it.
    private func showURI(_ url: URL) {
        let window = gtk_widget_get_root(drawingArea)
            .flatMap { terminal_gtk_window(UnsafeMutableRawPointer($0)) }
        gtk_show_uri(window, url.absoluteString, guint32(GDK_CURRENT_TIME))
    }

    /// `/proc/<pid>/cwd`. Nil for a process that is gone or not ours to read.
    private static func processWorkingDirectory(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/cwd")
    }
}
