//
//  DarwinCompatibilityLinux.swift
//  TerminalCore
//

#if os(Linux)
import Glibc

/// The handful of system calls this package spells `Darwin.close(…)`,
/// `Darwin.read(…)` and so on, answered by Glibc.
///
/// The qualified spelling is upstream's, and it is there for a reason: inside a
/// type with its own `close()` or `read()`, the bare name finds the method. A
/// namespace with the same name keeps every one of those call sites unchanged
/// on Linux, which keeps this fork's diff against upstream down to the import
/// lines. Only what the package and its tests call is here; add a forwarder
/// rather than rewrite a call site.
nonisolated enum Darwin {
    /// Glibc imports the socket type as an enum rather than an `Int32`.
    static func socket(_ domain: Int32, _ type: __socket_type, _ protocol: Int32) -> Int32 {
        Glibc.socket(domain, Int32(type.rawValue), `protocol`)
    }

    static func bind(
        _ descriptor: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t
    ) -> Int32 {
        Glibc.bind(descriptor, address, length)
    }

    static func connect(
        _ descriptor: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t
    ) -> Int32 {
        Glibc.connect(descriptor, address, length)
    }

    static func listen(_ descriptor: Int32, _ backlog: Int32) -> Int32 {
        Glibc.listen(descriptor, backlog)
    }

    static func accept(
        _ descriptor: Int32,
        _ address: UnsafeMutablePointer<sockaddr>?,
        _ length: UnsafeMutablePointer<socklen_t>?
    ) -> Int32 {
        Glibc.accept(descriptor, address, length)
    }

    @discardableResult
    static func shutdown(_ descriptor: Int32, _ how: Int) -> Int32 {
        Glibc.shutdown(descriptor, Int32(how))
    }

    static func chmod(_ path: UnsafePointer<CChar>, _ mode: mode_t) -> Int32 {
        Glibc.chmod(path, mode)
    }

    static func realpath(
        _ path: UnsafePointer<CChar>, _ resolved: UnsafeMutablePointer<CChar>?
    ) -> UnsafeMutablePointer<CChar>? {
        Glibc.realpath(path, resolved)
    }

    @discardableResult
    static func rmdir(_ path: UnsafePointer<CChar>) -> Int32 {
        Glibc.rmdir(path)
    }

    @discardableResult
    static func kill(_ pid: pid_t, _ signal: Int32) -> Int32 {
        Glibc.kill(pid, signal)
    }

    @discardableResult
    static func close(_ descriptor: Int32) -> Int32 {
        Glibc.close(descriptor)
    }

    static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        Glibc.read(descriptor, buffer, count)
    }

    /// `write(2)` that never raises `SIGPIPE`.
    ///
    /// On Darwin the callers ask for that per descriptor — `SO_NOSIGPIPE` on
    /// the automation sockets, `F_SETNOSIGPIPE` on an ssh child's stdin — and
    /// Linux has neither, while its default `SIGPIPE` action ends the whole
    /// app the moment a peer goes away mid-write. A socket gets the same
    /// guarantee per call from `MSG_NOSIGNAL`. Anything else, a pipe in
    /// practice, is written with `SIGPIPE` blocked on this thread, and a signal
    /// the write raised is taken back off the pending set before the mask is
    /// restored, so the caller sees `EPIPE` exactly as it does on Darwin.
    static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
        let sent = Glibc.send(descriptor, buffer, count, Int32(MSG_NOSIGNAL))
        guard sent < 0, errno == ENOTSOCK else { return sent }

        var pipeSignal = sigset_t()
        sigemptyset(&pipeSignal)
        sigaddset(&pipeSignal, SIGPIPE)
        var previousMask = sigset_t()
        pthread_sigmask(SIG_BLOCK, &pipeSignal, &previousMask)
        // A SIGPIPE already pending belongs to someone else; leave it be.
        var pending = sigset_t()
        sigpending(&pending)
        let wasPending = sigismember(&pending, SIGPIPE) == 1

        let written = Glibc.write(descriptor, buffer, count)
        let writeError = errno
        if written < 0, writeError == EPIPE, !wasPending {
            var noWait = timespec(tv_sec: 0, tv_nsec: 0)
            _ = sigtimedwait(&pipeSignal, nil, &noWait)
        }
        pthread_sigmask(SIG_SETMASK, &previousMask, nil)
        errno = writeError
        return written
    }
}

extension timeval {
    /// Darwin's `tv_usec` is an `Int32` and Glibc's is an `Int`; this lets
    /// the socket timeout code build its value the same way on both.
    nonisolated init(tv_sec: Int, tv_usec: Int32) {
        self.init(tv_sec: tv_sec, tv_usec: Int(tv_usec))
    }
}
#endif
