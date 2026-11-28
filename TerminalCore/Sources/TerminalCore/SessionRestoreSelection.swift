//
//  SessionRestoreSelection.swift
//  TerminalCore
//

import Foundation

/// Which project, tab and pane a window selects after a restore — one rule
/// for every frontend, so a window reopens on the same item wherever it was
/// saved and whichever build restores it.
///
/// A snapshot's selections are positions in what was *saved*:
/// `selectedProjectIndex` among the window's projects, `selectedTabIndex`
/// among a project's tabs, `focusedPaneIndex` among a tab's panes in tree
/// order. A restore can rebuild less than that — a pane of a kind the build
/// cannot make, and with it a tab left with no pane, or a project left with
/// no tab — so each saved position is mapped onto what survived rather than
/// applied to the rebuilt list as it stands: a dropped item before the
/// selected one would otherwise move the selection onto its neighbour.
///
/// The rule, at every level (`survivingPosition`): a selected item that
/// survived stays selected; one that was dropped hands the selection to the
/// next survivor, else the last — where closing it would have moved the
/// selection. A position outside what was saved, which only a damaged or
/// hand-edited file holds, lands on the first or last survivor. A project
/// that saved no selected tab selects its last restored tab, which both
/// frontends have always done (appending a tab selects it); a window that
/// saved no selected project selects its first.
extension SessionSnapshot {
    /// What a restore rebuilt from one window, as positions in the snapshot:
    /// each project that survived, with each of its tabs that survived, with
    /// the tree-order positions of that tab's panes that survived. Ascending
    /// and non-empty at every level — an item with nothing under it did not
    /// survive.
    public nonisolated struct Survivors: Equatable, Sendable {
        public nonisolated struct Tab: Equatable, Sendable {
            /// The tab's position in its saved project's `tabs`.
            public var savedIndex: Int
            /// The tree-order positions, among the saved tab's panes, of
            /// those restored.
            public var panes: [Int]

            public init(savedIndex: Int, panes: [Int]) {
                self.savedIndex = savedIndex
                self.panes = panes
            }
        }

        public nonisolated struct Project: Equatable, Sendable {
            /// The project's position in the snapshot's `projects`.
            public var savedIndex: Int
            public var tabs: [Tab]

            public init(savedIndex: Int, tabs: [Tab]) {
                self.savedIndex = savedIndex
                self.tabs = tabs
            }
        }

        public var projects: [Project]

        public init(projects: [Project]) {
            self.projects = projects
        }
    }

    /// The selection to apply to a restored window, as positions in what was
    /// rebuilt: `tabs` and `panes` run parallel to `Survivors.projects` and
    /// to each project's `tabs`.
    public nonisolated struct RestoredSelection: Equatable, Sendable {
        /// The project to select, among the rebuilt projects.
        public var project: Int
        /// For each rebuilt project, the tab to select among its rebuilt tabs.
        public var tabs: [Int]
        /// For each rebuilt project, for each of its rebuilt tabs, the pane to
        /// focus among that tab's rebuilt panes, in tree order.
        public var panes: [[Int]]

        public init(project: Int, tabs: [Int], panes: [[Int]]) {
            self.project = project
            self.tabs = tabs
            self.panes = panes
        }
    }

    /// The selection a window restored from this snapshot applies, given
    /// what survived of it; nil when nothing did, and the window has nothing
    /// to show. `survivors` must describe this snapshot: a position it does
    /// not hold, or a survivor with nothing under it, is the caller's bug
    /// and traps.
    public func restoredSelection(_ survivors: Survivors) -> RestoredSelection? {
        guard !survivors.projects.isEmpty else { return nil }
        let tabs = survivors.projects.map { survivor -> Int in
            guard let selected = projects[survivor.savedIndex].selectedTabIndex else {
                precondition(!survivor.tabs.isEmpty, "a surviving project has a surviving tab")
                return survivor.tabs.count - 1
            }
            return Self.survivingPosition(of: selected, among: survivor.tabs.map(\.savedIndex))
        }
        let panes = survivors.projects.map { survivor in
            survivor.tabs.map { tab in
                let saved = projects[survivor.savedIndex].tabs[tab.savedIndex]
                return Self.survivingPosition(of: saved.focusedPaneIndex, among: tab.panes)
            }
        }
        let project = selectedProjectIndex.map {
            Self.survivingPosition(of: $0, among: survivors.projects.map(\.savedIndex))
        } ?? 0
        return RestoredSelection(project: project, tabs: tabs, panes: panes)
    }

    /// Where saved item `index` sits once only `survivors` — saved
    /// positions, ascending, not empty — are left: its own position when it
    /// survived, else the next survivor's, else the last's.
    public nonisolated static func survivingPosition(of index: Int, among survivors: [Int]) -> Int {
        precondition(!survivors.isEmpty, "a selection needs a survivor to land on")
        return min(survivors.filter { $0 < index }.count, survivors.count - 1)
    }
}
