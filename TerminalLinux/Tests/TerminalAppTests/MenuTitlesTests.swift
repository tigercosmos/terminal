//
//  MenuTitlesTests.swift
//  TerminalLinux
//

import GtkInterop
import Testing
import WorkspaceModel

@testable import TerminalApp

/// The main menu's Tabs and Projects lists show each name as every label
/// shows a title (`ShownTitle`), never raw: a terminal's title is a
/// program's, and the user's own names go the same way.
struct MenuTitlesTests {
    @Test func theTabAndProjectEntriesAreShownNeverRaw() {
        let workspace = Workspace()
        let project = workspace.newProject()
        project.rename(to: "pro\u{202E}j")
        project.selectedTab?.rename(to: "ta\u{2066}b ✔️")
        let long = workspace.newProject()
        long.rename(to: String(repeating: "x", count: 1_000_000))
        // The Tabs list is the selected project's.
        workspace.select(projectID: project.id)

        let labels = Self.actionLabels(AppCommands.primaryMenu(for: workspace))
        #expect(labels.contains("ta\u{FFFD}b ✔️"), "\(labels)")
        #expect(labels.contains("pro\u{FFFD}j"), "\(labels)")
        #expect(labels.contains { $0.hasSuffix("…") && $0.unicodeScalars.count == ShownTitle.maximumScalars })
        #expect(!labels.contains { $0.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{2066}" } })
        #expect(project.name == "pro\u{202E}j", "the model keeps the real name")
    }

    private static func actionLabels(_ items: [MenuItem]) -> [String] {
        items.flatMap { item -> [String] in
            switch item {
            case .action(let label, _, _): [label]
            case .section(let items, _), .submenu(_, let items): actionLabels(items)
            }
        }
    }
}
