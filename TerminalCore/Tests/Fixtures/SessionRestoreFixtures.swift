//
//  SessionRestoreFixtures.swift
//  TerminalCore
//

import Foundation
import TerminalCore

/// One saved window set and the selections it restores to:
/// `SessionRestore/cases.json`, which says what each field means.
public nonisolated struct SessionRestoreFixture: Decodable, Sendable {
    /// A selection as the fixture spells it; see
    /// `SessionSnapshot.RestoredSelection`.
    public nonisolated struct Selection: Decodable, Equatable, Sendable, CustomStringConvertible {
        public let project: Int
        public let tabs: [Int]
        public let panes: [[Int]]

        public init(_ selection: SessionSnapshot.RestoredSelection) {
            project = selection.project
            tabs = selection.tabs
            panes = selection.panes
        }

        public var description: String { "project \(project), tabs \(tabs), panes \(panes)" }
    }

    private struct Index: Decodable {
        let cases: [SessionRestoreFixture]
    }

    public let name: String
    public let about: String
    /// The snapshot file, in `SessionRestore/`.
    public let snapshot: String
    /// Pane kinds the restoring build cannot make, by their key in the
    /// snapshot JSON (`PaneContentSnapshot`'s case names).
    public let unrestorable: [String]
    /// The shared rule's selection for each saved window; nil for a window
    /// that restores nothing. Both frontends' restores apply this rule.
    public let expected: [Selection?]

    public static func all() throws -> [SessionRestoreFixture] {
        try ContractFixtures.decode(Index.self, from: "SessionRestore/cases.json").cases
    }

    /// The snapshot file's bytes: what a frontend reads back from its store.
    public func snapshotData() throws -> Data {
        try ContractFixtures.data("SessionRestore/" + snapshot)
    }

    /// What a restore that cannot make `unrestorable` rebuilds of `window`:
    /// a pane of another kind survives, a tab with a surviving pane, a
    /// project with a surviving tab — the rule both frontends' restores
    /// follow, so a replay can compare a real restore against it.
    @MainActor public func survivors(of window: SessionSnapshot) -> SessionSnapshot.Survivors {
        let dropped = Set(unrestorable)
        let projects = window.projects.enumerated().compactMap { index, project -> SessionSnapshot.Survivors.Project? in
            let tabs = project.tabs.enumerated().compactMap { index, tab -> SessionSnapshot.Survivors.Tab? in
                let panes = Self.paneKinds(tab.layout).enumerated()
                    .filter { !dropped.contains($0.element) }.map(\.offset)
                return panes.isEmpty ? nil : SessionSnapshot.Survivors.Tab(savedIndex: index, panes: panes)
            }
            return tabs.isEmpty ? nil : SessionSnapshot.Survivors.Project(savedIndex: index, tabs: tabs)
        }
        return SessionSnapshot.Survivors(projects: projects)
    }

    /// Each pane's kind in tree order, the order `focusedPaneIndex` counts.
    @MainActor public static func paneKinds(_ layout: SessionSnapshot.ProjectSnapshot.LayoutSnapshot) -> [String] {
        switch layout {
        case .pane(let pane):
            // Exhaustive on purpose: a new pane kind has to be named here,
            // and then can be made unrestorable in a fixture.
            switch pane.content {
            case .session: return ["session"]
            case .file: return ["file"]
            case .browser: return ["browser"]
            case .diff: return ["diff"]
            case .commitDiff: return ["commitDiff"]
            case .compare: return ["compare"]
            }
        case .split(_, _, let first, let second):
            return paneKinds(first) + paneKinds(second)
        }
    }
}
