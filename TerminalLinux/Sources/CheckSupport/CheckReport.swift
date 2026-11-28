//
//  CheckReport.swift
//  TerminalLinux
//

import Foundation

/// A failed step: what was being waited for or checked.
package struct CheckFailure: Error, CustomStringConvertible {
    package let description: String

    package init(_ description: String) {
        self.description = description
    }
}

/// What one run of a check passed and failed, printed as it goes and summed
/// up at the end, the same way in every check program.
///
/// The summary's last line is `PASSED` or `FAILED` alone:
/// scripts/test-linux-display.sh reads that exact line, together with the
/// exit status, to decide the gate.
package final class CheckReport {
    package private(set) var passes = 0
    package private(set) var failures: [String] = []
    /// The step a failure is reported under.
    package var currentStep = ""
    /// Called after each failure is printed, for what a check adds to it
    /// (the pointer check prints the end of its screen).
    package var afterFailure: (@MainActor () -> Void)?

    package init() {}

    package var isClean: Bool { failures.isEmpty }

    /// Runs one step: its name printed, and anything it throws reported as a
    /// failure of it. False when it threw; the failures it reported without
    /// throwing are in `failures`.
    @discardableResult
    package func step(_ name: String, _ body: () async throws -> Void) async -> Bool {
        currentStep = name
        print("== \(name)")
        do {
            try await body()
            return true
        } catch {
            fail("\(error)")
            return false
        }
    }

    package func expect(_ condition: Bool, _ label: String) {
        if condition {
            passes += 1
            print("[ok] \(label)")
        } else {
            fail(label)
        }
    }

    package func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        expect(actual == expected, actual == expected ? label : "\(label): got \(actual), expected \(expected)")
    }

    package func fail(_ message: String) {
        failures.append("\(currentStep): \(message)")
        print("[FAIL] \(currentStep): \(message)")
        afterFailure?()
    }

    /// A failure of the whole run rather than of a step — a refusal to
    /// start, criticals in GLib's log — counted without a step's name.
    package func record(_ failure: String) {
        failures.append(failure)
        print("[FAIL] \(failure)")
    }

    /// Prints the summary: `notes` first, then the counts (with `counted`
    /// after them on the same line), `findings`, each failure, and the
    /// verdict line on its own.
    package func printSummary(notes: [String] = [], counted: String? = nil, findings: [String] = []) {
        print("---- summary ----")
        notes.forEach { print($0) }
        print("checks passed: \(passes), failed: \(failures.count)" + (counted.map { ", \($0)" } ?? ""))
        findings.forEach { print($0) }
        failures.forEach { print("FAILED \($0)") }
        print(failures.isEmpty ? "PASSED" : "FAILED")
    }
}
