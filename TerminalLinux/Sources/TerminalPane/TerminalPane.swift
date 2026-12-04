//
//  TerminalPane.swift
//  TerminalLinux
//

import AlacrittyHost
import CGtk
import CTerminalAlacritty
import Foundation
import GtkInterop
import PaneGLRenderer
import PaneGlyphs
import SurfaceCells
import SurfaceKeys
import SurfacePointer
import TerminalSurface

/// One terminal pane: a GtkGLArea joined to a shell on a PTY, drawn by
/// Terminal's own renderer — the Linux counterpart of the macOS
/// `AlacrittyTerminalView`.
///
/// The pane owns everything behind the widget: the `AlacrittySession`, the
/// instance builder, the glyph atlas, the GL renderer, the keyboard path and
/// the input method. Pointer handling and the clipboard attach from outside,
/// through the surface documented under "Attachment" below; the pane itself
/// does neither.
///
/// Widgets: `widget` is a GtkOverlay to put in a container. It holds
/// `drawingArea`, the GtkGLArea that draws, takes keyboard focus and is the
/// coordinate space every point here is measured in, and above it the label
/// that shows an input method's composition.
///
/// Lifetime: the shell starts on the first size allocation with a real grid
/// (or earlier, with `startShell(grid:)`), and ends when `close()` is called,
/// when the window the pane is in is destroyed, or when the pane itself is
/// released. Unrealizing
/// — a window hiding, or a pane moving to another window — releases GL
/// objects but keeps the shell. The pane holds a reference on `widget`, so the
/// pointers stay valid as long as the Swift object lives.
///
/// Threading: main actor only, like the session and GTK.
public final class TerminalPane {
    /// The GtkOverlay to place in the window.
    public let widget: UnsafeMutablePointer<GtkWidget>
    /// The GtkGLArea: focus target, and where controllers attach.
    public let drawingArea: UnsafeMutablePointer<GtkWidget>
    public weak var delegate: (any TerminalPaneDelegate)?
    /// Nil until the first allocation spawns the shell. Kept after `close()`
    /// (when every call on it is a no-op) so its last state can be read.
    public private(set) var session: AlacrittySession?
    /// The shell could not be spawned (`didFailToStart`). The pane then has
    /// no session and never will: it does not try again.
    public private(set) var hasFailedToStart = false
    /// The pane's size, padding and cell metrics; nil before the first
    /// allocation.
    public private(set) var geometry: PaneGeometry?
    public let launch: TerminalPaneLaunch
    public private(set) var isClosed = false

    /// The font cells are drawn in. Changing it rebuilds the atlas and the
    /// grid, and resizes the shell's grid to the new cell size.
    public var font: PaneFont {
        didSet {
            guard font != oldValue else { return }
            atlas.reset(font: font, scale: atlas.scale)
            updatePreeditStyle()
            geometryDidChange()
        }
    }

    /// The colours cells resolve through. The default follows the app's dark
    /// window; the owner switches it with the system's preference.
    public var palette: AlacrittyPalette {
        didSet {
            session?.setTheme(palette)
            updatePreeditStyle()
            requestRedraw(fullDamage: true)
        }
    }

    /// Checked before the encoder and the input method; see
    /// `TerminalPaneShortcut.defaults`.
    public var shortcuts: [TerminalPaneShortcut] = TerminalPaneShortcut.defaults

    // MARK: Attachment: clipboard

    /// Alt+C. A no-op until clipboard handling sets it; it would read
    /// `selectionText()` and put it on the CLIPBOARD.
    public var copyAction: @MainActor () -> Void = {}
    /// Alt+V. A no-op until clipboard handling sets it; it would read
    /// the CLIPBOARD and call `paste(_:)`, asking first when
    /// `TerminalPaste.pasteNeedsConfirmation` says so.
    public var pasteAction: @MainActor () -> Void = {}
    /// Alt+A, the Mac's ⌘A: selects the whole scrollback. A no-op until
    /// clipboard handling sets it, as the context menu's Select All is.
    public var selectAllAction: @MainActor () -> Void = {}
    /// OSC 52 copy: a program asks for this text on the clipboard. Dropped
    /// while nil.
    public var onClipboardStore: (@MainActor (String) -> Void)?
    /// OSC 52 paste: a program asks to read the clipboard. While nil every
    /// request is refused at once, so none is left open.
    public var onClipboardLoad: (@MainActor (TerminalPaneClipboardRequest) -> Void)?

