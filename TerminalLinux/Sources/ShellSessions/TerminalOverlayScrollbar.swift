//
//  TerminalOverlayScrollbar.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import TerminalPane

/// The overlay scrollbar over a terminal pane: `OverlayScrollbarModel` drawn
/// on a canvas along the pane's right edge, the Linux counterpart of the
/// macOS `OverlayScrollbarView` that `TerminalSession` owns and
/// `TerminalHostView` places.
///
/// Pointer: the canvas itself never takes an event. Two controllers on
/// `host` — the surface's overlay, an ancestor of the pane — look at each
/// event on its way down to the pane, in the capture phase, and take only
/// what is the bar's:
/// - a primary-button press in the 14-point strip along the pane's right
///   edge, full height, while the bar is shown (from scroll activity until
///   it starts to fade, and for as long as the pointer is on it) and drawn
///   at a quarter of its opacity or more (`pointerOpacity`), when the
///   pane's grid is what is under the pointer there — not the find bar. The
///   drag gesture claims it, and GTK then stops that press and every motion
///   and release up to the end of the drag at the gesture: the pane sees
///   none of them (the shell check's "the pane never sees it").
/// - nothing else: hover is only watched, never consumed, and every press
///   outside the strip, every press while the bar is faded out, every other
///   button and every wheel scroll reach the pane as before — a selection
///   that starts there and is dragged into the strip included.
///
/// Timers: the idle fade (1.1 s) is a GLib timeout, the fades are frame-clock
/// ticks; `close()` stops both, and both hold the bar weakly.
public final class TerminalOverlayScrollbar {
    let canvas: PaneOverlayCanvas
    public private(set) var model = OverlayScrollbarModel()
    /// The thumb's opacity as drawn, 0 when faded out.
    public private(set) var opacity = 0.0
    /// Called with the position, 0…1, to scroll to while the user drags.
    var onScroll: (@MainActor (Double) -> Void)?
    /// The thumb's colour: the pane's foreground, as macOS fills the label
    /// colour, which is the appearance's text colour.
    var color = GdkRGBA(red: 1, green: 1, blue: 1, alpha: 1) {
        didSet { canvas.redraw() }
    }

    private let host: UnsafeMutablePointer<GtkWidget>
    private let grid: UnsafeMutablePointer<GtkWidget>
    private var controllers: [OpaquePointer] = []
    private var fade: OverlayFade?
    private var fadeTimer: GLibTimeout?
    /// Where the drag started, in the grid's coordinates.
    private var dragStartY = 0.0
    private var isClosed = false

    /// - Parameters:
    ///   - host: the overlay the canvas is added to, whose controllers see
    ///     the pane's events first.
    ///   - grid: the pane's drawing area, whose coordinates the strip is
    ///     measured in.
    init(host: UnsafeMutablePointer<GtkWidget>, grid: UnsafeMutablePointer<GtkWidget>) {
        self.host = host
        self.grid = grid
        canvas = PaneOverlayCanvas()
        canvas.onDraw = { [weak self] cairo, _, height in self?.draw(cairo, height: height) }
        gtk_widget_set_halign(canvas.widget, GTK_ALIGN_END)
        gtk_widget_set_valign(canvas.widget, GTK_ALIGN_FILL)
        gtk_widget_set_size_request(canvas.widget, Int32(OverlayScrollbarModel.stripWidth), -1)
        canvas.onMap = { [weak self] in self?.finishFade() }
        attachControllers()
    }

