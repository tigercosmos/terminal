//
//  Poll.swift
//  TerminalLinux
//

import Foundation

/// Looks at `condition` until it holds, for at most `timeout` seconds; true
/// once it does, false when the time ran out. Between looks it runs `step`
/// and then sleeps for `interval`, in which the caller's actor — the main
/// actor, for most tests — runs whatever was queued on it. The bound only
/// limits a failure: a passing poll returns as soon as the condition holds.
///
/// With no GTK: `GtkTestSupport.waitUntil` is this with GLib's main loop
/// drained as the step. A caller that wants a failure recorded says so:
/// `#expect(await poll(timeout: 5) { … }, "what was waited for")`.
public func poll(
    isolation: isolated (any Actor)? = #isolation,
    timeout: Double,
    every interval: Duration = .milliseconds(10),
    step: () -> Void = {},
    until condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return false }
        step()
        try? await Task.sleep(for: interval)
    }
    return true
}
