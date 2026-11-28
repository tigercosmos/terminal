//
//  DiffScroll.swift
//  TerminalLinux
//
//  The vertical half of terminal/CompareDiffView.swift's
//  `CompareColumnsCoordinator` scroll mirroring at c8401e4.
//

import CGtk
import Foundation
import GtkInterop

/// Keeps the two columns' vertical adjustments at one value, so a scrollbar
/// drag, a wheel or a kinetic swipe in either moves both.
///
/// The columns once shared one `GtkAdjustment`, which needed no code at all
/// but broke GTK's frame: a text view validating its lines while it is drawn
/// reconfigures its adjustment, and the other column's scrolled window then
/// queued a new allocation in the middle of the paint ("Trying to snapshot
/// GtkOverlay without a current allocation"). With an adjustment each, a
/// value change is copied across at once — scrolling, which happens in event
/// handling or the frame clock's update phase, moves both columns in the
/// same frame — except during the paint phase, where it waits for the frame
/// to end and then lands. Copying the value the other already has emits
/// nothing, so the two never echo each other.
///
/// Ownership: the surface owns this. It holds a reference on each
/// adjustment, and disconnects from them and from the frame clock in
/// `stop()`, which the surface calls when it closes.
///
/// Threading: main actor.
final class DiffScroll {
    let left: UnsafeMutablePointer<GtkAdjustment>
    let right: UnsafeMutablePointer<GtkAdjustment>
    private var handlers: [(UnsafeMutableRawPointer, gulong)] = []
    private var clockHandlers: [gulong] = []
    private var clock: OpaquePointer?
    /// Between the frame clock's layout and the end of its paint.
    private var isPainting = false
    /// The adjustment whose value waits for the paint to end.
    private var pending: UnsafeMutablePointer<GtkAdjustment>?
    private var isCopying = false

    init(left: UnsafeMutablePointer<GtkAdjustment>, right: UnsafeMutablePointer<GtkAdjustment>) {
        self.left = left
        self.right = right
        for adjustment in [left, right] {
            g_object_ref(UnsafeMutableRawPointer(adjustment))
            let instance = UnsafeMutableRawPointer(adjustment)
            handlers.append((instance, GObjectSignal.connect(instance, "value-changed") { [weak self] in
                self?.moved(adjustment)
            }))
        }
    }

    deinit {
        MainActor.assumeIsolated { stop() }
        g_object_unref(UnsafeMutableRawPointer(left))
        g_object_unref(UnsafeMutableRawPointer(right))
    }

    func stop() {
        detachClock()
        for (instance, handler) in handlers { g_signal_handler_disconnect(instance, handler) }
        handlers = []
        pending = nil
    }

    /// Follows the frame clock of the window `widget` is in; call on
    /// realize. Until then every change is copied at once.
    func attachClock(of widget: UnsafeMutablePointer<GtkWidget>) {
        detachClock()
        guard let frameClock = gtk_widget_get_frame_clock(widget) else { return }
        clock = frameClock
        g_object_ref(UnsafeMutableRawPointer(frameClock))
        let instance = UnsafeMutableRawPointer(frameClock)
        // GTK's own layout handler was connected when the window was
        // realized, before this one: by the time this runs, the frame is
        // laid out and the paint is next.
        clockHandlers.append(GObjectSignal.connect(instance, "layout") { [weak self] in self?.isPainting = true })
        clockHandlers.append(GObjectSignal.connect(instance, "after-paint") { [weak self] in
            guard let self else { return }
            isPainting = false
            if let source = pending {
                pending = nil
                copy(from: source)
            }
        })
    }

    func detachClock() {
        if let clock {
            for handler in clockHandlers { g_signal_handler_disconnect(UnsafeMutableRawPointer(clock), handler) }
            g_object_unref(UnsafeMutableRawPointer(clock))
        }
        clock = nil
        clockHandlers = []
        isPainting = false
    }

    private func moved(_ adjustment: UnsafeMutablePointer<GtkAdjustment>) {
        guard !isCopying else { return }
        if isPainting {
            // The latest move wins; the frame's end copies it.
            pending = adjustment
        } else {
            copy(from: adjustment)
        }
    }

    private func copy(from source: UnsafeMutablePointer<GtkAdjustment>) {
        let target = source == left ? right : left
        let value = gtk_adjustment_get_value(source)
        guard gtk_adjustment_get_value(target) != value else { return }
        isCopying = true
        defer { isCopying = false }
        gtk_adjustment_set_value(target, value)
    }
}
