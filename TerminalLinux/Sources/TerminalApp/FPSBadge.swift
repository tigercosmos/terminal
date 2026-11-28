//
//  FPSBadge.swift
//  TerminalLinux
//
//  `FPSCounter` of terminal/FPSCounter.swift and `FPSBadge` of
//  terminal/SidebarView.swift at c8401e4.
//

import CGtk
import GtkInterop
import WorkspaceModel

/// The debug frames-per-second readout, "60 fps", at the start of the
/// header beside the sidebar toggle — where macOS puts it, in the sidebar's
/// header strip before its toggle. Shown while `workspace.isFPSCounterVisible`,
/// which the palette's Show/Hide FPS Counter flips through the hook this
/// installs; hidden at every launch.
///
/// It counts the window's frame clock as macOS counts `CADisplayLink`
/// callbacks: how often the window can present a new frame, the interface's
/// real redraw cadence. One `GdkFrameClock` drives every widget of a
/// window, the focused pane's drawing included, so the badge's own tick
/// callback sees exactly the frames the pane gets; a main loop too busy to
/// keep up shows as a lower number.
///
/// A tick callback keeps the clock running every frame while it is attached,
/// so it is attached only while the badge shows and the window is active —
/// as macOS pauses the link while the app is inactive, so a backgrounded
/// window's rate never shows as a bogus low FPS. Hidden, the badge has no
/// callback, no timer and nothing to redraw: it costs nothing.
///
/// Ownership: the main window keeps this; the header owns the label. The
/// callback holds this weakly.
///
/// Threading: main actor.
package final class FPSBadge {
    package let widget: UnsafeMutablePointer<GtkWidget>
    /// The last full second's rate; 0 while paused.
    package private(set) var fps = 0
    /// Whether the tick callback is attached.
    package var isCounting: Bool { tickID != 0 }

    private let workspace: Workspace
    private let window: UnsafeMutablePointer<GtkWindow>
    private var tickID: guint = 0
    private var framesInWindow = 0
    /// The frame time (`gdk_frame_clock_get_frame_time`, microseconds) the
    /// current one-second window began at; nil before its first frame.
    private var windowStart: Int64?

    init(workspace: Workspace, window: UnsafeMutablePointer<GtkWindow>) {
        self.workspace = workspace
        self.window = window
        widget = Widgets.label(AppText.framesPerSecond(0), classes: [AppStyle.fpsBadge])
        gtk_widget_set_valign(widget, GTK_ALIGN_CENTER)
        gtk_widget_set_visible(widget, 0)

        workspace.setHook({ $0.isFPSCounterVisible.toggle() }, for: .toggleFPSCounter)
        workspace.$isFPSCounterVisible.bind(owner: widget) { [weak self] visible in
            // Before the value is stored (`sink`): `visible` is the new one.
            self?.update(visible: visible)
        }
        GObjectSignal.onNotify(terminal_gtk_widget(window), property: "is-active") { [weak self] in
            guard let self else { return }
            update(visible: workspace.isFPSCounterVisible)
        }
    }

    private func update(visible: Bool) {
        gtk_widget_set_visible(widget, visible ? 1 : 0)
        let counts = visible && gtk_window_is_active(window) != 0
        if counts, tickID == 0 {
            start()
        } else if !counts, tickID != 0 {
            stop()
        }
    }

    private func start() {
        framesInWindow = 0
        windowStart = nil
        let box = Unmanaged.passRetained(FPSBadgeTick(self)).toOpaque()
        tickID = gtk_widget_add_tick_callback(widget, fpsBadgeTickThunk, box, fpsBadgeTickRelease)
    }

    private func stop() {
        gtk_widget_remove_tick_callback(widget, tickID)
        tickID = 0
        show(0)
    }

    /// One frame of the clock: a rate once a whole second has gone by, and
    /// a fresh window after it.
    fileprivate func tick(frameTime: Int64) {
        guard let start = windowStart else {
            windowStart = frameTime
            return
        }
        framesInWindow += 1
        let elapsed = Double(frameTime - start) / 1_000_000
        guard elapsed >= 1 else { return }
        show(Int((Double(framesInWindow) / elapsed).rounded()))
        framesInWindow = 0
        windowStart = frameTime
    }

    private func show(_ rate: Int) {
        guard rate != fps else { return }
        fps = rate
        gtk_label_set_text(terminal_gtk_label(widget), AppText.framesPerSecond(rate))
    }
}

/// What the tick callback holds: the badge, weakly, so a callback GTK has
/// not yet released never keeps it alive.
private final class FPSBadgeTick {
    weak var badge: FPSBadge?

    init(_ badge: FPSBadge) {
        self.badge = badge
    }
}

/// `GtkTickCallback`, on the main loop. Returns `G_SOURCE_CONTINUE`; the
/// badge removes the callback itself.
private nonisolated func fpsBadgeTickThunk(
    _ widget: UnsafeMutablePointer<GtkWidget>?, _ clock: OpaquePointer?, _ data: gpointer?
) -> gboolean {
    guard let clock, let data else { return 0 }
    MainActor.assumeIsolated {
        Unmanaged<FPSBadgeTick>.fromOpaque(data).takeUnretainedValue().badge?
            .tick(frameTime: Int64(gdk_frame_clock_get_frame_time(clock)))
    }
    return 1
}

/// The tick callback's `GDestroyNotify`.
private nonisolated func fpsBadgeTickRelease(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<FPSBadgeTick>.fromOpaque(data).release()
}