    // MARK: Attachment: pointer

    /// The link to underline, or nil: `PointerAction.setHoveredLink`. Drawn
    /// as an underline on its cells, which the emulator never sees, so a
    /// change redraws every row.
    public var hoveredLink: PointerLink? {
        didSet { if hoveredLink != oldValue { requestRedraw(fullDamage: true) } }
    }
    /// The grid's vertical shift for this frame, given the snapshot's display
    /// offset: `PointerController.frameTranslationY(displayOffset:)`. Called
    /// once per drawn frame, inside the snapshot, so it must not call the
    /// session. Nil draws the grid row-aligned. A non-zero answer makes the
    /// frame fetch the row below the viewport to fill the strip it opens.
    public var frameTranslationY: (@MainActor (_ displayOffset: Int) -> CGFloat)?
    /// The viewport jumped to a row boundary by keyboard — a scroll shortcut,
    /// or typed or pasted input, which returns it to the live bottom — so a
    /// sub-row shift and any glide must be dropped:
    /// `PointerController.viewportJumped()`. Called for every write of input,
    /// so keep it cheap.
    public var onViewportJumped: (@MainActor () -> Void)?
    /// The OSC 22 pointer shape the program last asked for: a CSS cursor
    /// name `gdk_cursor_new_from_name` accepts, "text" until a program asks.
    /// The pane does not set the widget's cursor; pointer handling does,
    /// preferring the link pointer while a link is hovered.
    public internal(set) var pointerShapeName = "text"
    public var onPointerShapeChange: (@MainActor (String) -> Void)?

    // MARK: Diagnostics

    /// Every session event, after the pane has acted on it — wakeups too.
    public var eventObserver: (@MainActor (AlacrittySession.Event) -> Void)?
    /// Every drawn frame, after GTK's snapshot has finished.
    public var frameObserver: (@MainActor (TerminalPaneFrameReport) -> Void)?
    /// When set, replaces GTK's focus state for the cursor, the blink timer
    /// and focus reports: for a check that must not take the desktop's focus
    /// to see a focused pane. The input method keeps following real focus.
    public var focusOverride: Bool? {
        didSet { focusDidChange() }
    }
    /// Keeps a copy of every built frame's grid for `captureNextFrame`, so a
    /// capture of a frame held back by a synchronized update can say what it
    /// shows. Costs a copy of every cell per frame; for checks only.
    public var keepsFrameGrid = false
    public internal(set) var statistics = TerminalPaneStatistics()

    // MARK: State

    let area: UnsafeMutablePointer<GtkGLArea>
    let preeditLabel: UnsafeMutablePointer<GtkWidget>
    let inputMethod: UnsafeMutablePointer<GtkIMContext>
    let keyController: OpaquePointer
    let preeditStyle: UnsafeMutablePointer<GtkCssProvider>
    let renderer = PaneGLRenderer()
    let builder = CellInstanceBuilder()
    let imageLayout = KittyImageLayout()
    let atlas: PaneGlyphAtlas
    let localHostNames = TerminalWorkingDirectory.currentHostNames()
    private let references: [GObjectReference]
    /// The default cursor, 0 block, 1 underline, 2 beam, and whether it
    /// blinks; see `setCursorStyle(shape:blinking:)`.
    public private(set) var cursorShape: UInt8
    public private(set) var cursorBlinkingDefault: Bool

    private var isSpawnScheduled = false
    /// The window whose activity is part of focus; tracked from realize.
    private var focusWindow: UnsafeMutablePointer<GtkWindow>?
    private var focusWindowHandler: gulong = 0
    /// The window whose destruction ends the shell, and the handler that
    /// watches for it. Kept across unrealize; see `trackWindow()`.
    private var owningWindow: UnsafeMutablePointer<GtkWindow>?
    private var owningWindowHandler: gulong = 0

