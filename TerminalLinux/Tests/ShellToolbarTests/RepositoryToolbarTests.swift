//
//  RepositoryToolbarTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import GtkTestSupport
import Testing
import TerminalCore
import TestScratch
import WorkspaceModel

@testable import ShellToolbar

extension ShellToolbarSuites {
    /// The bar over throwaway repositories: built without presenting a
    /// window, its model pointed at a directory as the app's panel host
    /// would, and read back from its widgets and from what Git left on disk.
    @Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
    @MainActor
    struct RepositoryToolbarTests {
        /// A bar beside an open project, on `visibility`, its model at `path`.
        private func makeToolbar(
            at path: String, visibility: ToolbarVisibility = .auto
        ) async -> RepositoryToolbar {
            let toolbar = RepositoryToolbar(model: GitStatusModel())
            g_object_ref_sink(UnsafeMutableRawPointer(toolbar.widget))
            toolbar.hasProject = true
            toolbar.visibility = visibility
            toolbar.model.sync(root: .local(path))
            _ = await settle(toolbar.model)
            drainMainLoop()
            return toolbar
        }

        private func close(_ toolbar: RepositoryToolbar, problemsBefore: Int) {
            gtk_widget_unparent(toolbar.widget)
            g_object_unref(UnsafeMutableRawPointer(toolbar.widget))
            drainMainLoop()
            #expect(LogWatch.problems.count == problemsBefore, "GLib warnings: \(LogWatch.problems.dropFirst(problemsBefore))")
        }

        // MARK: Showing

        @Test func showsTheBranchAndTheLineCounts() async throws {
            let problems = LogWatch.problems.count
            let repo = try Scratch().repository()
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }

            #expect(isVisible(toolbar.widget))
            #expect(isVisible(toolbar.branchButton) && isVisible(toolbar.changesButton))
            #expect(!isVisible(toolbar.noRepositoryButton))
            #expect(labelText(toolbar.branchLabel) == "main")
            #expect(isVisible(toolbar.cleanLabel) && isVisible(toolbar.cleanDot))
            #expect(!isVisible(toolbar.addedLabel))

            // What a command finishing makes the app do: re-read.
            try repo.write("README.md", "hello\nworld\nagain\n")
            toolbar.model.refresh()
            #expect(await settle(toolbar.model))
            #expect(await waitUntil { isVisible(toolbar.addedLabel) })
            #expect(labelText(toolbar.addedLabel) == "+2")
            #expect(labelText(toolbar.removedLabel) == "−0")
            #expect(!isVisible(toolbar.cleanLabel))
        }

        @Test func autoHidesOutsideARepositoryAndAlwaysShowSaysSo() async throws {
            let problems = LogWatch.problems.count
            let plain = try Scratch().directory("plain")
            let toolbar = await makeToolbar(at: plain)
            defer { close(toolbar, problemsBefore: problems) }

            #expect(!toolbar.model.isRepo)
            #expect(!isVisible(toolbar.widget), "Auto shows nothing outside a repository")
            toolbar.visibility = .always
            #expect(isVisible(toolbar.widget))
            #expect(isVisible(toolbar.noRepositoryButton) && !isVisible(toolbar.branchButton))
            #expect(labels(in: toolbar.noRepositoryButton).contains(ToolbarText.noRepository))
            toolbar.hasProject = false
            #expect(!isVisible(toolbar.widget), "no project, no bar")
            toolbar.hasProject = true
            toolbar.visibility = .hide
            #expect(!isVisible(toolbar.widget))
        }

