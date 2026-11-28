//
//  PaletteFPSCounterTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import Testing
import WorkspaceFakes
import WorkspaceModel

@testable import ShellPalette

/// macOS's Show/Hide FPS Counter: offered once the window that draws the
/// badge has installed its hook, between Toggle Info Panel and Next Tab as
/// in the macOS palette, titled by whether the badge shows.
@Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
struct PaletteFPSCounterTests {
    @Test func theEntryFollowsTheBadgesState() throws {
        let (workspace, _) = makeWorkspace()
        func entry() -> PaletteEntry? {
            PaletteCatalog.commands(for: workspace).first { $0.id == "toggle-fps-counter" }
        }
        #expect(entry() == nil, "no badge to show without the window's hook")

        workspace.setHook({ $0.isFPSCounterVisible.toggle() }, for: .toggleFPSCounter)
        workspace.availablePanels = [.info]
        let shown = try #require(entry())
        #expect(shown.title == "Show FPS Counter" && shown.isEnabled && shown.shortcut == nil)
        let order = PaletteCatalog.commands(for: workspace).map(\.id)
        let index = try #require(order.firstIndex(of: "toggle-fps-counter"))
        #expect(index > 0 && order[index - 1] == "toggle-info" && order[index + 1] == "next-tab")

        shown.action()
        #expect(workspace.isFPSCounterVisible)
        let hide = try #require(entry())
        #expect(hide.title == "Hide FPS Counter")
        hide.action()
        #expect(!workspace.isFPSCounterVisible)
    }
}
