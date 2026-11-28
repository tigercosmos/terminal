//
//  AutomationReadPacer.swift
//  TerminalLinux
//
//  New on Linux. macOS answers `pane.read` on its main thread the same way
//  and paces nothing; see below for why Linux does.
//

import Foundation

/// Takes turns for `pane.read`, so reading terminals can only ever use a
/// share of the main loop, however many clients poll.
///
/// `pane.read` is the one request whose cost grows with what a terminal
/// holds: the surface exports screen and scrollback and the tail is cut
/// from that (`TerminalSession.automationRecentText`), all on the main
/// actor. `terminal +pane wait-output` asks again every 100 ms for up to an
/// hour, and the socket serves sixteen clients at once, so unpaced polling
/// of full terminals kept the main loop busy back to back — typing and
/// drawing stalled for as long as the polling lasted. Every other request
/// costs about the same whatever the terminals hold, and is not paced.
///
/// How: one read at a time, in arrival order, and after each a pause in
/// which nothing reads, sized from what that read cost, so reads take at
/// most `share` of the main loop's time. A read that would wait longer than
/// `maximumWait` for its turn is not queued but answered `busy` at once —
/// well inside the command's five-second timeout, and the command's
/// polling loops ask again.
///
/// Main actor, as the router is. Waiting never holds the main loop: a
/// queued read is a suspended task.
final class AutomationReadPacer {
    /// The most of the main loop's time reads may take, over any stretch.
    let share: Double
    /// The longest a read is kept waiting for its turn.
    let maximumWait: Duration

    private let clock = ContinuousClock()
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var isReading = false
    /// When the pause after the last read ends.
    private var pauseEnd: ContinuousClock.Instant
    /// What a read costs now: the last few, weighted toward the newest.
    private(set) var estimate: Duration = .zero
    private var isResuming = false

    init(share: Double = 0.25, maximumWait: Duration = .seconds(2)) {
        self.share = min(max(share, 0.01), 1)
        self.maximumWait = maximumWait
        pauseEnd = clock.now
    }

    /// Waits for this read's turn. False — at once, without waiting — when
    /// the turn is further off than `maximumWait`: the caller answers
    /// `busy`. After true the caller must call `end(cost:)` exactly once.
    func begin() async -> Bool {
        let now = clock.now
        if !isReading, queue.isEmpty, now >= pauseEnd {
            isReading = true
            return true
        }
        // Everyone ahead reads, then pauses: each turn takes a read's cost
        // over `share`.
        let ahead = queue.count + (isReading ? 1 : 0)
        let pending = pauseEnd > now ? pauseEnd - now : .zero
        guard pending + estimate * (Double(ahead) / share) <= maximumWait else { return false }
        await withCheckedContinuation { continuation in
            queue.append(continuation)
            // Arriving in a pause, behind no read: nothing else would
            // hand out the turn when the pause ends.
            if !isReading { resumeNextAfterPause() }
        }
        return true
    }

    /// The read whose turn `begin()` gave has finished, having cost `cost`
    /// of main-loop time; the next one's turn comes after the pause.
    func end(cost: Duration) {
        estimate = estimate == .zero ? cost : estimate * 0.5 + cost * 0.5
        // The pause in which reads let the main loop do everything else:
        // a read's cost over `share`, less the read itself. Never longer
        // than a read may wait, so one slow read cannot shut out the rest.
        let pause = min(cost * (1 / share - 1), maximumWait)
        pauseEnd = clock.now + pause
        isReading = false
        resumeNextAfterPause()
    }

    /// Reads waiting for their turn, for the tests.
    var waitingCount: Int { queue.count }

    private func resumeNextAfterPause() {
        guard !queue.isEmpty, !isResuming else { return }
        isResuming = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let wait = pauseEnd - clock.now
            if wait > .zero { try? await Task.sleep(for: wait) }
            isResuming = false
            // A read that arrived during the pause found the queue full and
            // waits in it, so the queue is never jumped.
            guard !isReading, !queue.isEmpty else { return }
            isReading = true
            queue.removeFirst().resume()
        }
    }
}
