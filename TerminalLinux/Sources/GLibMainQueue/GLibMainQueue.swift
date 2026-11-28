//
//  GLibMainQueue.swift
//  TerminalLinux
//

import CGLibMainLoop
import Glibc

/// Drains the dispatch main queue from inside a GLib main loop.
///
/// On macOS, AppKit's run loop drains the main queue, so `DispatchQueue.main`
/// and the main actor just work. On Linux nothing does unless asked: a GTK app
/// spends its life in `g_application_run`, and without this every
/// `DispatchQueue.main.async`, every `Task { @MainActor in }`, and every bridge
/// event `AlacrittySession` hops to the main thread would wait forever.
///
/// libdispatch signals new main-queue work on an eventfd, the same hook
/// CoreFoundation's run loop uses. Watching that fd from the default
/// `GMainContext` runs main-queue work on the GTK thread, interleaved with
/// input and frame-clock dispatch.
public enum GLibMainQueue {
    private static var sourceID: UInt32 = 0

    /// Call once on the main thread before entering the GLib main loop.
    /// Must not be called from within main-queue work: libdispatch does not
    /// allow the main queue to be drained re-entrantly.
    public static func install() {
        guard sourceID == 0 else { return }
        let descriptor = _dispatch_get_main_queue_handle_4CF()
        sourceID = g_unix_fd_add(descriptor, G_IO_IN, { descriptor, _, _ in
            // Reset the eventfd first, so work enqueued while the queue drains
            // re-arms it and is picked up on the next loop iteration.
            var counter: UInt64 = 0
            _ = read(descriptor, &counter, MemoryLayout<UInt64>.size)
            _dispatch_main_queue_callback_4CF(nil)
            return 1 // G_SOURCE_CONTINUE
        }, nil)
    }
}
