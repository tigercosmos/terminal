//
//  BlockingWorkTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore

/// Work that blocks must not take Swift's cooperative threads with it: on a
/// three-core CI runner, panels' Git loads run as detached tasks held every
/// one of them for tens of seconds, and nothing else async ran meanwhile.
struct BlockingWorkTests {
    /// In a process of its own: what it measures is whether anything else
    /// async can run, which in a shared run depends on every other suite.
    @Test func blockingWorkLeavesTheCooperativePoolFree() async {
        await #expect(processExitsWith: .success) {
            exit(await BlockingWorkTests.resumesWhileBlocked() ? 0 : 1)
        }
    }

    /// Whether five short sleeps finish within a second while four times as
    /// many jobs as the machine has cores block for 1.5 s each.
    private static func resumesWhileBlocked() async -> Bool {
        let jobs = ProcessInfo.processInfo.activeProcessorCount * 4
        let started = Date()
        async let blocked: Int = withTaskGroup(of: Int.self) { group in
            for index in 0..<jobs {
                group.addTask {
                    await BlockingWork.run(qos: .utility) {
                        usleep(1_500_000)
                        return index
                    }
                }
            }
            return await group.reduce(0) { $0 + $1 }
        }
        // Meanwhile, async work that needs a cooperative thread to resume.
        try? await Task.sleep(for: .milliseconds(50))
        for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(10)) }
        let meanwhile = Date().timeIntervalSince(started)
        return await blocked == jobs * (jobs - 1) / 2 && meanwhile < 1.0
    }

    @Test func startedWorkRuns() async {
        let done = DispatchSemaphore(value: 0)
        BlockingWork.start(qos: .utility) { done.signal() }
        #expect(await BlockingWork.run(qos: .userInitiated) { done.wait(timeout: .now() + 5) } == .success)
    }
}