    // Frame state, read and written by the rendering extension.
    var needsFullRedraw = true
    /// Set by `queueRender`, cleared by `render`: whether the next frame was
    /// the pane's idea.
    var isRenderRequested = false
    /// A frame was held back or not asked for because a synchronized update
    /// was open; the retry owes it.
    var isFrameDeferred = false
    var pendingDamage = Set<Int>()
    var lastFrame: SurfaceFrame?
    var lastFrameGrid: TerminalPaneGrid?
    var synchronizedUpdateRetry: GLibTimeout?
    var captureRequests: [@MainActor (TerminalPaneCapture) -> Void] = []
    var lastScrollPosition: TerminalPaneScrollPosition?
    /// History above the live screen as of the last frame, for
    /// `pointerContext()`; a frame old at most.
    var lastScrollbackLines = 0

    // Cursor blink, as the macOS view keeps it.
    var cursorBlinking = false
    var cursorVisible = true
    var blinkTimer: GLibTimeout?

    // Focus.
    var lastReportedFocus: Bool?
    var inputMethodHasFocus = false

    // Input method.
    public internal(set) var preeditText = ""
    var lastCursorLocation: GdkRectangle?

    // Working directory, polled until the shell reports OSC 7.
    var directoryTimer: GLibTimeout?
    var usesOSCWorkingDirectory = false
    var lastReportedDirectory: TerminalWorkingDirectory?
    /// The shell's own last OSC 7, to report again when ssh ends.
    var localOSCDirectory: TerminalWorkingDirectory?
    /// The last report came from the far end of ssh. Polled, while focused,
    /// for ssh to end.
    var showsRemoteDirectory = false

