//
//  SessionRestoreFixtureTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalCoreFixtures
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// The saved windows in TerminalCore's `Tests/Fixtures/SessionRestore`,
/// read from their bytes as Linux reads its session file and restored by
/// `Workspace.restore`: each window comes back with exactly the projects,
/// tabs and panes the fixture says survive, and selects what the shared
/// rule says — the rule TerminalCore's own tests hold the fixtures to.
struct SessionRestoreFixtureTests {
    /// The fixtures this build can restore as written. One that names an
    /// unrestorable pane kind needs a build without that kind; this one
    /// makes every kind a snapshot can name (`hasRestorableContent`), so
    /// that case is the shared rule's alone, in TerminalCore's tests.
    static func restorable() throws -> [SessionRestoreFixture] {
        try SessionRestoreFixture.all().filter(\.unrestorable.isEmpty)
    }

    @Test func everyFixtureButADroppedKindIsReplayedHere() throws {
        let skipped = try SessionRestoreFixture.all().filter { !$0.unrestorable.isEmpty }.map(\.name)
        #expect(skipped == ["dropped-pane-kind"])
        #expect(try Self.restorable().count >= 4)
    }

    @Test(arguments: try SessionRestoreFixtureTests.restorable())
    func eachSavedWindowRestoresToTheSharedSelection(_ fixture: SessionRestoreFixture) throws {
        let windows = try SessionSnapshotFile.decode(try fixture.snapshotData())
        try #require(windows.count == fixture.expected.count, "\(fixture.name): one expectation per saved window")
        for (index, window) in windows.enumerated() {
            let workspace = Workspace()
            let factory = FakeSurfaceFactory()
            workspace.surfaceFactory = factory
            let restored = workspace.restore(from: window)
            defer { workspace.terminateAll() }
            let label = "\(fixture.name), window \(index)"

            // What came back is what the fixture says survives…
            let survivors = fixture.survivors(of: window)
            #expect(restored == !survivors.projects.isEmpty, "\(label)")
            #expect(workspace.projects.map { $0.tabs.map(\.allPanes.count) }
                == survivors.projects.map { $0.tabs.map(\.panes.count) }, "\(label)")

            // …and it selects what the shared rule does.
            #expect(Self.selection(of: workspace) == fixture.expected[index], "\(label)")
        }
    }

    /// The selection `workspace` shows, as the fixture spells one; nil when
    /// it has no project.
    private static func selection(of workspace: Workspace) -> SessionRestoreFixture.Selection? {
        guard let project = workspace.projects.firstIndex(where: { $0.id == workspace.selectedProjectID }) else {
            return nil
        }
        return SessionRestoreFixture.Selection(SessionSnapshot.RestoredSelection(
            project: project,
            tabs: workspace.projects.map { project in project.tabs.firstIndex { $0.id == project.selectedTabID } ?? -1 },
            panes: workspace.projects.map { project in
                project.tabs.map { tab in tab.allPanes.firstIndex { $0.id == tab.focusedPaneID } ?? -1 }
            }
        ))
    }
}

extension SessionRestoreFixture: @retroactive CustomTestStringConvertible {
    public var testDescription: String { name }
}
