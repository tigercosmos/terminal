//
//  GLibTimeout.swift
//  TerminalLinux
//

import CGtk

/// A GLib timeout source running a Swift closure on the main loop: the
/// counterpart of the `Timer`s the macOS view schedules, which on Linux would
/// need a Foundation run loop nobody spins.
///
/// Ownership follows `GObjectSignal`: the closure is boxed and the box retained
/// once for GLib, which releases it through the source's destroy notify —
/// when the handler returns false, or when `cancel()` removes the source. The
/// returned token only refers to the box, so dropping the token does not stop
/// the timeout; call `cancel()`. A handler that captures its owner `[weak
/// self]` and returns false once the owner is gone cannot outlive it either.
///
/// Threading: main actor. The default `GMainContext` dispatches on the thread
/// running `g_application_run`, which is the main thread.
public final class GLibTimeout {
    public typealias Handler = @MainActor () -> Bool

    fileprivate final class Box {
        let handler: Handler
        /// Set once GLib has removed the source, so `cancel()` never removes
        /// an ID GLib may already have handed to another source.
        var isFinished = false

        init(handler: @escaping Handler) {
            self.handler = handler
        }
    }

    private let box: Box
    private let sourceID: guint

    /// Runs `handler` every `milliseconds` until it returns false or the
    /// timeout is cancelled. The first run is one interval from now.
    public init(milliseconds: UInt32, _ handler: @escaping Handler) {
        let box = Box(handler: handler)
        self.box = box
        sourceID = g_timeout_add_full(
            G_PRIORITY_DEFAULT, milliseconds, timeoutThunk,
            Unmanaged.passRetained(box).toOpaque(), releaseTimeoutBox
        )
    }

    /// Runs `handler` once, `milliseconds` from now, unless cancelled first.
    @discardableResult
    public static func once(
        after milliseconds: UInt32, _ handler: @escaping @MainActor () -> Void
    ) -> GLibTimeout {
        GLibTimeout(milliseconds: milliseconds) {
            handler()
            return false
        }
    }

    public var isActive: Bool { !box.isFinished }

    /// Removes the source. Idempotent, and harmless after it already finished.
    public func cancel() {
        guard !box.isFinished else { return }
        box.isFinished = true
        g_source_remove(sourceID)
    }
}

private nonisolated func timeoutThunk(_ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        // Non-nil by construction: the box is the source's data.
        let box = Unmanaged<GLibTimeout.Box>.fromOpaque(data!).takeUnretainedValue()
        guard !box.isFinished else { return 0 }
        let keepsRunning = box.handler()
        if !keepsRunning { box.isFinished = true }
        return keepsRunning ? 1 : 0
    }
}

private nonisolated func releaseTimeoutBox(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}