    /// - Parameters:
    ///   - launch: What to run; the login shell in the home directory by
    ///     default.
    ///   - font: The bundled JetBrains Mono at 13 points by default. Register
    ///     the bundled fonts first (`PaneFontLibrary.registerBundledFonts`).
    ///   - cursorShape: The default cursor, 0 block, 1 underline, 2 beam, and
    ///     whether it blinks — the macOS settings' defaults are a blinking
    ///     block. A program's DECSCUSR choice overrides both.
    public init(
        launch: TerminalPaneLaunch = TerminalPaneLaunch(),
        font: PaneFont? = nil,
        palette: AlacrittyPalette = TerminalPalette.dark,
        cursorShape: UInt8 = 0,
        cursorBlinking: Bool = true
    ) {
        let font = font ?? PaneFont(family: "", size: PaneFont.defaultSize)
        self.launch = launch
        self.font = font
        self.palette = palette
        self.cursorShape = cursorShape
        cursorBlinkingDefault = cursorBlinking
        atlas = PaneGlyphAtlas(font: font, scale: 1)

        let areaWidget = gtk_gl_area_new()!
        area = terminal_gtk_gl_area(areaWidget)!
        drawingArea = areaWidget
        // GTK 4.6 answers 3.2 core whatever is asked; the renderer takes 3.2
        // with GL_ARB_instanced_arrays, or 3.3 where a later GTK grants it.
        gtk_gl_area_set_required_version(area, 3, 3)
        gtk_gl_area_set_has_depth_buffer(area, 0)
        // Frames are the pane's to ask for (`queueRender`). With auto-render
        // on, any redraw GTK makes of the area — a CSS state change, a
        // parent's invalidation — would rebuild and draw a whole frame for
        // nothing; off, GTK shows the last frame again. GTK still renders on
        // its own after a resize, which the pane learns of only from inside
        // that render, and realize asks for the first frame itself. Every
        // check passes with it off at scales 1 and 2, and with it on, the
        // only frames GTK drew unasked were those resizes.
        gtk_gl_area_set_auto_render(area, 0)
        gtk_widget_set_focusable(areaWidget, 1)
        gtk_widget_set_hexpand(areaWidget, 1)
        gtk_widget_set_vexpand(areaWidget, 1)

        let overlay = gtk_overlay_new()!
        widget = overlay
        gtk_overlay_set_child(terminal_gtk_overlay(overlay), areaWidget)

        // The composition overlay: an ordinary widget beside the GL area, as
        // the macOS marked-text field is a subview beside the Metal layer, so
        // it updates the moment the input method changes it — never held back
        // by a synchronized update or a frame still in flight.
        preeditLabel = gtk_label_new(nil)!
        let label = terminal_gtk_label(preeditLabel)!
        gtk_label_set_xalign(label, 0)
        gtk_label_set_single_line_mode(label, 1)
        // Only a composition wider than the pane truncates, and it loses its
        // oldest characters: the newest is the one being typed.
        gtk_label_set_ellipsize(label, PANGO_ELLIPSIZE_START)
        gtk_widget_set_halign(preeditLabel, GTK_ALIGN_FILL)
        gtk_widget_set_valign(preeditLabel, GTK_ALIGN_START)
        gtk_widget_set_can_target(preeditLabel, 0)
        gtk_widget_set_can_focus(preeditLabel, 0)
        gtk_widget_set_visible(preeditLabel, 0)
        gtk_widget_add_css_class(preeditLabel, "terminal-preedit")
        preeditStyle = gtk_css_provider_new()!
        gtk_style_context_add_provider(
            gtk_widget_get_style_context(preeditLabel), OpaquePointer(preeditStyle),
            UInt32(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION)
        )
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), preeditLabel)

        inputMethod = terminal_gtk_im_context(gtk_im_multicontext_new())!
        keyController = gtk_event_controller_key_new()!
        let focusController = gtk_event_controller_focus_new()!

        references = [
            GObjectReference(sinking: UnsafeMutableRawPointer(overlay)),
            GObjectReference(adopting: UnsafeMutableRawPointer(inputMethod)),
            GObjectReference(adopting: UnsafeMutableRawPointer(preeditStyle)),
        ]

        // Not `gtk_event_controller_key_set_im_context`: that filters every
        // key through the input method before `key-pressed`, which would leave
        // the pane no way to send Alt combinations and keypad keys ahead of
        // it. The key handler offers keys to the input method itself.
        gtk_widget_add_controller(areaWidget, keyController)
        gtk_widget_add_controller(areaWidget, focusController)

        updatePreeditStyle()
        connectSignals(focusController: focusController)
    }

    private func connectSignals(focusController: OpaquePointer) {
        // A Kitty image finished decoding, or a refused upload may be tried
        // again: the frame that uploads it. Only the images changed, so no
        // row is rebuilt.
        renderer.onImageReady = { [weak self] in self?.requestRedraw(fullDamage: false) }
        GObjectSignal.connect(area, "realize") { [weak self] in self?.realize() }
        GObjectSignal.connect(area, "unrealize") { [weak self] in self?.unrealize() }
        GObjectSignal.onRender(area) { [weak self] _ in self?.render() ?? false }
        GObjectSignal.onResize(area) { [weak self] _, _ in self?.geometryDidChange(duringSnapshot: true) }
        GObjectSignal.onNotify(area, property: "scale-factor") { [weak self] in
            self?.geometryDidChange()
        }
        // Only fires if something disposes the overlay explicitly: GTK 4
        // emits `destroy` when the last reference goes, and the pane holds
        // one. The window's own `destroy` is what normally ends the shell;
        // see `trackWindow()`.
        GObjectSignal.connect(widget, "destroy") { [weak self] in self?.close() }
        GObjectSignal.onNotify(area, property: "root") { [weak self] in self?.rootDidChange() }

        GObjectSignal.onKeyPressed(keyController) { [weak self] keyval, keycode, state in
            guard let self else { return false }
            let event = gtk_event_controller_get_current_event(
                terminal_gtk_event_controller(UnsafeMutableRawPointer(keyController))
            )
            return handleKeyPress(keyval: keyval, keycode: keycode, state: state.rawValue, event: event)
        }
        GObjectSignal.onKeyReleased(keyController) { [weak self] _, _, state in
            guard let self else { return }
            let event = gtk_event_controller_get_current_event(
                terminal_gtk_event_controller(UnsafeMutableRawPointer(keyController))
            )
            handleKeyRelease(state: state.rawValue, event: event)
        }

        // Focus moves are read back on the next main-loop turn, once GTK's
        // focus and the window's activity have both settled — the macOS
        // view does the same with AppKit's key-window notifications.
        for signal in ["enter", "leave"] {
            GObjectSignal.connect(UnsafeMutableRawPointer(focusController), signal) { [weak self] in
                DispatchQueue.main.async { self?.focusDidChange() }
            }
        }

        GObjectSignal.onCommit(inputMethod) { [weak self] text in self?.commitText(text) }
        GObjectSignal.connect(inputMethod, "preedit-changed") { [weak self] in self?.preeditDidChange() }
        GObjectSignal.connect(inputMethod, "preedit-end") { [weak self] in self?.preeditDidChange() }
        // A terminal has no surrounding text an input method could edit.
        GObjectSignal.connectReturningBool(inputMethod, "retrieve-surrounding") { false }
    }

    // MARK: - Realize

    private func realize() {
        gtk_gl_area_make_current(area)
        if let error = gtk_gl_area_get_error(area) {
            reportRenderingFailure("the GL context could not be created: \(String(cString: error.pointee.message))")
            return
        }
        do {
            try renderer.prepare()
        } catch {
            reportRenderingFailure("the renderer could not prepare: \(error)")
        }
        needsFullRedraw = true
        // A new GL context has nothing drawn in it, and with auto-render off
        // GTK draws nothing until asked.
        queueRender()
        gtk_im_context_set_client_widget(inputMethod, drawingArea)
        trackWindowActivity()
        trackWindow()
    }

    private func unrealize() {
        gtk_gl_area_make_current(area)
        if gtk_gl_area_get_error(area) == nil {
            renderer.release()
        } else {
            renderer.abandon()
        }
        gtk_im_context_set_client_widget(inputMethod, nil)
        stopTrackingWindowActivity()
    }

    /// Window activity is half of focus: a focused pane in a window that is
    /// not the active one has no keyboard and draws a hollow cursor.
    private func trackWindowActivity() {
        stopTrackingWindowActivity()
        guard let root = gtk_widget_get_root(drawingArea),
              let window = terminal_gtk_window(UnsafeMutableRawPointer(root))
        else { return }
        focusWindow = window
        focusWindowHandler = GObjectSignal.onNotify(window, property: "is-active") { [weak self] in
            DispatchQueue.main.async { self?.focusDidChange() }
        }
    }

    /// Ends the shell when the pane's window is destroyed, and tells the
    /// delegate, as for a shell that exited.
    ///
    /// GTK 4 has no explicit widget destruction: `gtk_window_destroy`
    /// unrealizes the window and drops its reference, and children are
    /// disposed only once nothing else holds them — and the pane holds its
    /// widget. So the window's `destroy` is the signal that the pane's home is
    /// gone. It is deliberately not disconnected on unrealize, which
    /// `gtk_window_destroy` performs before the window is disposed.
    ///
    /// The watch follows the pane, through its `root` (`rootDidChange`), as
    /// soon as the pane moves: put in another window, the pane watches that
    /// one; taken out of every window and kept alive — a split layout
    /// holding it between parents — it watches none, so the window it left
    /// can go, even in the same turn, without ending it.
    private func trackWindow() {
        guard let window = currentWindow(), window != owningWindow else { return }
        stopTrackingWindow()
        owningWindow = window
        owningWindowHandler = GObjectSignal.connect(window, "destroy") { [weak self] in
            guard let self else { return }
            owningWindow = nil
            owningWindowHandler = 0
            // Already reported: closed by its owner, or its shell exited —
            // which the delegate heard of then, and may well be why this
            // window is going. The delegate hears of a pane's end once.
            guard !isClosed, session?.hasExited != true else { return }
            let processAlive = session.map { !$0.isClosed && !$0.hasExited } ?? false
            close()
            delegate?.terminalPaneDidClose(self, processAlive: processAlive)
        }
    }

    private func stopTrackingWindow() {
        if let owningWindow, owningWindowHandler != 0 {
            g_signal_handler_disconnect(owningWindow, owningWindowHandler)
        }
        owningWindow = nil
        owningWindowHandler = 0
    }

    private func currentWindow() -> UnsafeMutablePointer<GtkWindow>? {
        gtk_widget_get_root(drawingArea).flatMap { terminal_gtk_window(UnsafeMutableRawPointer($0)) }
    }

    /// The pane joined or left a widget tree. In another window it watches
    /// that window at once. Out of every window, it stops watching the old
    /// one at once too — so a window destroyed in the same turn the pane was
    /// taken out of it cannot end a shell kept alive outside it — unless the
    /// pane left *because* that window is going: a window being destroyed
    /// takes its children out (`gtk_window_dispose` unparents its child)
    /// before it emits `destroy`, and that `destroy` must still end the
    /// shell. Such a window is no longer one of GTK's toplevels:
    /// `gtk_window_destroy` takes it off that list first.
    private func rootDidChange() {
        guard !isClosed else { return }
        if currentWindow() != nil {
            trackWindow()
            return
        }
        guard let owningWindow, Self.isToplevel(owningWindow) else { return }
        stopTrackingWindow()
    }

    /// Whether `window` is still on GTK's list of toplevels, which every
    /// window joins when it is made and leaves when `gtk_window_destroy`
    /// begins (gtkwindow.c, GTK 4.6).
    private static func isToplevel(_ window: UnsafeMutablePointer<GtkWindow>) -> Bool {
        guard let toplevels = gtk_window_get_toplevels() else { return false }
        for index in 0..<g_list_model_get_n_items(toplevels) {
            guard let item = g_list_model_get_item(toplevels, index) else { continue }
            // `get_item` hands over a reference; the list keeps its own.
            g_object_unref(item)
            if item == UnsafeMutableRawPointer(window) { return true }
        }
        return false
    }

    private func stopTrackingWindowActivity() {
        if let focusWindow, focusWindowHandler != 0 {
            g_signal_handler_disconnect(focusWindow, focusWindowHandler)
        }
        focusWindow = nil
        focusWindowHandler = 0
    }

    func reportRenderingFailure(_ message: String) {
        // Not a user-facing string: a pane that cannot draw is a bug report,
        // and stderr is where a Linux desktop app's log goes.
        FileHandle.standardError.write(Data("terminal: \(message)\n".utf8))
    }

    // MARK: - Geometry

    /// The geometry the widget's current size and scale give. Nil before the
    /// first allocation.
    private func measuredGeometry() -> PaneGeometry? {
        let width = gtk_widget_get_width(drawingArea)
        let height = gtk_widget_get_height(drawingArea)
        guard width > 0, height > 0 else { return nil }
        // GTK 4.6 scales by whole factors only; there is no fractional scale.
        let scale = CGFloat(max(gtk_widget_get_scale_factor(drawingArea), 1))
        return PaneGeometry(
            viewSize: CGSize(width: Int(width), height: Int(height)),
            metrics: font.cellMetrics(scale: scale)
        )
    }

    /// Brings the atlas, the grid and the shell in step with the widget.
    /// Called on resize, on a scale change, on a font change and at the start
    /// of every frame; a no-op when nothing moved, so a layout pass cannot
    /// disturb a full-screen program.
    ///
    /// `duringSnapshot`: called from GtkGLArea's `resize` or `render`, which
    /// GTK emits while snapshotting the widget tree. A frame is being drawn
    /// already, and widgets must not be resized nor owners called from there,
    /// so those parts wait for the next main-loop turn.
    func geometryDidChange(duringSnapshot: Bool = false) {
        guard !isClosed, let measured = measuredGeometry() else { return }
        // A move between monitors changes the scale, which invalidates every
        // rasterized glyph. `reset` is a no-op when nothing changed.
        atlas.reset(font: font, scale: measured.metrics.scale)
        let previous = geometry
        if measured != previous {
            geometry = measured
            // Positions are baked into the cached rows, and the padding
            // remainder changes even when the grid does not.
            needsFullRedraw = true
            let cellSizeChanged = previous?.metrics.cellWidth != measured.metrics.cellWidth
                || previous?.metrics.cellHeight != measured.metrics.cellHeight
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                updatePreeditOverlay()
                guard cellSizeChanged else { return }
                let size = CGSize(width: measured.metrics.cellWidth, height: measured.metrics.cellHeight)
                delegate?.terminalPane(self, didChangeCellSize: size)
            }
            if !duringSnapshot { queueRender() }
        }
        if let session {
            session.resize(to: gridSize(measured), cell: cellSize(measured))
        } else {
            scheduleSpawn()
        }
    }

    private func gridSize(_ geometry: PaneGeometry) -> AlacrittyGridSize {
        AlacrittyGridSize(columns: geometry.columns, rows: geometry.rows)
    }

    /// One cell in device pixels: what the bridge answers CSI 14 t and sizes
    /// Kitty images with.
    private func cellSize(_ geometry: PaneGeometry) -> AlacrittyCellSize {
        let metrics = geometry.metrics
        return AlacrittyCellSize(
            width: Int((metrics.cellWidth * metrics.scale).rounded()),
            height: Int((metrics.cellHeight * metrics.scale).rounded())
        )
    }

    // MARK: - Cursor

    /// Changes the default cursor — what the settings' cursor shape and blink
    /// choose. A running shell takes it at once; a pane whose shell has not
    /// started yet starts it with this one. A program's DECSCUSR choice still
    /// overrides it, as the bridge keeps the two apart.
    public func setCursorStyle(shape: UInt8, blinking: Bool) {
        cursorShape = shape
        cursorBlinkingDefault = blinking
        guard let session, !isClosed else { return }
        session.setCursorStyle(shape: shape, blinking: blinking)
        requestRedraw(fullDamage: true)
    }

    // MARK: - Spawn and close

    /// Starts the shell now, at `grid`, without waiting for the first size
    /// allocation: for a terminal that has to run while it is not on screen,
    /// such as a restored session in a tab not shown, whose agent must
    /// resume. Needs no GL and sets no `geometry`; the cell size the shell is
    /// told is the font's at scale 1. The first real allocation then resizes
    /// the grid to the widget, as for any pane. A no-op once the shell has
    /// started, and after `close()`.
    public func startShell(grid: AlacrittyGridSize = AlacrittyGridSize(columns: 80, rows: 24)) {
        guard session == nil, !isClosed else { return }
        let metrics = font.cellMetrics(scale: 1)
        spawn(grid: grid, cell: AlacrittyCellSize(
            width: Int(metrics.cellWidth.rounded()), height: Int(metrics.cellHeight.rounded())
        ))
    }

    /// The first allocation arrives inside GTK's snapshot of the area, which
    /// is no place to fork a shell; it starts on the next main-loop turn.
    private func scheduleSpawn() {
        guard session == nil, !isSpawnScheduled, !isClosed else { return }
        isSpawnScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let geometry else { return }
            spawn(grid: gridSize(geometry), cell: cellSize(geometry))
        }
    }

    private func spawn(grid: AlacrittyGridSize, cell: AlacrittyCellSize) {
        guard session == nil, !isClosed, !hasFailedToStart else { return }
        do {
            let session = try AlacrittySession(
                launch: TerminalLaunchScript.alacrittyLaunch(for: launch),
                grid: grid,
                cell: cell,
                palette: palette,
                cursorShape: cursorShape,
                cursorBlinking: cursorBlinkingDefault
            )
            self.session = session
            session.onEvent = { [weak self] event in self?.handle(event) }
            needsFullRedraw = true
            queueRender()
            focusDidChange()
        } catch {
            hasFailedToStart = true
            delegate?.terminalPane(self, didFailToStart: error)
        }
    }

    /// Ends the shell: the shell and the foreground job are hung up, and
    /// killed 120 ms later if they ignored it (`TerminalJobTeardown`); the
    /// bridge stops its PTY thread, which closes the PTY, then reaps the
    /// shell. Background jobs are the shell's to hang up. Idempotent. Called
    /// when `widget` is destroyed; call it earlier to end the shell while the
    /// widget lives on. The pane's Kitty image textures are deleted then too,
    /// and its image decodes dropped.
    ///
    /// The delegate's contract: `terminalPaneDidClose` reports an end the
    /// owner did not ask for — the shell exiting, or the pane's window being
    /// destroyed — exactly once, and is never called for a `close()` the
    /// owner made itself, whose end it already knows of. After `close()` the
    /// session is closed and unregistered, so the bridge's exit event for
    /// the shell never arrives, and a later window `destroy` finds the pane
    /// closed and reports nothing. An owner that tears down on
    /// `terminalPaneDidClose` must therefore tear down after its own
    /// `close()` as well.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        blinkTimer?.cancel()
        blinkTimer = nil
        directoryTimer?.cancel()
        directoryTimer = nil
        synchronizedUpdateRetry?.cancel()
        synchronizedUpdateRetry = nil
        stopTrackingWindowActivity()
        // Read before the session closes, which forgets both pids. A shell
        // that already exited has nothing left to signal, and no foreground
        // pid means the bridge has closed the PTY on the shell's exit, which
        // the main queue has yet to hear of. The shell leads the session the
        // PTY was opened in, so its pid is that session's id.
        if let session, !session.isClosed, !session.hasExited,
           let shell = session.childPID, let foreground = session.foregroundPID {
            TerminalJobTeardown.hangUp([shell, foreground], inSession: shell)
        }
        session?.close()
        releaseImages()
    }

    /// A closed pane draws no images again, but its widget — and its GL
    /// context — can stay a long while, a dead pane's tab left open; its
    /// textures must not hold the process's image budget all that time, nor
    /// its decodes run on. Unrealized, the renderer has released them all.
    private func releaseImages() {
        imageLayout.removeAll()
        guard renderer.isPrepared, gtk_widget_get_realized(drawingArea) != 0 else { return }
        gtk_gl_area_make_current(area)
        if gtk_gl_area_get_error(area) == nil {
            renderer.releaseImages()
        } else {
            renderer.abandon()
        }
    }

    /// Sends the SIGKILLs that panes closed in the last 120 ms still owe
    /// their jobs, each when its grace period ends, and returns once they
    /// have gone — at once when none is owed, and never later than the grace
    /// period plus a bounded wait. Call it on the way out of the process,
    /// after the last window has gone: the kill runs on a timer that would
    /// otherwise end with the process, leaving a job that ignored SIGHUP
    /// running.
    public static func finishClosing() {
        TerminalJobTeardown.finishPendingKills()
    }

    // MARK: - Redraw

    /// Asks for a frame. `fullDamage` rebuilds every row, for changes the
    /// emulator never sees and so never reports: a selection, a hovered link,
    /// a palette. Without it the frame rebuilds only what the emulator
    /// damaged, which is right for a sub-row scroll shift.
    public func requestRedraw(fullDamage: Bool) {
        if fullDamage { needsFullRedraw = true }
        guard !isClosed else { return }
        queueRender()
    }

    /// Every frame the pane asks for goes through here.
    func queueRender() {
        isRenderRequested = true
        gtk_gl_area_queue_render(area)
    }

    /// What `PointerController.handle` needs about the emulator, read fresh:
    /// the mode, the geometry and the display offset. The scrollback length
    /// is the last frame's, which is never more than a frame old.
    public func pointerContext() -> PointerContext? {
        guard let session, !session.isClosed, let geometry else { return nil }
        return PointerContext(
            mode: PointerTerminalMode(rawValue: session.mode),
            geometry: geometry,
            displayOffset: session.displayOffset,
            scrollbackLines: lastScrollbackLines
        )
    }

    /// `PointerController`'s `linkAt`: the link under a viewport cell.
    public func link(at cell: PointerCell) -> PointerLink? {
        guard let hit = session?.url(atLine: cell.line, column: cell.column) else { return nil }
        return PointerLink(
            value: hit.value, startLine: hit.startLine, startColumn: hit.startColumn,
            endLine: hit.endLine, endColumn: hit.endColumn
        )
    }
}

