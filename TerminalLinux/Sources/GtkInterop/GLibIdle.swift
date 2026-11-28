//
//  GLibIdle.swift
//  TerminalLinux
//

import CGtk

/// A GLib idle source running a Swift closure once the main loop has nothing
/// more urgent: the counterpart of `GLibTimeout` for work that must wait for
/// a turn's other events rather than for a time.
///
/// The priority decides what runs first. `G_PRIORITY_HIGH_IDLE` comes ahead
/// of GTK's layout and paint (`GDK_PRIORITY_REDRAW`), so a change reaches the
/// frame it was made for — `observe`'s renders. `G_PRIORITY_DEFAULT_IDLE`
/// comes after them, so a list has re-bound its rows by then. `G_PRIORITY_LOW`
/// comes after pending input, renders, layout and drawing alike.
/// `GLibTimeout.once(after: 0)` is none of these: a timeout runs at default
/// priority, ahead of all three.
///
/// An instance is at most one pending source: `schedule` while one waits
/// replaces what it will run and adds nothing, so any number of calls in one
/// turn run once, after all of them.
///
/// Ownership: the owner holds the instance; the source holds it weakly, so a
/// pending idle never keeps its owner alive, and one whose instance has gone
/// runs nothing. `cancel()` removes it anyway. `once` hands its closure to
/// the source, which releases it when it has run; capture controllers
/// weakly.
///
/// Threading: main actor. The default `GMainContext` dispatches on the thread
/// running `g_application_run`, which is the main thread.
public final class GLibIdle {
    public typealias Action = @MainActor () -> Void

    private let priority: gint
    private var sourceID: guint = 0
    private var action: Action?

    public init(priority: gint = G_PRIORITY_DEFAULT_IDLE) {
        self.priority = priority
    }

    /// Whether a source is waiting to run.
    public var isPending: Bool { sourceID != 0 }

    /// Runs `action` at the next idle of this priority, instead of whatever
    /// a source already waiting would have run.
    public func schedule(_ action: @escaping Action) {
        self.action = action
        guard sourceID == 0 else { return }
        let box = Unmanaged.passRetained(WeakIdleBox(self)).toOpaque()
        sourceID = g_idle_add_full(priority, weakIdleThunk, box, releaseIdleBox)
    }

    /// Removes the waiting source, if any, and forgets its action.
    /// Idempotent, and harmless after it already ran.
    public func cancel() {
        action = nil
        guard sourceID != 0 else { return }
        g_source_remove(sourceID)
        sourceID = 0
    }

    /// The source's run. The ID is cleared first, so an action that
    /// schedules again adds a new source rather than being dropped.
    fileprivate func fire() {
        sourceID = 0
        let action = action
        self.action = nil
        action?()
    }

    /// Runs `body` once, at the next idle of `priority`. Cannot be
    /// cancelled.
    public static func once(priority: gint = G_PRIORITY_DEFAULT_IDLE, _ body: @escaping Action) {
        let box = Unmanaged.passRetained(OnceIdleBox(body)).toOpaque()
        g_idle_add_full(priority, onceIdleThunk, box, releaseIdleBox)
    }
}

private final class WeakIdleBox {
    weak var idle: GLibIdle?

    init(_ idle: GLibIdle) {
        self.idle = idle
    }
}

private final class OnceIdleBox {
    let body: GLibIdle.Action

    init(_ body: @escaping GLibIdle.Action) {
        self.body = body
    }
}

private nonisolated func weakIdleThunk(_ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        // Non-nil by construction: the box is the source's data.
        Unmanaged<WeakIdleBox>.fromOpaque(data!).takeUnretainedValue().idle?.fire()
    }
    return 0 // G_SOURCE_REMOVE: the next `schedule` adds a new source.
}

private nonisolated func onceIdleThunk(_ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        Unmanaged<OnceIdleBox>.fromOpaque(data!).takeUnretainedValue().body()
    }
    return 0 // G_SOURCE_REMOVE
}

private nonisolated func releaseIdleBox(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}
