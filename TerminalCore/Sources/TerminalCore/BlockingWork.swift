//
//  BlockingWork.swift
//  TerminalCore
//

import Foundation

/// Runs work that blocks — starting Git or ssh and waiting for them, reading
/// a disk that may not answer — on a thread of its own.
///
/// Swift's cooperative pool has one thread per core and no more. A detached
/// task that waits on a process holds one of them for as long as the process
/// runs, so a few panels loading at once — or a few tests, on a three-core CI
/// runner — held every thread, and nothing else async could run: not the
/// main actor's continuations, not the next test. A GCD global queue is no
/// way out: on Linux libdispatch adds no thread for one that blocks, and the
/// cooperative pool runs on those same workers there. A dedicated thread
/// costs no one else anything — `GitCommand` reads its pipes the same way.
public nonisolated enum BlockingWork {
    /// `work`'s result, computed on a new thread of quality `qos`.
    public static func run<Result: Sendable>(
        qos: QualityOfService, _ work: @escaping @Sendable () -> Result
    ) async -> Result {
        await withCheckedContinuation { continuation in
            start(qos: qos) { continuation.resume(returning: work()) }
        }
    }

    /// `work`, started on a new thread of quality `qos` and not waited for.
    public static func start(qos: QualityOfService, _ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.qualityOfService = qos
        thread.start()
    }
}
