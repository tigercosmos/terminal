//
//  GitPanelHostTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import ShellInterfaces
import ShellPanels
import Testing
import TerminalCore
import WorkspaceFakes
import WorkspaceModel

@testable import PanelGit

extension PanelGitSuites {
    /// The panel in the frame the app puts it in: registered with a
    /// `PanelHost` over a workspace whose terminal reports its directory, the
    /// way the app wires it (see the wiring lines in the report). Plus, on
    /// request, pictures of it for a person to look at.
    @Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
    @MainActor
    struct GitPanelHostTests {
        @Test func hostDrivesThePanel() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let other = try scratch.repository("other")
            let (workspace, factory) = makeWorkspace()
            let host = PanelHost(workspace: workspace)
            host.services.confirmHandler = { _ in false }
            let panel = GitPanel(services: host.services)
            var refreshes = 0
            panel.onRepositoryChanged = { [weak host] in
                refreshes += 1
                host?.refresh()
            }
            host.register(panel)
            let window = gtk_window_new()!
            gtk_window_set_child(terminal_gtk_window(window), host.widget)
            defer {
                host.close()
                gtk_window_destroy(terminal_gtk_window(window))
                drainMainLoop()
            }

            factory.cd(workspace.selectedSession, to: repo.path)
            workspace.rightPanel = .git
            workspace.isRightPanelVisible = true
            drainMainLoop()
            #expect(await settle(panel.model))
            #expect(panel.model.repoRoot == repo.path)
            #expect(panel.model.changedEntries.map(\.path) == ["README.md"])

            // A command finishing in the terminal refreshes it.
            try repo.write("second.txt", "2\n")
            factory.finishCommand(in: workspace.selectedSession)
            drainMainLoop()
            #expect(await waitUntil { panel.model.changedEntries.count == 2 })

            // The terminal moving moves the panel, and its drafts reset.
            panel.commitBox.message = "for the first repository"
            factory.cd(workspace.selectedSession, to: other.path)
            drainMainLoop()
            #expect(await waitUntil { panel.model.repoRoot == other.path && !panel.model.isRefreshing })
            drainMainLoop()
            #expect(panel.commitBox.message.isEmpty)

            // Hidden, it is told nothing; shown again, it catches up.
            workspace.isRightPanelVisible = false
            drainMainLoop()
            factory.cd(workspace.selectedSession, to: repo.path)
            drainMainLoop()
            try await Task.sleep(for: .milliseconds(50))
            #expect(panel.model.repoRoot == other.path)
            workspace.isRightPanelVisible = true
            drainMainLoop()
            #expect(await waitUntil { panel.model.repoRoot == repo.path && !panel.model.isRefreshing })

            // A finished operation asks the host to refresh everyone, once.
            _ = await settle(panel.model)
            drainMainLoop()
            #expect(Widgets.activateAction(panel.widget, "git.stage-all"))
            #expect(await settle(panel.model))
            drainMainLoop()
            #expect(refreshes == 1)
            #expect(panel.model.stagedEntries.count == 2)
        }

        // MARK: Pictures