    /// Stops the timer and the ticks and takes the controllers off `host`.
    /// Idempotent.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        fadeTimer?.cancel()
        fadeTimer = nil
        canvas.stopTicking()
        for controller in controllers { gtk_widget_remove_controller(host, controller) }
        controllers.removeAll()
        _ = model.update(position: model.position, proportion: model.proportion, active: false)
        opacity = 0
        canvas.redraw()
    }

    // MARK: - State pushed from the pane

    func update(_ position: TerminalPaneScrollPosition) {
        guard !isClosed else { return }
        let scrollable = position.totalRows > position.viewportRows && position.viewportRows > 0
        let fraction = scrollable
            ? Double(position.topRow) / Double(position.totalRows - position.viewportRows) : 1
        let proportion = position.totalRows > 0 ? Double(position.viewportRows) / Double(position.totalRows) : 1
        switch model.update(position: fraction, proportion: proportion, active: scrollable) {
        case .none:
            break
        case .hide:
            fadeTimer?.cancel()
            fadeTimer = nil
            animateOpacity(to: 0, duration: 0)
        case .reveal:
            reveal()
        }
    }

    // MARK: - Visibility

    private func reveal() {
        model.reveal()
        fadeTimer?.cancel()
        fadeTimer = nil
        // Streaming output reports on every frame; a fade-in already under
        // way is left to finish rather than restarted each time.
        if fade?.to == 1 {
            return scheduleFade()
        } else if opacity < 1 {
            animateOpacity(to: 1, duration: OverlayScrollbarModel.revealDuration)
        } else {
            canvas.redraw()
        }
        scheduleFade()
    }

    private func scheduleFade() {
        fadeTimer?.cancel()
        fadeTimer = nil
        guard model.wantsFadeTimer else { return }
        fadeTimer = GLibTimeout.once(after: UInt32(OverlayScrollbarModel.fadeDelay * 1000)) { [weak self] in
            guard let self else { return }
            fadeTimer = nil
            guard model.fadeOut() else { return }
            animateOpacity(to: 0, duration: OverlayScrollbarModel.fadeDuration)
        }
    }

    /// Fades the thumb to `target` on the canvas's frame clock. Unmapped,
    /// or with no duration, it lands there at once: nothing would show the
    /// frames between.
    private func animateOpacity(to target: Double, duration: Double) {
        guard duration > 0, canvas.isMapped, opacity != target else {
            fade = nil
            canvas.stopTicking()
            opacity = target
            canvas.redraw()
            return
        }
        fade = OverlayFade(from: opacity, to: target, start: PaneOverlayCanvas.now, duration: duration)
        canvas.startTicking { [weak self] time in
            guard let self, let fade else { return false }
            opacity = fade.value(at: time)
            canvas.redraw()
            guard fade.isFinished(at: time) else { return true }
            opacity = fade.to
            self.fade = nil
            return false
        }
    }

    /// The canvas was unmapped mid-fade, which stopped its ticks: land where
    /// the fade was going.
    private func finishFade() {
        guard let fade else { return }
        self.fade = nil
        opacity = fade.to
        canvas.redraw()
    }

    // MARK: - Drawing

    private func draw(_ cairo: OpaquePointer, height: Double) {
        guard model.isActive, opacity > 0.001 else { return }
        OverlayPaint.setColor(cairo, color, alpha: model.thumbAlpha * opacity)
        OverlayPaint.capsule(cairo, model.thumbRect(height: height))
    }

    // MARK: - Pointer

    private func attachControllers() {
        let drag = gtk_gesture_drag_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(drag)), 1)
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-begin") { [weak self] x, y in
            self?.dragBegan(drag, at: CGPoint(x: x, y: y))
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-update") { [weak self] _, offsetY in
            self?.dragMoved(offsetY: offsetY)
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-end") { [weak self] _, _ in
            self?.dragEnded()
        }
        GObjectSignal.onObject(UnsafeMutableRawPointer(drag), "cancel") { [weak self] _ in
            self?.dragEnded()
        }

        let motion = gtk_event_controller_motion_new()!
        GObjectSignal.onPoint(UnsafeMutableRawPointer(motion), "enter") { [weak self] x, y in
            self?.pointerMoved(to: CGPoint(x: x, y: y))
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(motion), "motion") { [weak self] x, y in
            self?.pointerMoved(to: CGPoint(x: x, y: y))
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(motion), "leave") { [weak self] in
            self?.pointerMoved(to: nil)
        }

        for controller in [drag, motion] {
            gtk_event_controller_set_propagation_phase(
                terminal_gtk_event_controller(UnsafeMutableRawPointer(controller)), GTK_PHASE_CAPTURE
            )
            gtk_widget_add_controller(host, controller)
            controllers.append(controller)
        }
    }

    /// `point`, in `host`'s coordinates, in the grid's.
    private func gridPoint(_ point: CGPoint) -> CGPoint? {
        var x = 0.0
        var y = 0.0
        guard gtk_widget_translate_coordinates(host, grid, point.x, point.y, &x, &y) != 0 else { return nil }
        return CGPoint(x: x, y: y)
    }

    private var gridSize: (width: Double, height: Double) {
        (Double(gtk_widget_get_width(grid)), Double(gtk_widget_get_height(grid)))
    }

    /// Whether the bar takes the pointer at `point` in the grid, which is
    /// `hostPoint` in `host`: the model's strip, at the opacity drawn now,
    /// with the grid itself under the pointer there.
    private func takesPointer(at point: CGPoint, hostPoint: CGPoint) -> Bool {
        let size = gridSize
        guard model.takesPointer(at: point, paneWidth: size.width, paneHeight: size.height, opacity: opacity)
        else { return false }
        // The find bar sits over the top of the strip; a press there is its.
        return gtk_widget_pick(host, hostPoint.x, hostPoint.y, GTK_PICK_DEFAULT) == grid
    }

    private func dragBegan(_ drag: OpaquePointer, at point: CGPoint) {
        let gesture = terminal_gtk_gesture(UnsafeMutableRawPointer(drag))
        guard !isClosed, let local = gridPoint(point), takesPointer(at: local, hostPoint: point) else {
            // Not the bar's: the press goes on down to the pane untouched.
            gtk_gesture_set_state(gesture, GTK_EVENT_SEQUENCE_DENIED)
            return
        }
        gtk_gesture_set_state(gesture, GTK_EVENT_SEQUENCE_CLAIMED)
        dragStartY = local.y
        fadeTimer?.cancel()
        fadeTimer = nil
        if let position = model.press(atY: local.y, height: gridSize.height) {
            onScroll?(position)
        }
        canvas.redraw()
    }

    private func dragMoved(offsetY: Double) {
        guard model.isDragging else { return }
        if let position = model.drag(toY: dragStartY + offsetY, height: gridSize.height) {
            onScroll?(position)
        }
        canvas.redraw()
    }

    private func dragEnded() {
        guard model.isDragging else { return }
        model.release()
        canvas.redraw()
        scheduleFade()
    }

    /// Hover widens the thumb and holds off the fade; leaving the strip lets
    /// the fade start again.
    private func pointerMoved(to point: CGPoint?) {
        guard !isClosed else { return }
        var inStrip = false
        if let point, let local = gridPoint(point) {
            let size = gridSize
            inStrip = local.x >= size.width - OverlayScrollbarModel.stripWidth && local.x <= size.width
                && local.y >= 0 && local.y <= size.height
                && gtk_widget_pick(host, point.x, point.y, GTK_PICK_DEFAULT) == grid
        }
        guard model.pointerMoved(inStrip: inStrip) else { return }
        canvas.redraw()
        if model.isHovering {
            fadeTimer?.cancel()
            fadeTimer = nil
        } else if model.isShown {
            scheduleFade()
        }
    }

    // MARK: - Checks

    /// The idle timer is set: the bar will fade unless something holds it.
    public var hasFadeTimer: Bool { fadeTimer?.isActive ?? false }
    /// A fade is running on the frame clock.
    public var isAnimating: Bool { canvas.isTicking }

    /// The thumb as drawn, in the grid's coordinates; nil while faded out or
    /// with nothing to scroll.
    public var thumbFrame: CGRect? {
        guard model.isActive, opacity > 0.001 else { return nil }
        let size = gridSize
        return model.thumbRect(height: size.height)
            .offsetBy(dx: size.width - OverlayScrollbarModel.stripWidth, dy: 0)
    }
}
