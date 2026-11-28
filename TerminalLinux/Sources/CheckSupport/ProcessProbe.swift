//
//  ProcessProbe.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import Foundation
import GtkInterop

/// Processes a check waits on, by pid.
package enum ProcessProbe {
    /// Whether `pid` still exists — a zombie counts, since nobody has reaped
    /// it yet.
    package static func exists(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }

    /// The name `pid` runs under, `/proc/<pid>/comm`, which `exec` sets; nil
    /// once it is gone.
    ///
    /// A job's group takes the terminal before its process has exec'd. Until
    /// then the forked shell still has the interactive shell's SIGINT
    /// handler, which catches a Ctrl+C and drops it, and the program then
    /// runs to its end. A check that interrupts a program waits for its name.
    package static func name(of pid: Int32) -> String? {
        guard let text = try? String(contentsOfFile: "/proc/\(pid)/comm", encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .newlines)
    }

    /// Resumes once `pid` has exited, woken by a pidfd becoming readable —
    /// the kernel's own exit notification — and then once it has also been
    /// reaped, which the bridge's PTY thread does right after. False when
    /// `timeout` passes first.
    package static func waitForExit(_ pid: Int32, timeout seconds: Double, waiter: ConditionWaiter) async -> Bool {
        let descriptor = terminal_pidfd_open(pid)
        if descriptor >= 0 {
            let exited = await withCheckedContinuation { continuation in
                let watch = FileDescriptorWatch(descriptor: descriptor) { continuation.resume(returning: true) }
                GLibTimeout.once(after: UInt32(seconds * 1000)) {
                    if watch.cancel() { continuation.resume(returning: false) }
                }
            }
            close(descriptor)
            guard exited else { return false }
        }
        // Reaping follows the exit on another thread; nothing announces it.
        return (try? await waiter.until("pid \(pid) to be reaped", timeout: 2) { !exists(pid) }) != nil
    }
}

/// Runs a closure once when a descriptor polls readable, through the GLib
/// main loop.
package final class FileDescriptorWatch {
    fileprivate final class Box {
        var handler: (@MainActor () -> Void)?

        init(handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }
    }

    private let box: Box
    private let sourceID: guint

    package init(descriptor: Int32, _ handler: @escaping @MainActor () -> Void) {
        let box = Box(handler: handler)
        self.box = box
        sourceID = g_unix_fd_add_full(
            G_PRIORITY_DEFAULT, descriptor, G_IO_IN, readableThunk,
            Unmanaged.passRetained(box).toOpaque(), releaseWatchBox
        )
    }

    /// Stops watching. True when the handler had not run yet.
    package func cancel() -> Bool {
        guard box.handler != nil else { return false }
        box.handler = nil
        g_source_remove(sourceID)
        return true
    }
}

private nonisolated func readableThunk(_ descriptor: gint, _ condition: GIOCondition, _ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        let box = Unmanaged<FileDescriptorWatch.Box>.fromOpaque(data!).takeUnretainedValue()
        let handler = box.handler
        box.handler = nil
        handler?()
    }
    return 0 // G_SOURCE_REMOVE
}

private nonisolated func releaseWatchBox(_ data: gpointer?) {
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}
