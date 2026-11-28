//
//  AlacrittyEventRouting.swift
//  TerminalLinux
//

import CTerminalAlacritty
import Dispatch
import Synchronization

/// Which session a callback token names. The PTY thread never looks a session
/// up, it only hops. The map is locked anyway, as the macOS
/// `AlacrittyRegistry` locks its own: a session's `deinit` is nonisolated and
/// unregisters from whichever thread drops the last reference, while the main
/// actor registers other sessions and delivers events.
enum AlacrittySessionDirectory {
    private nonisolated struct WeakSession {
        weak var session: AlacrittySession?
    }

    private nonisolated struct State {
        var sessions: [UInt64: WeakSession] = [:]
        var lastToken: UInt64 = 0
    }

    private nonisolated static let state = Mutex(State())

    nonisolated static func nextToken() -> UInt64 {
        state.withLock { state in
            state.lastToken += 1
            return state.lastToken
        }
    }

    nonisolated static func register(_ session: AlacrittySession, for token: UInt64) {
        state.withLock { $0.sessions[token] = WeakSession(session: session) }
    }

    nonisolated static func unregister(_ token: UInt64) {
        state.withLock { _ = $0.sessions.removeValue(forKey: token) }
        pendingEvents.withLock { pending in
            pending = pending.filter { $0.key.token != token }
        }
    }

    /// Main actor, after the hop. The session is resolved under the lock and
    /// called outside it. The strong reference keeps its handle alive for the
    /// call, and a session whose `deinit` has begun — which frees the handle —
    /// no longer resolves, so a delivery still queued from before then never
    /// reaches a freed handle.
    static func deliver(token: UInt64, kind: UInt32, payload: [UInt8]) {
        // Cleared before the handler runs, so an event of the same kind that
        // arrives while it runs schedules another hop instead of being missed.
        let newest = pendingEvents.withLock {
            $0.removeValue(forKey: PendingEvent(token: token, kind: kind))
        }
        let session = state.withLock { $0.sessions[token]?.session }
        session?.receive(kind: kind, payload: newest ?? payload)
    }
}

/// An event of a kind where a newer one only repeats or replaces an older one
/// still on its way: output (the handler reads the newest grid whenever it
/// runs), the bell, and the title. A busy shell wakes the bridge once per PTY
/// read, and a program can ring or retitle in a tight loop; one hop per kind
/// per main-loop turn is enough. Every other kind carries its own meaning — a
/// clipboard request, a shell-integration mark — and hops on its own, as every
/// event does on macOS.
private nonisolated struct PendingEvent: Hashable {
    let token: UInt64
    let kind: UInt32

    static let coalescedKinds: Set<UInt32> = [
        UInt32(TERMINAL_EVENT_WAKEUP), UInt32(TERMINAL_EVENT_BELL), UInt32(TERMINAL_EVENT_TITLE),
    ]
}

/// The newest payload of each coalesced event already on its way to the main
/// thread.
private nonisolated let pendingEvents = Mutex<[PendingEvent: [UInt8]]>([:])

/// Called by the bridge on its PTY thread — and, as far as the ABI promises,
/// possibly on others. Often with the emulator's lock held, so it must not call
/// any `terminal_alacritty_*` function: on the PTY thread that deadlocks.
///
/// It copies the payload (the buffer is the bridge's, valid only for this
/// call) and hops to the main queue. On Linux the main queue only runs when
/// something drains it: `dispatchMain()`, a Foundation run loop, an async
/// `main`, or — in the GTK app — `GLibMainQueue` inside the GLib main loop.
nonisolated func alacrittyEventCallback(
    context: UnsafeMutableRawPointer?,
    kind: UInt32,
    data: UnsafePointer<UInt8>?,
    length: Int
) {
    let token = UInt64(UInt(bitPattern: context))
    guard token != 0 else { return }
    let payload: [UInt8] = if let data, length > 0 {
        Array(UnsafeBufferPointer(start: data, count: length))
    } else {
        []
    }
    if PendingEvent.coalescedKinds.contains(kind) {
        let event = PendingEvent(token: token, kind: kind)
        let isFirst = pendingEvents.withLock { $0.updateValue(payload, forKey: event) == nil }
        guard isFirst else { return }
    }
    DispatchQueue.main.async {
        AlacrittySessionDirectory.deliver(token: token, kind: kind, payload: payload)
    }
}
