//
//  DiffTestSupport.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkTestSupport
import TerminalCore
import TestScratch
import Testing

/// Whether GTK could open a display for this test process: GTK alone, no
/// libadwaita, with every GLib and GTK warning and critical the process logs
/// watched — the `g_return_if_fail` checks among them, and GTK's own
/// structured warnings such as a stale text iterator. A test that passed
/// while GTK refused one of its calls once hid a mirror check that checked
/// nothing: an insert at a stale iterator is dropped with a critical, and
/// "the column did not get it" held. (`GtkTestDisplay` and `LogWatch` in
/// `Tests/GtkTestSupport`, which also has the main-loop drain and
/// `waitUntil`.)
enum TestDisplay {
    static let isAvailable: Bool = {
        LogWatch.install(.writer)
        GitIsolation.prepare()
        return GtkTestDisplay.open(adwaita: false)
    }()

    static func check() -> Bool { isAvailable }
}

/// Fails every test of the suite it is on during which GLib logged a
/// warning or a critical: `@Suite(.failsOnGLibProblems)`.
struct FailsOnGLibProblems: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let before = LogWatch.problems.count
        try await function()
        let new = LogWatch.problems.dropFirst(before)
        #expect(new.isEmpty, "GLib logged: \(Array(new))")
    }
}

extension Trait where Self == FailsOnGLibProblems {
    static var failsOnGLibProblems: Self { Self() }
}

/// Set once, before the first Git, for every Git this process starts — the
/// model's included, which gets this process's environment: never the
/// user's or the system's configuration, nor the attributes and ignore file
/// Git reads from `~/.config/git` even then; and a home and XDG directories
/// of its own for GTK and fontconfig (`TestIsolation`).
enum GitIsolation {
    static func prepare() { TestIsolation.prepare(prefix: "shell-diff-home") }
}

// Each test's repository is a `ScratchRepository` (`Tests/TestScratch`),
// made after `GitIsolation`: its identity set locally, left for the system
// to clear, like any temporary file.
extension ScratchRepository {
    static func make() throws -> ScratchRepository {
        GitIsolation.prepare()
        return try make(prefix: "diff-surface")
    }
}