        /// Pictures of the panel, not assertions: presented in a window, so it
        /// runs only when asked to, with `GIT_PANEL_SHOTS=<directory>`, and
        /// never on the desktop's display (`:0`):
        /// `DISPLAY=:88 GDK_BACKEND=x11 GIT_PANEL_SHOTS=/tmp/shots swift test --filter GitPanelHostTests`.
        /// Drawn by the window's own renderer into a texture (GSK), so nothing
        /// reads the X server back.
        @Test(.enabled("GIT_PANEL_SHOTS names a directory, on an isolated display") {
            GtkTestDisplay.shotsDirectory(from: "GIT_PANEL_SHOTS") != nil
        })
        func pictures() async throws {
            let directory = try #require(GtkTestDisplay.shotsDirectory(from: "GIT_PANEL_SHOTS"))
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let styles = try #require(StyleSheets())
            styles.loadStatic(".\(CSSClass.sidebar) { background-color: @sidebar_bg; } .terminal-content { background-color: @term_bg; }")

            let scratch = try Scratch()
            let remote = try scratch.bare()
            let repo = try scratch.repository("terminal")
            try repo.git("remote", "add", "origin", remote.path)
            try repo.write("Sources/App/Main.swift", "print(1)\n")
            try repo.write("Sources/App/Panel.swift", "struct Panel {}\n")
            try repo.write("docs/Guide.md", "# Guide\n")
            try repo.commit("Add the app's sources")
            try repo.git("push", "-q", "-u", "origin", "main")
            for (index, subject) in ["Follow the focused terminal", "Draw the change list", "Confirm before discarding"].enumerated() {
                try repo.write("Sources/App/Step\(index).swift", "// \(subject)\n")
                try repo.commit(subject)
            }
            try repo.write("Sources/App/Main.swift", "print(2)\n")
            try repo.write("Sources/App/Panel.swift", "struct Panel { var name = \"git\" }\n")
            try repo.git("add", "Sources/App/Panel.swift")
            try repo.write("notes/todo.txt", "ship it\n")
            #expect(unlink(repo.file("docs/Guide.md")) == 0)

            let (workspace, factory) = makeWorkspace()
            let host = PanelHost(workspace: workspace)
            host.services.confirmHandler = { _ in false }
            host.services.openComparisonHandler = { _ in }
            let panel = GitPanel(services: host.services)
            panel.copyToClipboard = { _ in }
            host.register(panel)
            host.width = 300
            let panes = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: ["terminal-content"])
            gtk_widget_set_hexpand(panes, 1)
            let row = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [panes, host.widget])
            let window = gtk_window_new()!
            gtk_window_set_default_size(terminal_gtk_window(window), 520, 760)
            gtk_window_set_child(terminal_gtk_window(window), row)
            gtk_window_present(terminal_gtk_window(window))
            defer {
                host.close()
                gtk_window_destroy(terminal_gtk_window(window))
                drainMainLoop()
            }
            factory.cd(workspace.selectedSession, to: repo.path)
            workspace.rightPanel = .git
            workspace.isRightPanelVisible = true
            drainMainLoop()
            #expect(await settle(panel.model))

            let manager = adw_style_manager_get_default()
            func scheme(_ dark: Bool) {
                adw_style_manager_set_color_scheme(manager, dark ? ADW_COLOR_SCHEME_FORCE_DARK : ADW_COLOR_SCHEME_FORCE_LIGHT)
                styles.apply(dark
                    ? ThemeColors(terminalBackground: "#1e1e1e", terminalForeground: "#d4d4d4", accent: "#3584e4",
                                  added: "#2ec27e", removed: "#e01b24", sidebarBackground: "#252526")
                    : ThemeColors(terminalBackground: "#ffffff", terminalForeground: "#1e1e1e", accent: "#3584e4",
                                  added: "#26a269", removed: "#c01c28", sidebarBackground: "#f3f3f3"))
            }
            for name in ["light", "dark"] {
                scheme(name == "dark")

                // Changes, the history open, one commit open.
                panel.listState = GitListState()
                panel.commitBox.message = ""
                panel.activate(try #require(panel.store.elements.first { $0.id == "section/history" }))
                if let commit = panel.model.recentCommits.first {
                    panel.activate(try #require(panel.store.elements.first { $0.id == "commit/\(commit.hash)" }))
                }
                await spin(400)
                snapshot(window, to: "\(directory)/git-changes-\(name).png")

                // A message typed, the filter open.
                panel.commitBox.message = "Draw the Git panel"
                panel.setFilterShown(true)
                gtk_editable_set_text(terminal_gtk_editable(panel.filterEntry), "panel")
                await spin(500)
                snapshot(window, to: "\(directory)/git-filter-\(name).png")
                panel.setFilterShown(false)

                // The branch picker, drawn on its own.
                panel.picker.onOpen?()
                await spin(100)
                gtk_menu_button_popup(terminal_gtk_menu_button(panel.header.branchButton))
                await spin(400)
                snapshot(panel.picker.popover, to: "\(directory)/git-branches-\(name).png")
                gtk_menu_button_popdown(terminal_gtk_menu_button(panel.header.branchButton))
            }

            // A failure with its output open (dark).
            try repo.write("conflict.txt", "x\n")
            panel.commitBox.message = ""
            panel.perform(.moreMenu) { $0.pull() }
            _ = await settle(panel.model)
            await spin(100)
            let theirs = try scratch.clone(remote, as: "theirs")
            try theirs.write("theirs.txt", "t\n")
            try theirs.commit("Theirs")
            try theirs.git("push", "-q")
            // Chosen from the actions menu, which pins it to this repository.
            panel.moreMenuOpened()
            _ = Widgets.activateAction(panel.widget, "git.push")
            #expect(await waitUntil {
                if case .failed? = panel.model.operation?.state { return true }
                return false
            })
            _ = await settle(panel.model)
            panel.failureBanner.setExpanded(true)
            await spin(500)
            snapshot(window, to: "\(directory)/git-failure-dark.png")
            panel.model.dismissOperation()

            // A merge in conflict (light).
            scheme(false)
            let merge = try scratch.repository("merge")
            try merge.git("switch", "-q", "-c", "other")
            try merge.write("README.md", "theirs\n")
            try merge.commit("Theirs")
            try merge.git("switch", "-q", "main")
            try merge.write("README.md", "ours\n")
            try merge.commit("Ours")
            try merge.git(["merge", "other"], allowFailure: true)
            factory.cd(workspace.selectedSession, to: merge.path)
            drainMainLoop()
            #expect(await waitUntil { panel.model.repoRoot == merge.path && !panel.model.isRefreshing })
            await spin(400)
            snapshot(window, to: "\(directory)/git-merge-light.png")

            // Commits waiting both ways, nothing changed (light).
            let mine = try scratch.clone(remote, as: "mine")
            try mine.git("reset", "-q", "--hard", "HEAD~1")
            try mine.write("mine.txt", "m\n")
            try mine.commit("Mine")
            factory.cd(workspace.selectedSession, to: mine.path)
            drainMainLoop()
            #expect(await waitUntil { panel.model.repoRoot == mine.path && !panel.model.isRefreshing })
            await spin(400)
            snapshot(window, to: "\(directory)/git-sync-light.png")

            // Not a repository (dark).
            scheme(true)
            factory.cd(workspace.selectedSession, to: try scratch.directory("plain"))
            drainMainLoop()
            #expect(await waitUntil { !panel.model.isRepo && !panel.model.isRefreshing })
            await spin(400)
            snapshot(window, to: "\(directory)/git-empty-dark.png")
        }

        // Before each picture the main loop runs a moment (`spin`), so the
        // window maps, lays out and draws, and the model's work lands.

        private func snapshot(_ widget: UnsafeMutablePointer<GtkWidget>, to path: String) {
            #expect(WidgetSnapshot.savePNG(of: widget, to: path))
        }
    }
}

// The terminals that report what a test says are the shared fakes in
// `Tests/WorkspaceFakes`, with `makeWorkspace`.
