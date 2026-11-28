//
//  PaneImageDecodeQueueTests.swift
//  TerminalLinux
//

import Foundation
@testable import PaneGLRenderer
import TestScratch
import Testing

/// Holds each fake decode until the test lets it go, and records how many
/// ran at once.
private final class DecodeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released: Set<Int> = []
    private var started: [Int] = []
    private(set) var mostAtOnce = 0
    private var running = 0
    private(set) var threads: [Bool] = []

    /// The fake decode: the image's width says which job it is.
    func decode(width: Int, height: Int) -> Result<PaneImageDecoder.Image, PaneImageDecoder.Failure> {
        lock.withLock {
            started.append(width)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            threads.append(Thread.isMainThread)
        }
        while !lock.withLock({ released.contains(width) }) { usleep(1_000) }
        lock.withLock { running -= 1 }
        return .success(PaneImageDecoder.Image(
            width: width, height: height, rgba: [UInt8](repeating: 0, count: width * height * 4)
        ))
    }

    func release(_ width: Int) { lock.withLock { _ = released.insert(width) } }
    var startedJobs: [Int] { lock.withLock { started } }
}

/// The decode queue's admission: within the transient budget, in the order
/// asked, a large image alone; off the main thread; cancellable.
@Suite(.serialized)
struct PaneImageDecodeQueueTests {
    private static let png = Data([0x89, 0x50, 0x4E, 0x47])
    private static let limits = PaneImageDecoder.Limits(maximumSide: 1_000, maximumBytes: 1 << 30)

    // Each `poll` waits for the main queue to deliver what the worker
    // finished.

    @Test func decodesRunWithinTheBudgetInTheOrderAsked() async throws {
        let gate = DecodeGate()
        let queue = PaneImageDecodeQueue()
        queue.decode = { _, width, height, _ in gate.decode(width: width, height: height) }
        // A w×1 image holds 8w bytes on the way: jobs 1 and 2 hold 8 and 16
        // bytes, job 11 holds 88, job 3 holds 24; 100 fit at once.
        queue.transientBudget = 100
        queue.maximumConcurrentDecodes = 4
        var finished: [Int] = []
        for width in [1, 2, 11, 3] {
            _ = queue.enqueue(Self.png, width: width, height: 1, limits: Self.limits) { _, result in
                if case .success(let image) = result { finished.append(image.width) }
            }
        }
        #expect(await poll(timeout: 5) { gate.startedJobs.count == 2 }, "timed out")
        #expect(gate.startedJobs == [1, 2], "the large one waits, and the small one after it waits behind it")
        #expect(queue.runningCount == 2 && queue.waitingCount == 2 && queue.transientBytesInFlight == 24)

        gate.release(1)
        #expect(await poll(timeout: 5) { finished == [1] }, "timed out")
        #expect(gate.startedJobs == [1, 2], "16 + 88 is still past the budget")
        gate.release(2)
        #expect(await poll(timeout: 5) { gate.startedJobs.count == 3 }, "timed out")
        #expect(gate.startedJobs == [1, 2, 11] && queue.runningCount == 1 && queue.transientBytesInFlight == 88,
                "the large one runs alone: 88 + 24 is past it")
        gate.release(11)
        #expect(await poll(timeout: 5) { gate.startedJobs.count == 4 }, "timed out")
        gate.release(3)
        #expect(await poll(timeout: 5) { finished.count == 4 }, "timed out")
        #expect(finished == [1, 2, 11, 3])
        #expect(queue.runningCount == 0 && queue.transientBytesInFlight == 0)
        #expect(gate.mostAtOnce == 2)
        #expect(!gate.threads.contains(true), "never on the main thread")
    }

    /// One image past the budget on its own still decodes, alone: the first
    /// in line starts whenever nothing else runs.
    @Test func anImageLargerThanTheBudgetRunsAlone() async throws {
        let gate = DecodeGate()
        let queue = PaneImageDecodeQueue()
        queue.decode = { _, width, height, _ in gate.decode(width: width, height: height) }
        queue.transientBudget = 10
        var done = 0
        for width in [5, 1] {
            _ = queue.enqueue(Self.png, width: width, height: 1, limits: Self.limits) { _, _ in done += 1 }
        }
        #expect(await poll(timeout: 5) { gate.startedJobs.count == 1 }, "timed out")
        #expect(gate.startedJobs == [5] && queue.waitingCount == 1)
        gate.release(5)
        gate.release(1)
        #expect(await poll(timeout: 5) { done == 2 }, "timed out")
        #expect(gate.mostAtOnce == 1)
    }

    /// A cancelled request never reaches its completion: one waiting never
    /// starts, one running has its result dropped, its bytes counted until
    /// its decode ends.
    @Test func cancelledRequestsCompleteNothing() async throws {
        let gate = DecodeGate()
        let queue = PaneImageDecodeQueue()
        queue.decode = { _, width, height, _ in gate.decode(width: width, height: height) }
        queue.maximumConcurrentDecodes = 1
        var completed: [Int] = []
        var tickets: [Int: PaneImageDecodeQueue.Ticket] = [:]
        for width in [1, 2, 3] {
            tickets[width] = queue.enqueue(Self.png, width: width, height: 1, limits: Self.limits) { _, result in
                if case .success(let image) = result { completed.append(image.width) }
            }
        }
        #expect(await poll(timeout: 5) { gate.startedJobs == [1] }, "timed out")
        queue.cancel(tickets[1]!)
        queue.cancel(tickets[2]!)
        #expect(queue.transientBytesInFlight == 8 && queue.waitingCount == 1)
        gate.release(1)
        #expect(await poll(timeout: 5) { gate.startedJobs == [1, 3] }, "timed out")
        gate.release(3)
        #expect(await poll(timeout: 5) { completed == [3] }, "timed out")
        #expect(gate.startedJobs == [1, 3], "the waiting request cancelled never started")
        #expect(completed == [3], "and the running one cancelled completed nothing")
        #expect(queue.transientBytesInFlight == 0)
    }

    @Test func aDecodeHoldsThePixbufAndItsCopy() {
        #expect(PaneImageDecodeQueue.transientBytes(width: 4_096, height: 4_096) == 128 << 20)
        #expect(PaneImageDecodeQueue.shared.transientBudget == 128 << 20)
        #expect(PaneGLRenderer.maximumImageBytes == 64 << 20, "so the largest image fits the budget alone")
    }
}
