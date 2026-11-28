//
//  PaneOverlayCanvas.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop

/// A `GtkDrawingArea` over a terminal pane, drawn with Cairo by a Swift
/// closure and animated on its frame clock: what the overlay scrollbar and
/// the progress bar are drawn on, as their macOS counterparts are layers over
/// the terminal view.
///
/// The canvas never takes the pointer or the keyboard (`can-target` and
/// `focusable` off): GTK picks the pane under it for every event, so the
/// canvas cannot steal a click, a selection or a mouse report. Whatever the
/// pointer does to a bar is decided by a controller on an ancestor, which
/// sees the event on its way down to the pane.
///
/// Animation runs on a tick callback only while one is wanted and the canvas
/// is mapped: unmapping it — its tab hidden, its window closed — stops the
/// ticks, and `onMap` tells the owner to start them again if it still needs
/// them. The tick callback holds its owner weakly, so it cannot keep the
/// canvas alive, and stops at the first frame after the owner is gone.
///
/// Ownership: the canvas holds its own reference on `widget`, so it can be
/// unparented and the canvas still drawn into later.
final class PaneOverlayCanvas {
    typealias Draw = @MainActor (_ cairo: OpaquePointer, _ width: Double, _ height: Double) -> Void
    /// The frame time, in seconds on the monotonic clock; return false to stop.
    typealias Tick = @MainActor (_ frameTime: Double) -> Bool

    let widget: UnsafeMutablePointer<GtkWidget>
    /// Draws the canvas, `width` × `height` points; nothing while nil.
    var onDraw: Draw? {
        get { drawBox.draw }
        set { drawBox.draw = newValue }
    }
    /// The canvas was mapped again; restart any animation it still needs.
    var onMap: (@MainActor () -> Void)?

    private let reference: WidgetReference
    private let drawBox = DrawBox()
    private var tickBox: TickBox?
    private var tickID: guint = 0

    init() {
        let widget = gtk_drawing_area_new()!
        self.widget = widget
        reference = WidgetReference(sinking: widget)
        gtk_widget_set_can_target(widget, 0)
        gtk_widget_set_can_focus(widget, 0)
        gtk_widget_set_focusable(widget, 0)
        // `GtkDrawingArea` is a plain struct over `GtkWidget` in GTK 4.6; the
        // cast is the C macro's, without its runtime check.
        let area = UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GtkDrawingArea.self)
        gtk_drawing_area_set_draw_func(
            area, canvasDrawThunk, Unmanaged.passRetained(drawBox).toOpaque(), releaseCanvasBox
        )
        GObjectSignal.connect(widget, "map") { [weak self] in self?.onMap?() }
        GObjectSignal.connect(widget, "unmap") { [weak self] in self?.stopTicking() }
    }

    var isMapped: Bool { gtk_widget_get_mapped(widget) != 0 }

    /// Now, on the clock frame times are measured on.
    static var now: Double { Double(g_get_monotonic_time()) / 1_000_000 }

    func redraw() {
        gtk_widget_queue_draw(widget)
    }

    // MARK: - Ticks

    var isTicking: Bool { tickBox.map { !$0.isFinished } ?? false }

    /// Calls `tick` once per frame until it returns false or `stopTicking()`;
    /// replaces any tick already running. A no-op while unmapped, where no
    /// frame would be drawn to show it.
    func startTicking(_ tick: @escaping Tick) {
        stopTicking()
        guard isMapped else { return }
        let box = TickBox(tick)
        tickBox = box
        tickID = gtk_widget_add_tick_callback(
            widget, canvasTickThunk, Unmanaged.passRetained(box).toOpaque(), releaseCanvasBox
        )
    }

    func stopTicking() {
        guard let tickBox else { return }
        self.tickBox = nil
        guard !tickBox.isFinished else { return }
        tickBox.isFinished = true
        gtk_widget_remove_tick_callback(widget, tickID)
    }
}

/// Shared by the canvas, which sets the closure, and GTK, which holds it
/// until the widget is finalized.
private final class DrawBox {
    var draw: PaneOverlayCanvas.Draw?
}

private final class TickBox {
    let tick: PaneOverlayCanvas.Tick
    /// Set once GTK has dropped the callback, so it is never removed twice.
    var isFinished = false

    init(_ tick: @escaping PaneOverlayCanvas.Tick) {
        self.tick = tick
    }
}

private nonisolated func canvasDrawThunk(
    _ area: UnsafeMutablePointer<GtkDrawingArea>?, _ cairo: OpaquePointer?,
    _ width: Int32, _ height: Int32, _ data: gpointer?
) {
    MainActor.assumeIsolated {
        guard let cairo, let data else { return }
        Unmanaged<DrawBox>.fromOpaque(data).takeUnretainedValue().draw?(cairo, Double(width), Double(height))
    }
}

private nonisolated func canvasTickThunk(
    _ widget: UnsafeMutablePointer<GtkWidget>?, _ clock: OpaquePointer?, _ data: gpointer?
) -> gboolean {
    MainActor.assumeIsolated {
        let box = Unmanaged<TickBox>.fromOpaque(data!).takeUnretainedValue()
        guard !box.isFinished, let clock else { return 0 }
        let keepsTicking = box.tick(Double(gdk_frame_clock_get_frame_time(clock)) / 1_000_000)
        // The tick may have stopped itself through `stopTicking()`, which
        // already removed the callback.
        if !keepsTicking { box.isFinished = true }
        return keepsTicking && !box.isFinished ? 1 : 0
    }
}

private nonisolated func releaseCanvasBox(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}

// MARK: - Cairo

/// The few Cairo shapes the bars are made of.
enum OverlayPaint {
    /// A rectangle with fully rounded ends along its long side: the
    /// scrollbar thumb, `NSBezierPath(roundedRect:xRadius:yRadius:)` with
    /// half its width as the radius.
    static func capsule(_ cairo: OpaquePointer, _ rect: CGRect) {
        let radius = min(rect.width, rect.height) / 2
        guard radius > 0 else { return }
        cairo_new_sub_path(cairo)
        cairo_arc(cairo, rect.maxX - radius, rect.minY + radius, radius, -Double.pi / 2, 0)
        cairo_arc(cairo, rect.maxX - radius, rect.maxY - radius, radius, 0, Double.pi / 2)
        cairo_arc(cairo, rect.minX + radius, rect.maxY - radius, radius, Double.pi / 2, Double.pi)
        cairo_arc(cairo, rect.minX + radius, rect.minY + radius, radius, Double.pi, 3 * Double.pi / 2)
        cairo_close_path(cairo)
        cairo_fill(cairo)
    }

    static func fill(_ cairo: OpaquePointer, _ rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        cairo_rectangle(cairo, rect.minX, rect.minY, rect.width, rect.height)
        cairo_fill(cairo)
    }

    static func setColor(_ cairo: OpaquePointer, _ color: GdkRGBA, alpha: Double) {
        cairo_set_source_rgba(
            cairo, Double(color.red), Double(color.green), Double(color.blue), Double(color.alpha) * alpha
        )
    }
}