        @Test func noButtonTakesTheKeyboardOnClick() async throws {
            let problems = LogWatch.problems.count
            let repo = try Scratch().repository()
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }
            #expect(gtk_widget_get_focusable(toolbar.widget) == 0)
            for button in [toolbar.branchButton, toolbar.changesButton, toolbar.noRepositoryButton, toolbar.failureButton] {
                #expect(gtk_widget_get_focus_on_click(button) == 0)
            }
            // The menu buttons' own toggles, which are what a click lands on.
            for button in [toolbar.branchButton, toolbar.failureButton] {
                let toggle = try #require(gtk_widget_get_first_child(button))
                #expect(gtk_widget_get_focus_on_click(toggle) == 0)
            }
        }

        @Test func theChangesButtonOpensTheGitPanelAndHideHides() async throws {
            let problems = LogWatch.problems.count
            let repo = try Scratch().repository()
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }
            var toggles = 0
            var hides = 0
            toolbar.onToggleGitPanel = { toggles += 1 }
            toolbar.onHide = { hides += 1 }
            click(toolbar.changesButton)
            #expect(toggles == 1)
            #expect(Widgets.activateAction(toolbar.widget, "toolbar.hide"))
            #expect(hides == 1)
        }

        // MARK: The switcher

        @Test func theSwitcherFiltersAndReturnSwitches() async throws {
            let problems = LogWatch.problems.count
            let repo = try Scratch().repository(branches: ["base", "feature-one", "feature-two"])
            try repo.git("config", "init.defaultBranch", "main")
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }
            let switcher = toolbar.switcher

            toolbar.openSwitcher()
            switcher.applyFilter()
            #expect(switcher.shown.first == "main", "the current branch first: \(switcher.shown)")
            #expect(Set(switcher.shown) == ["main", "base", "feature-one", "feature-two"])
            // The current branch is listed, not offered: the keyboard starts
            // on the next one.
            let currentRow = try #require(switcher.row(at: 0))
            #expect(!isSensitive(currentRow))
            #expect(switcher.firstChoosableRow() == switcher.row(at: 1))

            gtk_editable_set_text(terminal_gtk_editable(switcher.search), "FEATURE")
            #expect(switcher.shown == ["feature-one", "feature-two"])
            // Two left: Return switches to neither.
            switcher.submit()
            #expect(!toolbar.model.isBusy && toolbar.model.branch == "main")

            gtk_editable_set_text(terminal_gtk_editable(switcher.search), "two")
            #expect(switcher.shown == ["feature-two"])
            switcher.submit()
            #expect(await waitUntil { toolbar.model.branch == "feature-two" && !toolbar.model.isBusy })
            #expect(try repo.git("rev-parse", "--abbrev-ref", "HEAD") == "feature-two")
            #expect(labelText(toolbar.branchLabel) == "feature-two")
            #expect(!isVisible(toolbar.failureButton))

            gtk_editable_set_text(terminal_gtk_editable(switcher.search), "zz")
            #expect(switcher.shown.isEmpty)
            #expect(isVisible(switcher.emptyLabel) && !isVisible(switcher.scrolled))
            #expect(labelText(switcher.emptyLabel) == ToolbarText.noMatches)
        }

        @Test func aRowSwitchesAndTheDefaultBranchIsBadged() async throws {
            let problems = LogWatch.problems.count
            let scratch = try Scratch()
            let origin = try scratch.repository("origin", branches: ["topic"])
            let repo = ScratchRepository(root: scratch.base.appendingPathComponent("clone"))
            try ScratchRepository(root: scratch.base).git("clone", "-q", origin.path, "clone")
            try repo.git("branch", "topic", "origin/topic")
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }
            let switcher = toolbar.switcher
            toolbar.openSwitcher()
            switcher.applyFilter()
            #expect(toolbar.model.defaultBranch == "main")
            let mainIndex = try #require(switcher.shown.firstIndex(of: "main"))
            let mainRow = try #require(switcher.row(at: mainIndex))
            #expect(labels(in: mainRow).contains(ToolbarText.defaultBadge))
            let topicIndex = try #require(switcher.shown.firstIndex(of: "topic"))
            let topicRow = try #require(switcher.row(at: topicIndex))
            #expect(!labels(in: topicRow).contains(ToolbarText.defaultBadge))
            #expect(isSensitive(topicRow))

            switcher.activateRow(at: topicIndex)
            #expect(await waitUntil { toolbar.model.branch == "topic" && !toolbar.model.isBusy })
            #expect(try repo.git("rev-parse", "--abbrev-ref", "HEAD") == "topic")
        }

        @Test func aFailedSwitchShowsGitsMessageUntilDismissed() async throws {
            let problems = LogWatch.problems.count
            let repo = try Scratch().repository()
            try repo.git("switch", "-q", "-c", "other")
            try repo.write("README.md", "on other\n")
            try repo.git("commit", "-q", "-am", "Other")
            try repo.git("switch", "-q", "main")
            // An edit `git switch` would have to overwrite: it refuses.
            try repo.write("README.md", "local edit\n")
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }

            toolbar.openSwitcher()
            toolbar.switchBranch(to: "other")
            #expect(await waitUntil { !toolbar.model.isBusy && isVisible(toolbar.failureButton) })
            #expect(toolbar.model.branch == "main")
            #expect(labelText(toolbar.failureOutput).contains("would be overwritten"), "\(labelText(toolbar.failureOutput))")
            #expect(labelText(toolbar.failureLabel).contains("other"))

            click(toolbar.dismissButton)
            #expect(!isVisible(toolbar.failureButton))
            #expect(toolbar.model.operation == nil, "dismissed from the model, so from the Git panel too")
        }

        /// The list belongs to the repository it was opened for. The pane
        /// moving to another repository with a branch of the same name
        /// while it is open — both have `develop` and stand on `main`, so
        /// nothing in the list changes — does not switch that one instead.
        @Test func aChoiceMadeAfterThePaneMovedToAnotherRepositoryIsRefused() async throws {
            let problems = LogWatch.problems.count
            let scratch = try Scratch()
            let first = try scratch.repository("first", branches: ["develop"])
            let second = try scratch.repository("second", branches: ["develop"])
            let toolbar = await makeToolbar(at: first.path)
            defer { close(toolbar, problemsBefore: problems) }
            let switcher = toolbar.switcher
            toolbar.openSwitcher()
            switcher.applyFilter()
            let develop = try #require(switcher.shown.firstIndex(of: "develop"))

            toolbar.model.sync(root: .local(second.path))
            #expect(await settle(toolbar.model))
            #expect(toolbar.model.repositoryIdentity != toolbar.switcherRepository)
            switcher.activateRow(at: develop)
            #expect(!toolbar.model.isBusy, "nothing started")
            try await Task.sleep(for: .milliseconds(200))
            #expect(try second.git("rev-parse", "--abbrev-ref", "HEAD") == "main")
            #expect(try first.git("rev-parse", "--abbrev-ref", "HEAD") == "main")

            // Opened again, the list is the second repository's, and a
            // choice from it switches there.
            toolbar.openSwitcher()
            switcher.applyFilter()
            switcher.activateRow(at: try #require(switcher.shown.firstIndex(of: "develop")))
            #expect(await waitUntil { toolbar.model.branch == "develop" && !toolbar.model.isBusy })
            #expect(try second.git("rev-parse", "--abbrev-ref", "HEAD") == "develop")
            #expect(try first.git("rev-parse", "--abbrev-ref", "HEAD") == "main")
        }

        /// codex-N 2: the pin was the repository's path alone, so a
        /// repository replaced at that path — its `.git` swapped for
        /// another's, both with `develop`, both on `main` — counted as the
        /// one the list was opened for, and a choice from the old list
        /// switched the new one. The list now closes and the choice is
        /// refused.
        @Test func aChoiceAfterTheRepositoryWasReplacedAtItsPathIsRefused() async throws {
            let problems = LogWatch.problems.count
            let scratch = try Scratch()
            let repo = try scratch.repository("project", branches: ["develop"])
            let replacement = try scratch.repository("replacement", branches: ["develop"])
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }
            toolbar.openSwitcher()
            toolbar.switcher.applyFilter()
            let develop = try #require(toolbar.switcher.shown.firstIndex(of: "develop"))
            let pinned = toolbar.switcherRepository

            try FileManager.default.moveItem(atPath: repo.path + "/.git", toPath: repo.path + "/.git-old")
            try FileManager.default.moveItem(atPath: replacement.path + "/.git", toPath: repo.path + "/.git")
            toolbar.model.refresh()
            #expect(await settle(toolbar.model))
            #expect(toolbar.model.isRepo && toolbar.model.repositoryIdentity != pinned)
            toolbar.switcher.activateRow(at: develop)
            #expect(!toolbar.model.isBusy, "nothing started")
            try await Task.sleep(for: .milliseconds(200))
            #expect(try repo.git("rev-parse", "--abbrev-ref", "HEAD") == "main")
        }

        @Test func aBranchNameCannotReorderOrBreakTheBar() async throws {
            let problems = LogWatch.problems.count
            // Git allows a bidirectional override in a ref name.
            let repo = try Scratch().repository()
            try repo.git("switch", "-q", "-c", "invoice\u{202E}fdp.exe")
            let toolbar = await makeToolbar(at: repo.path)
            defer { close(toolbar, problemsBefore: problems) }
            #expect(labelText(toolbar.branchLabel) == "invoice\u{FFFD}fdp.exe")
            toolbar.openSwitcher()
            switcher(toolbar).applyFilter()
            let row = try #require(switcher(toolbar).row(at: 0))
            #expect(labels(in: row).contains("invoice\u{FFFD}fdp.exe"))
        }

        @Test func anotherMachinesRepositoryListsBranchesButOffersNone() async throws {
            let problems = LogWatch.problems.count
            let switcher = ToolbarBranchSwitcher()
            g_object_ref_sink(UnsafeMutableRawPointer(switcher.popover))
            defer {
                g_object_unref(UnsafeMutableRawPointer(switcher.popover))
                drainMainLoop()
                #expect(LogWatch.problems.count == problems)
            }
            switcher.load(branches: ["main", "dev"], current: "main", defaultBranch: nil, canSwitch: false, readOnlyHost: "dev\nbox")
            switcher.applyFilter()
            #expect(switcher.shown == ["main", "dev"])
            #expect(switcher.firstChoosableRow() == nil)
            #expect(isVisible(switcher.note))
            #expect(labelText(switcher.note) == ToolbarText.readOnly(host: "dev\u{240A}box"))
            var switched: [String] = []
            switcher.onSwitch = { switched.append($0) }
            gtk_editable_set_text(terminal_gtk_editable(switcher.search), "dev")
            switcher.submit()
            #expect(switched.isEmpty)
        }

        private func switcher(_ toolbar: RepositoryToolbar) -> ToolbarBranchSwitcher { toolbar.switcher }
    }
}
