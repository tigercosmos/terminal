//
//  AppReadLoadTests.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import Testing

@testable import AutomationService

/// `pane.read` polled the way `terminal +pane wait-output` polls it — every
/// 100 ms — by as many clients as the socket admits at once, against the
/// real app with a full scrollback, while a probe measures how long a cheap
/// request waits for the main loop. What the read pacing
/// (`AutomationReadPacer`) is for: polling may slow reads down, never the
/// app.
///
/// Opt-in, like `AppEndToEndTests`, whose launch and isolation it shares,
/// and slower, so it also needs `TERMINAL_E2E_LOAD=1`:
///
///     TERMINAL_E2E_APP=.build/debug/terminal-linux TERMINAL_E2E_DISPLAY=:85 TERMINAL_E2E_LOAD=1 \
///         swift test --filter AppReadLoadTests
@Suite(.serialized, .enabled(
    if: AppRun.configuration != nil && ProcessInfo.processInfo.environment["TERMINAL_E2E_LOAD"] == "1",
    "set TERMINAL_E2E_APP, TERMINAL_E2E_DISPLAY and TERMINAL_E2E_LOAD=1"
))
struct AppReadLoadTests {
    @Test func pollingReadsDoNotStarveTheMainLoop() async throws {
        let (app, display) = try #require(AppRun.configuration)
        let temporary = TemporaryPaths()
        let home = temporary.root.appendingPathComponent("home")
        let work = temporary.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let outside = CommandRun.outside(temporary, home: home)

        let process = try AppRun.launch(app, display: display, environment: outside, directory: work)
        defer {
            AppRun.quit(process, app: app)
            AppRun.sweep(root: temporary.root)
        }
        var bridge: AutomationBridge?
        for _ in 0..<200 where bridge == nil {
            if case .success(let found) = AutomationBridge.discover(environment: outside) { bridge = found }
            try await Task.sleep(for: .milliseconds(100))
        }
        let driver = try #require(bridge)
        let client = LoadClient(socket: driver.socket, token: driver.token)

        let opened = try await CommandRun.run([], environment: outside, directory: work)
        #expect(opened.status == 0, "\(opened.stderr)")
        let state = try await CommandRun.json(["+automation", "queryState"], environment: outside)
        let pane = try #require(state["projects"]?.arrayValue?.last?["tabs"]?.arrayValue?.first?["panes"]?.arrayValue?.first)
        let paneID = try #require(pane["pane_id"]?.stringValue)

        // A full scrollback: more lines than the default 10,000 keeps, each
        // with colour, as a build log has.
        _ = try await CommandRun.json(
            ["+pane", "run", "--pane", paneID, "--", "sh", "-c",
             "i=0; while [ $i -lt 12000 ]; do i=$((i+1)); printf '\\033[3%dmline %06d %s\\033[0m\\n' $((i%7+1)) $i "
                + "'................................................................................'; done; echo filled-$((6*7))"],
            environment: outside
        )
        _ = try await CommandRun.json(
            ["+pane", "wait-output", "--pane", paneID, "--contains", "filled-42", "--timeout", "120000"],
            environment: outside
        )

        let read = ["pane_id": KeroJSONValue.string(paneID), "lines": .number(80), "columns": .number(400)]
        // One read at a time, nothing else asking: what a read costs, and
        // how much of that depends on how many lines were asked for.
        func alone(lines: Int) async throws -> [Double] {
            var params = read
            params["lines"] = .number(Double(lines))
            var times: [Double] = []
            for _ in 0..<10 {
                let sent = params
                let started = Date()
                let response = try await offMain { try client.send("pane.read", sent) }
                #expect(response.ok, "\(String(describing: response.error))")
                times.append(Date().timeIntervalSince(started) * 1_000)
                try await Task.sleep(for: .milliseconds(300))
            }
            return times
        }
        let single = try await alone(lines: 80)
        let one = try await alone(lines: 1)
        let most = try await alone(lines: 500)

        // Fifteen pollers — the sixteenth slot is the probe's — for five
        // seconds, and the probe's cheap request every 50 ms meanwhile.
        let stop = Date().addingTimeInterval(5)
        let outcomes = LoadOutcomes()
        let pollers = (0..<15).map { _ in
            Task.detached {
                while Date() < stop {
                    let response = try? client.send("pane.read", read, timeout: 10)
                    outcomes.record(response)
                    usleep(100_000)
                }
            }
        }
        var probe: [Double] = []
        while Date() < stop {
            let started = Date()
            _ = try await offMain { try? client.send("protocol.info", [:], timeout: 10) }
            probe.append(Date().timeIntervalSince(started) * 1_000)
            try await Task.sleep(for: .milliseconds(50))
        }
        for poller in pollers { await poller.value }

        let report = """
            pane.read alone, ms: median \(Self.percentile(single, 0.5)) max \(single.max() ?? 0); \
            of 1 line \(Self.percentile(one, 0.5)), of 500 lines \(Self.percentile(most, 0.5))
            under 15 pollers: reads answered \(outcomes.served), busy \(outcomes.busy), failed \(outcomes.failed)
            probe round trip, ms: median \(Self.percentile(probe, 0.5)) p95 \(Self.percentile(probe, 0.95)) max \(probe.max() ?? 0) (\(probe.count) probes)
            """
        print(report)
        if let out = ProcessInfo.processInfo.environment["TERMINAL_E2E_LOAD_REPORT"] {
            try? report.write(toFile: out, atomically: true, encoding: .utf8)
        }
        // The main loop stays answerable: a cheap request waits at most
        // about one read, never the queue of every poller's.
        #expect(Self.percentile(probe, 0.95) < max(250, 3 * Self.percentile(single, 0.5)), "\(report)")
        #expect(outcomes.failed == 0, "\(report)")
    }

    static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return (sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))] * 10).rounded() / 10
    }
}

/// Requests with the driver secret, over the trusted client.
nonisolated struct LoadClient: Sendable {
    let socket: String
    let token: String

    func send(_ method: String, _ params: [String: KeroJSONValue], timeout: TimeInterval = 10) throws -> KeroAutomationResponse {
        try AutomationSocketClient.exchange(
            path: socket,
            request: KeroAutomationRequest(
                version: 1, id: UUID().uuidString, method: method, token: token, terminalID: "", params: params
            ),
            timeout: timeout
        )
    }
}

nonisolated final class LoadOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var served = 0
    private(set) var busy = 0
    private(set) var failed = 0

    func record(_ response: KeroAutomationResponse?) {
        lock.lock()
        defer { lock.unlock() }
        if response?.ok == true {
            served += 1
        } else if response?.error?.code == "busy" {
            busy += 1
        } else {
            failed += 1
        }
    }
}
