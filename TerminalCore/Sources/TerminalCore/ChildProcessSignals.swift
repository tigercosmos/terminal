//
//  ChildProcessSignals.swift
//  TerminalCore
//

import Foundation
#if os(Linux)
import Glibc
#endif

/// The signal state every program Terminal starts begins with: no signal
/// blocked, and the signals programs rely on — ``defaultedSignals`` — at
/// their default action.
///
/// Two things cross `exec` that a program does not expect to inherit. The
/// signal mask is the spawning thread's, and on Linux libdispatch starts its
/// worker threads — every queue's, and the cooperative pool Swift tasks run
/// on — with nearly every signal blocked. Foundation's `Process` on Linux
/// passes that mask on as it is, so a program started from a `Task` or a
/// queue began with SIGTERM, SIGINT and SIGCHLD blocked: `terminate()` did
/// nothing to it, a `sh -c '… & wait'` never noticed its child exit, and git
/// hooks, credential helpers and ssh `ProxyCommand`s inherited the same mask.
/// An ignored disposition crosses `exec` too, and the app ignores SIGPIPE.
///
/// On Darwin, `Process` spawns with `POSIX_SPAWN_SETSIGMASK` and
/// `POSIX_SPAWN_SETSIGDEF` of its own, so a child starts clean whichever
/// thread spawned it, and everything here is a plain call there.
public nonisolated enum ChildProcessSignals {
    #if os(Linux)
    /// The signals a started program must not find ignored.
    static let defaultedSignals: [Int32] = [SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM, SIGCHLD]

    /// Serializes the changes to the process-wide dispositions.
    private static let dispositionLock = NSLock()
    #endif

    /// Runs `start`, which starts a program on this thread, so the program
    /// begins with the signal state described above.
    ///
    /// The mask is emptied on this thread only, for as long as `start` runs —
    /// the way `AlacrittySession` spawns a pane's shell — because a spawned
    /// child takes its mask from the spawning thread and Foundation offers no
    /// spawn attribute to set it. Meanwhile this thread can take a signal
    /// sent to the whole process, which the main thread can at any time.
    /// Ends `process`, a child not yet reaped, with `signal` — and, where it
    /// leads a process group of its own, everything else in that group: a
    /// Git alias's shell, a credential helper, an ssh `ProxyCommand`, which
    /// would otherwise outlive the command they served and go on holding or
    /// filling its pipes. Foundation on Linux starts every child as the
    /// leader of a new group in the same session; on Darwin the child shares
    /// the app's group, and only the child is signalled. One rule for every
    /// caller (`GitCommand`, `RemoteFileService`), so none can forget a
    /// guard. A `ControlPersist` master has left the group — it puts itself
    /// in a session of its own — and is not touched.
    ///
    /// Only while the child has not been reaped, so its PID — and the group
    /// named after it — cannot have been handed to anything else.
    static func end(_ process: Process, with signal: Int32) {
        let pid = process.processIdentifier
        guard let target = signalTarget(child: pid, group: getpgid(pid), ownGroup: getpgrp()) else { return }
        kill(target, signal)
    }

    /// What ``end(_:with:)`` hands `kill` for `child`, whose process group
    /// is `group`, from a process in `ownGroup`: the group, negated, when
    /// the child leads one that is not this process's; the child alone
    /// otherwise; nothing for PID 0 or 1 or less, which `kill` reads as
    /// this process's group or every process there is.
    static func signalTarget(child: pid_t, group: pid_t, ownGroup: pid_t) -> pid_t? {
        guard child > 1 else { return nil }
        return group == child && child != ownGroup ? -child : child
    }

    @discardableResult
    public static func spawning<Result>(_ start: () throws -> Result) rethrows -> Result {
        #if os(Linux)
        catchIgnoredSignals()
        var empty = sigset_t()
        var previous = sigset_t()
        sigemptyset(&empty)
        pthread_sigmask(SIG_SETMASK, &empty, &previous)
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        #endif
        return try start()
    }

    #if os(Linux)
    /// Makes this process ignore `signal` without its children inheriting
    /// that: `signal(SIGPIPE, SIG_IGN)` for a process that starts programs.
    /// Programs started by anything — GLib, GIO opening a link, the pane's
    /// bridge — then find it at its default action. See
    /// ``catchIgnoredSignals()`` for how.
    public static func ignoreInThisProcessOnly(_ signal: Int32) {
        dispositionLock.lock()
        defer { dispositionLock.unlock() }
        catchAndDiscard(signal)
    }

    /// Turns each of ``defaultedSignals`` this process ignores into one it
    /// catches and does nothing with, and leaves it so.
    ///
    /// `exec` keeps an ignored signal ignored but resets a caught one to its
    /// default, and nothing else in a spawn can, short of a spawn attribute
    /// Foundation does not expose. To this process the two are the same: a
    /// SIGPIPE is raised on the thread whose write failed, and the write
    /// returns `EPIPE` either way. A signal that was ignored on arrival —
    /// SIGHUP under `nohup`, SIGINT in a background job — now interrupts one
    /// slow call that `SA_RESTART` does not restart, such as `poll`, which
    /// returns `EINTR` and is retried. Left in place rather than restored
    /// after each spawn, so concurrent spawns cannot restore over one
    /// another and a launch GLib makes later finds it the same.
    static func catchIgnoredSignals() {
        dispositionLock.lock()
        defer { dispositionLock.unlock() }
        for signal in defaultedSignals {
            var current = sigaction()
            guard sigaction(signal, nil, &current) == 0 else { continue }
            let handler = unsafeBitCast(current.__sigaction_handler.sa_handler, to: Int.self)
            if handler == unsafeBitCast(SIG_IGN, to: Int.self) { catchAndDiscard(signal) }
        }
    }

    /// Installs a handler that does nothing. `SA_RESTART` so the calls a
    /// signal lands in carry on where they can.
    ///
    /// Never `SA_NOCLDWAIT`, though an ignored SIGCHLD also meant that: it
    /// has the kernel reap every exited child on its own, and this process
    /// waits for its children — `ChildProcessExit`'s `waitid(…, WNOWAIT)`,
    /// Foundation's `Process`, GLib's child watches, the pane bridge's
    /// SIGCHLD pipe. An auto-reaped child is one none of them can wait for:
    /// `waitid` fails with `ECHILD`, the exit status is lost, and a waiter
    /// that falls back to Foundation's wait hangs. Every one of those reaps
    /// what it starts, so no zombie is left without the flag either; a
    /// SIGCHLD that is not ignored is left exactly as it was.
    private static func catchAndDiscard(_ signal: Int32) {
        var action = sigaction()
        action.__sigaction_handler.sa_handler = { _ in }
        sigemptyset(&action.sa_mask)
        action.sa_flags = SA_RESTART
        sigaction(signal, &action, nil)
    }

    /// `posix_spawn(3)`, the program starting from the signal state above.
    /// Where `Process` cannot help — a session of its own, a terminal as its
    /// standard streams, a child to reap by hand — the spawn's own attributes
    /// say it: `POSIX_SPAWN_SETSIGMASK` with an empty mask and
    /// `POSIX_SPAWN_SETSIGDEF` for ``defaultedSignals``, added to whatever
    /// `attributes` already sets, or to attributes of its own when nil. No
    /// thread's mask or process-wide disposition is touched.
    public static func posixSpawn(
        _ pid: UnsafeMutablePointer<pid_t>, _ path: String,
        fileActions: UnsafePointer<posix_spawn_file_actions_t>? = nil,
        attributes: UnsafeMutablePointer<posix_spawnattr_t>? = nil,
        arguments: UnsafePointer<UnsafeMutablePointer<CChar>?>,
        environment: UnsafePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32 {
        var own = posix_spawnattr_t()
        if attributes == nil { posix_spawnattr_init(&own) }
        defer { if attributes == nil { posix_spawnattr_destroy(&own) } }
        return withUnsafeMutablePointer(to: &own) { ownPointer in
            let target = attributes ?? ownPointer
            var flags: Int16 = 0
            posix_spawnattr_getflags(target, &flags)
            posix_spawnattr_setflags(target, flags | Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
            var empty = sigset_t()
            sigemptyset(&empty)
            posix_spawnattr_setsigmask(target, &empty)
            var defaults = sigset_t()
            if flags & Int16(POSIX_SPAWN_SETSIGDEF) != 0 {
                posix_spawnattr_getsigdefault(target, &defaults)
            } else {
                sigemptyset(&defaults)
            }
            for signal in defaultedSignals { sigaddset(&defaults, signal) }
            posix_spawnattr_setsigdefault(target, &defaults)
            return posix_spawn(pid, path, fileActions, target, arguments, environment)
        }
    }
    #endif
}

extension Process {
    /// `run()`, with the program starting from the signal state
    /// ``ChildProcessSignals`` describes. Every program TerminalCore and the
    /// Linux app start goes through here; `ChildProcessSignalsTests` fails on
    /// a launch that does not.
    public nonisolated func runWithDefaultSignals() throws {
        #if os(Linux)
        try ChildProcessSignals.spawning { try run() }
        #else
        try run()
        #endif
    }
}
