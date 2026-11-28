//
//  PaneImageDecodeQueue.swift
//  TerminalLinux
//

import Foundation

/// Decodes Kitty images away from the main thread, for every renderer in
/// the process, within a budget for the memory a decode needs on the way.
///
/// A decode holds gdk-pixbuf's pixels and the RGBA copy made from them — up
/// to `transientBytes(width:height:)` — until it hands the RGBA over; the PNG
/// itself is the layout's, shared, never copied here. Decodes start in the
/// order asked for, as many at once as fit in `transientBudget` (and
/// `maximumConcurrentDecodes`), and one that does not fit waits for those
/// ahead of it, so a large image is decoded alone rather than starved by
/// small ones. The first in line always starts when nothing else runs: the
/// per-image ceiling (`PaneGLRenderer.maximumImageBytes`) makes even the
/// largest image fit the budget on its own.
///
/// The RGBA a finished decode hands back is the renderer's until it uploads
/// or drops it. It was reserved against `PaneGLRenderer.imageTextureBudget`
/// when the decode was asked for, so decoded images waiting for their pane to
/// draw and textures together stay within that budget.
///
/// Threading: asked, cancelled and completed on the main actor; only
/// `decode` runs on the worker queue.
final class PaneImageDecodeQueue {
    typealias Decode = @Sendable (Data, Int, Int, PaneImageDecoder.Limits)
        -> Result<PaneImageDecoder.Image, PaneImageDecoder.Failure>
    typealias Completion = @MainActor (Ticket, Result<PaneImageDecoder.Image, PaneImageDecoder.Failure>) -> Void

    /// The queue every renderer shares, so the budget is the process's.
    static let shared = PaneImageDecodeQueue()

    /// Bytes decodes may hold on the way at once: 128 MiB, what one image at
    /// the per-image ceiling needs.
    var transientBudget = 128 << 20
    /// Never more decoding threads than this, however small the images.
    var maximumConcurrentDecodes = 2
    /// A test stands in for gdk-pixbuf here.
    var decode: Decode = { png, width, height, limits in
        PaneImageDecoder.decode(png, reportedWidth: width, reportedHeight: height, limits: limits)
    }

    /// What decodes running now hold, at most, in bytes.
    private(set) var transientBytesInFlight = 0
    private(set) var runningCount = 0
    var waitingCount: Int { waiting.count }

    /// Identifies a request so it can be cancelled.
    struct Ticket: Hashable {
        fileprivate let value: UInt64
    }

    private struct Job {
        let ticket: Ticket
        let png: Data
        let width: Int
        let height: Int
        let limits: PaneImageDecoder.Limits
        let cost: Int
        let completion: Completion
    }

    private var waiting: [Job] = []
    /// Running jobs' completions, removed when cancelled: the decode runs
    /// on, and its result is dropped.
    private var running: [Ticket: Completion] = [:]
    private var nextTicket: UInt64 = 0
    private let worker = DispatchQueue(
        label: "com.github.tigercosmos.terminal.image-decode", qos: .userInitiated, attributes: .concurrent
    )

    init() {}

    /// What a decode of a `width` × `height` image holds at its peak: the
    /// pixbuf, at most four bytes a pixel, and the RGBA copy beside it.
    static func transientBytes(width: Int, height: Int) -> Int {
        width * height * 8
    }

    /// Asks for `png` to be decoded; `completion` runs on the main actor
    /// with the ticket returned here and the result, unless the ticket is
    /// cancelled first.
    func enqueue(
        _ png: Data, width: Int, height: Int, limits: PaneImageDecoder.Limits,
        completion: @escaping Completion
    ) -> Ticket {
        nextTicket += 1
        let ticket = Ticket(value: nextTicket)
        waiting.append(Job(
            ticket: ticket, png: png, width: width, height: height, limits: limits,
            cost: Self.transientBytes(width: width, height: height), completion: completion
        ))
        startWaiting()
        return ticket
    }

    /// Drops a request: one waiting never starts, one running has its result
    /// thrown away. Its transient bytes stay counted until it finishes,
    /// since the decode goes on until then.
    func cancel(_ ticket: Ticket) {
        if let index = waiting.firstIndex(where: { $0.ticket == ticket }) {
            waiting.remove(at: index)
            startWaiting()
        } else {
            running[ticket] = nil
        }
    }

    private func startWaiting() {
        while let next = waiting.first, runningCount < maximumConcurrentDecodes,
              runningCount == 0 || transientBytesInFlight + next.cost <= transientBudget {
            waiting.removeFirst()
            start(next)
        }
    }

    private func start(_ job: Job) {
        runningCount += 1
        transientBytesInFlight += job.cost
        running[job.ticket] = job.completion
        let decode = decode
        let (png, width, height, limits, ticket, cost) = (job.png, job.width, job.height, job.limits, job.ticket, job.cost)
        worker.async {
            let result = decode(png, width, height, limits)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    PaneImageDecodeQueue.finished(ticket, cost: cost, result: result, in: self)
                }
            }
        }
    }

    private static func finished(
        _ ticket: Ticket, cost: Int,
        result: Result<PaneImageDecoder.Image, PaneImageDecoder.Failure>, in queue: PaneImageDecodeQueue
    ) {
        queue.runningCount -= 1
        queue.transientBytesInFlight -= cost
        let completion = queue.running.removeValue(forKey: ticket)
        queue.startWaiting()
        completion?(ticket, result)
    }
}