/// Counters for checks and diagnostics.
public struct TerminalPaneStatistics: Sendable {
    /// Frames drawn, including ones held back by a synchronized update.
    public var framesDrawn = 0
    /// Frames that redrew the previous frame because a synchronized update
    /// was still open.
    public var framesHeldForSynchronizedUpdate = 0
    /// Wakeups whose damage was empty, so no frame was asked for.
    public var wakeupsWithoutDamage = 0
    /// Synchronized-update retries that ran.
    public var synchronizedUpdateRetries = 0
    /// Frames GTK drew of its own accord — after a resize, which the pane
    /// hears of only inside the render — without the pane asking. Included
    /// in `framesDrawn`.
    public var framesDrawnUnrequested = 0
}

/// Owns one GObject reference and gives it back when it goes. Nonisolated so
/// its deinit — which runs wherever the pane's last reference is dropped,
/// in practice the main thread — needs no actor hop.
private nonisolated final class GObjectReference: @unchecked Sendable {
    private let object: UnsafeMutableRawPointer

    /// Takes the floating reference a new widget starts with, or a new
    /// reference if something already sank it.
    init(sinking object: UnsafeMutableRawPointer) {
        self.object = object
        g_object_ref_sink(object)
    }

    /// Takes over the reference the caller already owns.
    init(adopting object: UnsafeMutableRawPointer) {
        self.object = object
    }

    deinit {
        g_object_unref(object)
    }
}
