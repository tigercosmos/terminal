//
//  ConditionWaiter.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop

/// Suspends a step until a condition holds. What a check causes — real
/// input through the X server, a shell's output, a window mapping — reaches
/// it through the GLib main loop, never synchronously, so every effect is
/// waited for: the condition is re-tested every `tick` while anyone waits,
/// and at once whenever the check calls `poke()` because something it
/// watches reported (a pane's event or frame). The timeout only bounds a
/// failure; no step waits a fixed time for something to happen.
package final class ConditionWaiter {
    private let tick: UInt32
    /// Each suspended `until`, between two tests of its condition.
    private var sleepers: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextID = 0

    /// `tick` in milliseconds: how often a condition nothing reports on
    /// (which process is in the foreground) is re-tested.
    package init(tick: UInt32 = 20) {
        self.tick = tick
    }

    /// Something changed: every waiter re-tests its condition now rather
    /// than at its next tick.
    package func poke() {
        let woken = sleepers
        sleepers.removeAll()
        woken.values.forEach { $0.resume() }
    }

    package func until(_ what: String, timeout seconds: Double = 5, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw CheckFailure("timed out after \(seconds) s waiting for \(what)")
            }
            await nap()
        }
    }

    /// Until the next tick or `poke()`, whichever comes first.
    private func nap() async {
        nextID += 1
        let id = nextID
        await withCheckedContinuation { continuation in
            sleepers[id] = continuation
            // Holds the waiter until it fires, so a nap always ends.
            GLibTimeout.once(after: tick) { self.sleepers.removeValue(forKey: id)?.resume() }
        }
    }
}

/// A fixed wait, for the few things that are about time rather than state:
/// keeping two clicks further apart than GTK's double-click time, letting a
/// frame be drawn for a screenshot, and giving an event that must have no
/// effect the time to have had one.
package func pause(milliseconds: UInt32) async {
    await withCheckedContinuation { continuation in
        GLibTimeout.once(after: milliseconds) { continuation.resume() }
    }
}
