//
//  MainLoopDrain.swift
//  TerminalLinux
//

import CGtk
import Foundation
import TestScratch

/// Runs everything the default main context has ready — idle sources, such
/// as `observe`'s coalesced renders — without blocking.
public func drainMainLoop() {
    while g_main_context_iteration(nil, 0) != 0 {}
}

/// Lets the main actor and the GLib main loop both run until `condition`
/// holds, for at most `seconds`; true once it does. The models' work comes
/// back to the main actor through `Task`s, and the widgets' renders through
/// GLib idles, so both are turned: each look at the condition follows a
/// sleep, in which the main actor runs, and a passing wait drains once more,
/// so what the change that made it hold queued — a list's splice, a model's
/// next step — has run before the test reads on. The bound only limits a
/// failure: a passing wait returns as soon as the condition holds.
@discardableResult
public func waitUntil(seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
    guard await poll(timeout: seconds, every: .milliseconds(5), step: drainMainLoop, until: condition) else { return false }
    drainMainLoop()
    return true
}

/// Runs the GLib main loop for `milliseconds` and nothing else: the main
/// actor runs no other test meanwhile, as it would at an `await`. For a
/// synchronous picture test whose presented window no other suite's widgets
/// may interleave with.
public func drainMainLoop(forMilliseconds milliseconds: Int) {
    let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000)
    while Date() < deadline {
        drainMainLoop()
        usleep(5_000)
    }
}

/// Lets the main actor and the GLib main loop both run for `milliseconds`,
/// whatever happens: for a window to map, lay out and draw before a
/// picture, or for input sent through the X server to arrive.
public func spin(_ milliseconds: Int) async {
    let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000)
    while Date() < deadline {
        drainMainLoop()
        try? await Task.sleep(for: .milliseconds(5))
    }
}
