//
//  SessionRestoreSelectionTests.swift
//  TerminalCore
//

import Foundation
import Testing

@testable import TerminalCore
import TerminalCoreFixtures

private typealias Selection = SessionRestoreFixture.Selection

/// The selection a restored window applies, against the saved windows in
/// `Tests/Fixtures/SessionRestore` — the same files the Linux restore is
/// replayed against (`WorkspaceModelTests/SessionRestoreFixtureTests`).
struct SessionRestoreSelectionTests {
    // MARK: - The rule

    @Test func aSurvivorKeepsItsSelectionAndADroppedOneHandsItOn() {
        #expect(SessionSnapshot.survivingPosition(of: 1, among: [0, 1, 2]) == 1)
        // A dropped item before the selected one: still the same item.
        #expect(SessionSnapshot.survivingPosition(of: 1, among: [1, 2]) == 0)
        // The selected item dropped: the next survivor, else the last.
        #expect(SessionSnapshot.survivingPosition(of: 1, among: [0, 2]) == 1)
        #expect(SessionSnapshot.survivingPosition(of: 2, among: [0, 1]) == 1)
        #expect(SessionSnapshot.survivingPosition(of: 0, among: [1, 2]) == 0)
        // Outside what was saved: the first or the last.
        #expect(SessionSnapshot.survivingPosition(of: -3, among: [0]) == 0)
        #expect(SessionSnapshot.survivingPosition(of: 99, among: [0, 4]) == 1)
    }

    @Test func nothingSurvivingSelectsNothing() {
        let snapshot = SessionSnapshot(projects: [], selectedProjectIndex: 0)
        #expect(snapshot.restoredSelection(SessionSnapshot.Survivors(projects: [])) == nil)
    }

    // MARK: - The fixtures

    /// Every saved window restores to the selection the fixture records, and
    /// each fixture file is read the way macOS reads its defaults value.
    @Test(arguments: try SessionRestoreFixture.all())
    func eachSavedWindowRestoresToItsSelection(_ fixture: SessionRestoreFixture) throws {
        let windows = SessionStore.decode(try fixture.snapshotData())
        try #require(windows.count == fixture.expected.count, "\(fixture.name): one expectation per saved window")
        for (index, window) in windows.enumerated() {
            let selection = window.restoredSelection(fixture.survivors(of: window)).map(Selection.init)
            #expect(selection == fixture.expected[index], "\(fixture.name), window \(index)")
        }
    }

    /// The fixture's survivors are what a restore keeps: panes of other
    /// kinds, tabs with a pane left, projects with a tab left.
    @Test func survivorsLeaveOutWhatCannotBeMade() throws {
        let fixture = try #require(try SessionRestoreFixture.all().first { $0.name == "dropped-pane-kind" })
        let window = try #require(SessionStore.decode(try fixture.snapshotData()).first)
        #expect(fixture.survivors(of: window) == SessionSnapshot.Survivors(projects: [
            .init(savedIndex: 1, tabs: [
                .init(savedIndex: 1, panes: [0]),
                .init(savedIndex: 2, panes: [0]),
                .init(savedIndex: 3, panes: [1, 2]),
            ]),
            .init(savedIndex: 2, tabs: [.init(savedIndex: 1, panes: [0])]),
        ]))
    }
}

extension SessionRestoreFixture: CustomTestStringConvertible {
    public var testDescription: String { name }
}
