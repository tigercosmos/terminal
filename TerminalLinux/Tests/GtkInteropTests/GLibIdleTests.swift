//
//  GLibIdleTests.swift
//  TerminalLinux
//

import CGtk
import GtkTestSupport
import Testing

@testable import GtkInterop

/// `GLibIdle` on GLib's default main context, which needs no display.
@Suite(.serialized)
struct GLibIdleTests {
    @Test func callsInOneTurnRunOnceWithTheLastAction() {
        let idle = GLibIdle()
        let runs = Log<String>()
        idle.schedule { runs.append("first") }
        idle.schedule { runs.append("second") }
        #expect(idle.isPending)
        #expect(runs.entries.isEmpty, "nothing until the main loop turns")

        drainMainLoop()
        #expect(runs.entries == ["second"])
        #expect(!idle.isPending)
        drainMainLoop()
        #expect(runs.entries == ["second"])
    }

    @Test func anActionThatSchedulesAgainRunsInALaterTurn() {
        let idle = GLibIdle()
        let runs = Log<Int>()
        idle.schedule {
            runs.append(1)
            idle.schedule { runs.append(2) }
        }
        drainMainLoop()
        #expect(runs.entries == [1, 2])
    }

    @Test func cancelRemovesTheSourceAndItsAction() {
        let idle = GLibIdle()
        let runs = Log<String>()
        idle.schedule { runs.append("cancelled") }
        idle.cancel()
        #expect(!idle.isPending)
        idle.cancel()
        drainMainLoop()
        #expect(runs.entries.isEmpty)

        idle.schedule { runs.append("after") }
        drainMainLoop()
        #expect(runs.entries == ["after"])
    }

    /// The source holds the instance weakly: one whose owner let it go runs
    /// nothing, and keeps nothing alive.
    @Test func aDroppedInstanceRunsNothing() {
        let runs = Log<String>()
        weak var gone: GLibIdle?
        do {
            let idle = GLibIdle()
            gone = idle
            idle.schedule { runs.append("dropped") }
        }
        #expect(gone == nil)
        drainMainLoop()
        #expect(runs.entries.isEmpty)
    }

    /// Priorities order the sources whatever order they were added in.
    @Test func higherPrioritiesRunFirst() {
        let runs = Log<String>()
        let high = GLibIdle(priority: G_PRIORITY_HIGH_IDLE)
        GLibIdle.once(priority: G_PRIORITY_LOW) { runs.append("low") }
        GLibIdle.once { runs.append("default") }
        high.schedule { runs.append("high") }
        drainMainLoop()
        #expect(runs.entries == ["high", "default", "low"])
    }

    /// `once` holds its closure until it has run, then releases it.
    @Test func onceRunsItsClosureAndReleasesIt() {
        let runs = Log<String>()
        weak var released: Tracked?
        do {
            let tracked = Tracked("held")
            released = tracked
            GLibIdle.once { runs.append(tracked.name) }
        }
        #expect(released != nil, "held by the source until it runs")
        drainMainLoop()
        #expect(runs.entries == ["held"])
        #expect(released == nil)
    }
}
