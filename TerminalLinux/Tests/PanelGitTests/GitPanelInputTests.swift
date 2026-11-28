//
//  GitPanelInputTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import WorkspaceModel

@testable import PanelGit

extension PanelGitSuites {
    /// The panel under real input: a presented window, and clicks and keys
    /// injected through XTest, which reach GTK exactly as a person's would — so
    /// what a click on a row's button does to the row, where Tab goes, and
    /// whether Ctrl+Return reaches the text view's own shortcut are checked
    /// against GTK itself rather than against the panel's entry points.
    ///
    /// XTest input sent to the user's desktop would click and type into
    /// whatever is open there, so this runs only when asked to, with
    /// `GIT_PANEL_INPUT=<display>` naming the very display `DISPLAY` names, and
    /// never on `:0`:
    /// `DISPLAY=:88 GIT_PANEL_INPUT=:88 GDK_BACKEND=x11 swift test --filter GitPanelInputTests`.
    @Suite(.serialized, .enabled("GIT_PANEL_INPUT names this isolated display") {
        guard InputDisplay.name != nil else { return false }
        return await TestDisplay.check()
    })
    @MainActor
    struct GitPanelInputTests {
        @Test func clicksAndKeys() async throws {
            let display = try #require(InputDisplay.name)
            let input = try #require(XTestInput(display: display))
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            try repo.write("staged.txt", "s\n")
            try repo.git("add", "staged.txt")

            let harness = PanelHarness()
            defer { harness.close() }
            let window = terminal_gtk_window(harness.window)
            gtk_window_set_decorated(window, 0)
            gtk_window_set_default_size(window, 320, 640)
            gtk_window_present(window)
            #expect(await harness.show(repo.path))
            await spin(400)
            input.focus(harness.window)
            await spin(100)

            // A click on a row opens its diff.
            let changed = try #require(harness.panel.boundRow(for: "changed/README.md"))
            input.click(changed.nameLabel)
            await spin(200)
            #expect(harness.comparisons.map(\.sides) == [.unstaged])

            // A click on the row's own button stages it, and opens nothing.
            input.click(changed.stageButton)
            #expect(await harness.settled())
            await spin(200)
            #expect(harness.comparisons.count == 1)
            #expect(harness.model.stagedEntries.map(\.path).sorted() == ["README.md", "staged.txt"])

            // A click on a section's title collapses it; its bulk button does
            // not.
            let staged = try #require(harness.panel.boundRow(for: "section/staged"))
            input.click(staged.sectionTitle)
            // Past the double-click time, so the next click is a click of its own.
            await spin(600)
            #expect(harness.panel.listState.collapsed.contains(.staged))
            input.click(try #require(harness.panel.boundRow(for: "section/staged")).sectionTitle)
            await spin(600)
            #expect(!harness.panel.listState.collapsed.contains(.staged))

            // The keyboard: arrows move the selection, Return activates the
            // selected row, Menu opens its menu.
            let row = try #require(harness.panel.boundRow(for: "staged/README.md"))
            // The pointer out of the way: in single-click mode a row under it
            // is selected as it hovers, and a keyboard user's pointer is
            // wherever they left it.
            input.moveAway()
            await spin(100)
            gtk_widget_grab_focus(harness.panel.list)
            await spin(100)
            func selectedID() -> String? {
                ListView.selectedPositions(of: harness.panel.list).first.map { harness.panel.store[$0].id }
            }
            for _ in 0..<4 where selectedID() != "staged/README.md" {
                input.key("Down")
                await spin(100)
            }
            #expect(selectedID() == "staged/README.md")
            let opened = harness.comparisons.count
            input.key("Return")
            await spin(200)
            #expect(harness.comparisons.count == opened + 1)
            #expect(harness.comparisons.last?.sides == .staged)
            input.key("Menu")
            await spin(300)
            #expect(harness.panel.menuTarget?.id == "staged/README.md")
            let popover = GitCommitBox.firstDescendant(of: row.root) {
                terminal_object_is_a($0, gtk_popover_menu_get_type()) != 0
            }
            #expect(popover.map { gtk_widget_get_visible($0) != 0 } == true)
            input.key("Escape")
            await spin(300)
            // A dismissed menu leaves no row for the row actions to act on.
            #expect(harness.panel.menuTarget == nil)
            #expect(!harness.panel.actions.isEnabled("row-discard"))

            // A secondary click opens the menu of the row under it.
            let other = try #require(harness.panel.boundRow(for: "staged/staged.txt"))
            input.click(other.nameLabel, button: 3)
            await spin(300)
            #expect(harness.panel.menuTarget?.id == "staged/staged.txt")
            input.key("Escape")
            await spin(300)
            #expect(harness.panel.menuTarget == nil)

            // Tab from a row goes into the row's own buttons.
            gtk_widget_grab_focus(harness.panel.list)
            await spin(100)
            input.key("Tab")
            await spin(100)
            let focus = gtk_root_get_focus(terminal_gtk_root(harness.window))
            let tabTarget = focus.map { String(cString: terminal_object_type_name($0)) } ?? "nothing"
            let inRowButton = focus.map { focused in
                terminal_object_is_a(focused, gtk_button_get_type()) != 0
                    && harness.panel.store.elements.contains { item in
                        harness.panel.boundRow(for: item.id).map { gtk_widget_is_ancestor(focused, $0.root) != 0 } == true
                    }
            } ?? false
            #expect(inRowButton, "Tab from the list focused \(tabTarget)")

            // Typing a message and Ctrl+Return in the real text view commits.
            let textView = harness.panel.commitBox.textView
            input.click(textView)
            await spin(100)
            for letter in "ship" { input.key(String(letter)) }
            await spin(100)
            #expect(harness.panel.commitBox.message == "ship")
            input.key("Return", control: true)
            #expect(await waitUntil { harness.model.operation?.state == .succeeded })
            #expect(await harness.settled())
            #expect(try repo.git("log", "-1", "--format=%s") == "ship")
            #expect(harness.panel.commitBox.message.isEmpty)
        }
    }
}

/// The display named by `GIT_PANEL_INPUT`, when it is the one `DISPLAY`
/// names and one of this user's own Xvfb or Xephyr servers
/// (`GtkTestDisplay.privateDisplayRefusal`).
nonisolated enum InputDisplay {
    static var name: String? {
        let environment = ProcessInfo.processInfo.environment
        guard let named = environment["GIT_PANEL_INPUT"], let display = environment["DISPLAY"],
              named == display, GtkTestDisplay.privateDisplayRefusal(display) == nil
        else { return nil }
        return display
    }
}

// The input itself is `XTestInput`, in `Tests/GtkTestSupport`.
