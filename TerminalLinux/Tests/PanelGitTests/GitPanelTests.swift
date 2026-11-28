//
//  GitPanelTests.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import GtkTestSupport
import ShellPanels
import Testing
import TerminalCore
import WorkspaceModel

@testable import PanelGit

extension PanelGitSuites {
    /// The panel itself over throwaway repositories: built without presenting a
    /// window, driven through its actions (`git.*`, as menu items and keys reach
    /// them), its rows and its internal entry points, and checked against the
    /// model, its widgets and what Git left on disk.
    @Suite(.serialized, .enabled("needs a display") { await TestDisplay.check() })
    @MainActor
    struct GitPanelTests {
        // MARK: Pages

        @Test func plainDirectoryOffersToInitialize() async throws {
            let scratch = try Scratch()
            let plain = try scratch.directory("plain")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(plain))
            #expect(harness.page == "empty")
            #expect(harness.label(harness.panel.emptyTitle) == GitText.noRepository)
            #expect(harness.isVisible(harness.panel.initializeButton))
            #expect(gtk_widget_get_sensitive(harness.panel.initializeButton) != 0)
            // No branch menu or repository actions for a directory with none.
            #expect(gtk_stack_get_visible_child_name(terminal_gtk_stack(harness.panel.header.titleStack)).map { String(cString: $0) } == "static")
            #expect(!harness.isVisible(harness.panel.header.moreButton))

            click(harness.panel.initializeButton)
            #expect(await waitUntil { harness.model.isRepo })
            #expect(await harness.settled())
            #expect(harness.page == "repository")
            #expect(FileManager.default.fileExists(atPath: plain + "/.git"))
        }

        @Test func noLocationShowsNoRepository() async throws {
            let harness = PanelHarness()
            defer { harness.close() }
            harness.panel.follow(nil)
            harness.panel.setActive(true)
            drainMainLoop()
            #expect(harness.page == "empty")
            // Nowhere to initialize.
            #expect(gtk_widget_get_sensitive(harness.panel.initializeButton) == 0)
        }

        @Test func hiddenPanelReadsNothing() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            let harness = PanelHarness()
            defer { harness.close() }
            harness.panel.follow(PanelLocation(
                root: .local(repo.path), source: .shell, shellDirectory: repo.path, projectID: UUID(), sessionID: UUID()
            ))
            try await Task.sleep(for: .milliseconds(100))
            #expect(!harness.model.isRepo && !harness.model.isRefreshing)
            harness.panel.setActive(true)
            #expect(await harness.settled())
            #expect(harness.model.isRepo)
        }

        // MARK: Staging

        @Test func stageUnstageAndDiscardFromTheRows() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            #expect(harness.page == "repository")
            #expect(harness.rowIDs == ["section/changes", "changed/README.md", "section/history"])

            let changedRow = try #require(harness.panel.boundRow(for: "changed/README.md"))
            #expect(harness.label(changedRow.nameLabel) == "README.md")
            #expect(harness.label(changedRow.statusLabel) == "M")
            #expect(harness.isVisible(changedRow.discardButton) && harness.isVisible(changedRow.stageButton))
            #expect(!harness.isVisible(changedRow.unstageButton))

            click(changedRow.stageButton)
            #expect(await harness.settled())
            #expect(harness.rowIDs == ["section/staged", "staged/README.md", "section/history"])
            #expect(try repo.git("diff", "--cached", "--name-only") == "README.md")

            let stagedRow = try #require(harness.panel.boundRow(for: "staged/README.md"))
            #expect(harness.isVisible(stagedRow.unstageButton) && !harness.isVisible(stagedRow.discardButton))
            click(stagedRow.unstageButton)
            #expect(await harness.settled())
            #expect(harness.rowIDs.contains("changed/README.md"))

            let row = try #require(harness.panel.boundRow(for: "changed/README.md"))
            click(row.discardButton)
            #expect(await waitUntil { !harness.questions.isEmpty })
            #expect(await harness.settled())
            #expect(harness.questions.first?.title == "Discard changes in README.md?")
            #expect(harness.questions.first?.confirmLabel == "Discard Changes")
            #expect(try repo.read("README.md") == "hello\n")
            #expect(harness.model.changedEntries.isEmpty)
        }

        /// A changed file and a file in a commit show the file's coloured
        /// icon between the letter and the name, faded for a deletion, as
        /// macOS's rows.
        @Test func rowsShowTheirFilesIcons() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("Package.swift", "// swift-tools-version: 6.0\n")
            try repo.commit("Add the manifest")
            try repo.write("README.md", "edited\n")
            // Deleted by moving it out of the repository: nothing is removed.
            #expect(rename(repo.file("Package.swift"), try scratch.directory("aside") + "/Package.swift") == 0)
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))

            let readme = try #require(harness.panel.boundRow(for: "changed/README.md"))
            let manifest = try #require(harness.panel.boundRow(for: "changed/Package.swift"))
            #expect(await waitUntil {
                [readme, manifest].allSatisfy { gtk_image_get_storage_type(terminal_gtk_image($0.entryIcon)) == GTK_IMAGE_PAINTABLE }
            })
            let scale = gtk_widget_get_scale_factor(readme.entryIcon)
            #expect(gtk_image_get_paintable(terminal_gtk_image(readme.entryIcon))
                == FileTypeIcons.texture(for: FileTypeIcons.key(forPath: "README.md", size: 13, scale: scale)))
            #expect(gtk_image_get_paintable(terminal_gtk_image(manifest.entryIcon))
                == FileTypeIcons.texture(for: FileTypeIcons.key(forPath: "Package.swift", size: 13, scale: scale)))
            #expect(harness.isVisible(readme.entryIcon) && gtk_widget_get_opacity(readme.entryIcon) == 1)
            #expect(harness.label(manifest.statusLabel) == "D" && gtk_widget_get_opacity(manifest.entryIcon) == 0.6)

            // The latest commit, opened out to its one file.
            harness.panel.activate(try #require(harness.item("section/history")))
            let commit = try #require(harness.model.recentCommits.first)
            harness.panel.activate(try #require(harness.item("commit/\(commit.hash)")))
            #expect(await harness.settled())
            let item = try #require(harness.panel.store.elements.first {
                if case .commitFile = $0.kind { return true }
                return false
            })
            let row = try #require(harness.panel.boundRow(for: item.id))
            #expect(await waitUntil { gtk_image_get_storage_type(terminal_gtk_image(row.fileIcon)) == GTK_IMAGE_PAINTABLE })
            #expect(gtk_image_get_paintable(terminal_gtk_image(row.fileIcon))
                == FileTypeIcons.texture(for: FileTypeIcons.key(forPath: "Package.swift", size: 13, scale: scale)))
        }

        @Test func discardRefusesAFileThatChangedWhileAsking() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            // An agent writes the file while the question is open.
            harness.answer = { _ in
                usleep(30_000)
                try? repo.write("README.md", "agent's work\n")
                return true
            }
            let entry = try #require(harness.model.changedEntries.first)
            harness.panel.requestDiscard(entry)
            #expect(await waitUntil { harness.model.operation != nil })
            #expect(await harness.settled())
            #expect(try repo.read("README.md") == "agent's work\n")
            guard case .failed? = harness.model.operation?.state else {
                Issue.record("expected the stale discard to be refused")
                return
            }
            // The failure banner shows the model's reason.
            #expect(harness.isVisible(harness.panel.failureBanner.widget))
            #expect(harness.label(harness.panel.failureBanner.output).contains("Files changed while the confirmation was open"))

            // Declining discards nothing either.
            harness.answer = { _ in false }
            harness.model.dismissOperation()
            let current = try #require(harness.model.changedEntries.first)
            harness.panel.requestDiscard(current)
            #expect(await waitUntil { harness.questions.count == 2 })
            try await Task.sleep(for: .milliseconds(50))
            #expect(try repo.read("README.md") == "agent's work\n")
            #expect(harness.model.operation == nil)
        }

        /// One destructive question at a time: a second Discard, or Discard
        /// All, asked while one is open would act on another snapshot.
        @Test func discardQuestionsDoNotStack() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            try repo.write("a.txt", "a\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            harness.answer = { _ in false }
            let entries = harness.model.changedEntries
            harness.panel.requestDiscard(try #require(entries.first))
            #expect(harness.panel.isConfirmingDiscard)
            harness.panel.requestDiscard(try #require(entries.last))
            harness.panel.requestDiscardAll()
            #expect(await waitUntil { !harness.panel.isConfirmingDiscard })
            try await Task.sleep(for: .milliseconds(50))
            #expect(harness.questions.count == 1)
            // Answered, the next one may ask.
            harness.panel.requestDiscardAll()
            #expect(await waitUntil { harness.questions.count == 2 && !harness.panel.isConfirmingDiscard })
            #expect(try repo.read("README.md") == "edited\n")
        }

        /// Discard All takes its fingerprints off the main thread, the
        /// section's button spinning meanwhile, and asks once they are in.
        @Test func discardAllPreparesOffTheMainThread() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            let header = try #require(harness.panel.boundRow(for: "section/changes"))
            harness.answer = { _ in false }
            harness.panel.requestDiscardAll()
            // Back at once, with nothing asked yet and the button busy.
            #expect(harness.panel.isPreparingDiscardAll)
            #expect(harness.questions.isEmpty)
            #expect(harness.isVisible(header.sectionSpinner))
            #expect(gtk_widget_get_sensitive(header.sectionPrimary) == 0)
            #expect(await waitUntil { harness.questions.count == 1 && !harness.panel.isConfirmingDiscard })
            drainMainLoop()
            #expect(!harness.panel.isPreparingDiscardAll)
            #expect(!harness.isVisible(header.sectionSpinner))
            #expect(gtk_widget_get_sensitive(header.sectionPrimary) != 0)
        }

        /// Discard All runs on the snapshot its question showed: a file an
        /// agent creates while the question is open is not discarded with
        /// the rest.
        @Test func discardAllLeavesAFileCreatedWhileAsking() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            harness.answer = { _ in
                try? repo.write("late.txt", "agent's work\n")
                return true
            }
            harness.panel.requestDiscardAll()
            #expect(await waitUntil { harness.questions.count == 1 })
            #expect(await waitUntil { (try? repo.read("README.md")) == "hello\n" })
            #expect(await harness.settled())
            #expect(harness.questions[0].body == "README.md")
            #expect(try repo.read("late.txt") == "agent's work\n")
        }

        @Test func discardingAnUntrackedFileMovesItToTheTrash() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            let name = "scratch-\(UUID().uuidString).txt"
            try repo.write(name, "draft\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            let entry = try #require(harness.model.changedEntries.first { $0.path == name })
            harness.panel.requestDiscard(entry)
            #expect(await waitUntil { !repo.exists(name) })
            #expect(await harness.settled())
            #expect(harness.questions.first?.confirmLabel == "Move to Trash")
            #expect(harness.questions.first?.title == "Delete \(name)? Its contents will move to the Trash.")
            // Into the test's own Trash, never the user's.
            #expect(FileManager.default.fileExists(atPath: TestEnvironment.trashed(name)))
        }

        @Test func bulkActionsStageUnstageAndDiscardEverything() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            try repo.write("a.txt", "a\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            #expect(harness.activate("stage-all"))
            #expect(await harness.settled())
            #expect(harness.model.stagedEntries.count == 2 && harness.model.changedEntries.isEmpty)
            #expect(harness.activate("unstage-all"))
            #expect(await harness.settled())
            #expect(harness.model.changedEntries.count == 2)

            // The section button asks once, for exactly what it showed.
            let header = try #require(harness.panel.boundRow(for: "section/changes"))
            #expect(harness.isVisible(header.sectionPrimary) && harness.isVisible(header.sectionSecondary))
            click(header.sectionPrimary)
            #expect(await waitUntil { harness.questions.count == 1 })
            #expect(await harness.settled())
            #expect(harness.questions[0].title == GitText.discardAllTitle(count: 2))
            #expect(harness.model.totalChangeCount == 0)
            #expect(try repo.read("README.md") == "hello\n")
            #expect(!repo.exists("a.txt"))
        }

        // MARK: Committing

        @Test func controlReturnCommitsTheStagedChanges() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            try repo.git("add", "README.md")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            let box = harness.panel.commitBox
            #expect(!harness.isEnabled("commit-primary"))
            #expect(harness.label(box.commitLabel) == GitText.commitStagedFiles(1))
            #expect(harness.isVisible(box.placeholder))

            box.message = "Edit the readme"
            drainMainLoop()
            #expect(!harness.isVisible(box.placeholder))
            #expect(harness.isEnabled("commit-primary"))
            // The text view's own Ctrl+Return.
            #expect(Widgets.activateAction(box.textView, "git-commit-box.commit"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded })
            #expect(await harness.settled())
            #expect(try repo.git("log", "-1", "--format=%s") == "Edit the readme")
            #expect(box.message.isEmpty)
            #expect(harness.model.stagedEntries.isEmpty)
        }

        @Test func commitKeyWithNothingToCommitDoesNothing() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            harness.panel.commitBox.message = "Nothing staged"
            drainMainLoop()
            #expect(Widgets.activateAction(harness.panel.commitBox.textView, "git-commit-box.commit"))
            try await Task.sleep(for: .milliseconds(50))
            #expect(harness.model.operation == nil)
            // The key never turned into a newline in the message.
            #expect(harness.panel.commitBox.message == "Nothing staged")
        }

        @Test func stageAllCommitAndAmend() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("new.txt", "n\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            harness.panel.commitBox.message = "Add new"
            #expect(!harness.isEnabled("commit-staged"))
            #expect(harness.activate("commit-all"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded })
            #expect(await harness.settled())
            #expect(try repo.git("log", "-1", "--format=%s") == "Add new")
            #expect(try repo.git("show", "--name-only", "--format=", "HEAD") == "new.txt")

            harness.panel.commitBox.message = "Add new, reworded"
            #expect(harness.activate("amend"))
            #expect(await waitUntil { harness.panel.commitBox.message.isEmpty })
            #expect(await harness.settled())
            #expect(try repo.git("log", "-1", "--format=%s") == "Add new, reworded")
            #expect(try repo.git("rev-list", "--count", "HEAD") == "2")
        }

        // MARK: Branches

        @Test func createAndSwitchBranches() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            let header = harness.panel.header
            #expect(gtk_stack_get_visible_child_name(terminal_gtk_stack(header.titleStack)).map { String(cString: $0) } == "menu")
            #expect(harness.label(header.branchTitle) == "main")

            harness.branchName = "feature/panel"
            // Create New Branch… is in the list, so the list is open.
            harness.panel.picker.onOpen?()
            harness.panel.picker.onCreate?()
            #expect(await waitUntil { harness.model.branch == "feature/panel" })
            #expect(await harness.settled())
            #expect(harness.label(header.branchTitle) == "feature/panel")

            // The picker lists both, the current one checked and not offered.
            harness.panel.picker.onOpen?()
            #expect(harness.panel.picker.shown == ["feature/panel", "main"])
            let first = try #require(gtk_widget_get_first_child(harness.panel.picker.list))
            #expect(gtk_widget_get_sensitive(first) == 0)
            let second = try #require(gtk_widget_get_next_sibling(first))
            gtk_widget_activate(second)
            #expect(await waitUntil { harness.model.branch == "main" })
            #expect(await harness.settled())
            #expect(try repo.git("branch", "--show-current") == "main")

            // A cancelled prompt creates nothing.
            harness.branchName = nil
            harness.panel.picker.onOpen?()
            harness.panel.picker.onCreate?()
            try await Task.sleep(for: .milliseconds(50))
            #expect(harness.model.operation?.state == .succeeded)
            #expect(try repo.git("branch", "--list").split(separator: "\n").count == 2)
        }

        /// A list belongs to the repository it was opened for. The terminal
        /// moving to another repository with a branch, or remotes, of the
        /// same names while the branch list or the actions menu is open
        /// does not make a choice from it act there.
        @Test func aChoiceFromAListOpenedForAnotherRepositoryIsRefused() async throws {
            let scratch = try Scratch()
            let first = try scratch.repository("first")
            let second = try scratch.repository("second")
            for repo in [first, second] {
                try repo.git("branch", "develop")
                try repo.git("remote", "add", "origin", try scratch.bare("\(repo.root.lastPathComponent)-origin.git").path)
                try repo.git("remote", "add", "fork", try scratch.bare("\(repo.root.lastPathComponent)-fork.git").path)
            }
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(first.path))
            #expect(harness.panel.moreMenuShape?.push == .publishTo(["fork", "origin"]))
            harness.panel.picker.onOpen?()
            harness.panel.moreMenuOpened()
            let develop = try #require(harness.panel.picker.shown.firstIndex(of: "develop"))

            #expect(await harness.show(second.path))
            var row = gtk_widget_get_first_child(harness.panel.picker.list)
            for _ in 0..<develop { row = row.flatMap { gtk_widget_get_next_sibling($0) } }
            gtk_widget_activate(try #require(row))
            let fork = g_variant_new_string("fork")
            #expect(Widgets.activateAction(harness.panel.widget, "git-remote.publish-to", parameter: fork))
            try await Task.sleep(for: .milliseconds(200))
            #expect(!harness.model.isBusy && harness.model.operation == nil, "nothing started")
            #expect(try second.git("branch", "--show-current") == "main")
            #expect(try first.git("branch", "--show-current") == "main")
            #expect(try second.git("for-each-ref", "refs/remotes") == "")

            // Opened again, for the second: a choice acts there.
            harness.panel.moreMenuOpened()
            #expect(Widgets.activateAction(harness.panel.widget, "git-remote.publish-to", parameter: g_variant_new_string("fork")))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(harness.model.upstream == "fork/main")
            harness.panel.picker.onOpen?()
            harness.panel.switchBranch(to: "develop")
            #expect(await waitUntil { harness.model.branch == "develop" && !harness.model.isBusy })
            #expect(try second.git("branch", "--show-current") == "develop")
            #expect(try first.git("branch", "--show-current") == "main")
        }

        /// cursor-N: Create New Branch… from the branch list, and Fetch, Pull,
        /// Push, Sync, Stash and Pop Stash from the actions menu, were not
        /// pinned to the repository the list or menu was opened for, though
        /// a branch and Publish to were: the terminal moving to another
        /// repository while one was open had the choice act there. Each is
        /// now refused, and an open list or menu closes as the model moves.
        @Test func everyChoiceFromAListOrMenuStaysInItsRepository() async throws {
            let scratch = try Scratch()
            let first = try scratch.repository("first")
            let second = try scratch.repository("second")
            let origin = try scratch.bare("second-origin.git")
            try second.git("remote", "add", "origin", origin.path)
            try second.git("push", "-q", "-u", "origin", "main")
            try second.write("loose.txt", "untracked\n")
            let harness = PanelHarness()
            defer { harness.close() }
            gtk_window_present(terminal_gtk_window(harness.window))
            #expect(await harness.show(first.path))

            // Both open, for the first.
            gtk_menu_button_popup(terminal_gtk_menu_button(harness.panel.header.branchButton))
            drainMainLoop()
            #expect(harness.panel.branchListRepository == harness.model.repositoryIdentity)
            #expect(gtk_widget_get_visible(harness.panel.picker.popover) != 0)
            harness.panel.moreMenuOpened()

            #expect(await harness.show(second.path))
            #expect(gtk_widget_get_visible(harness.panel.picker.popover) == 0, "the list closed as the model moved")
            #expect(harness.panel.branchListRepository == nil && harness.panel.moreMenuRepository == nil)
            harness.branchName = "from-the-first-list"
            harness.panel.picker.onCreate?()
            for name in ["fetch", "pull", "push", "sync", "stash"] {
                harness.panel.refreshActions()
                #expect(harness.panel.actions.isEnabled(name), "\(name) is offered in the second")
                #expect(Widgets.activateAction(harness.panel.widget, "git.\(name)"))
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(!harness.model.isBusy && harness.model.operation == nil, "nothing started")
            #expect(try second.git("branch", "--list", "from-the-first-list") == "")
            #expect(try first.git("branch", "--list", "from-the-first-list") == "")
            #expect(second.exists("loose.txt") && harness.model.stashCount == 0)

            // Opened again, for the second: they act there.
            harness.panel.picker.onOpen?()
            harness.panel.picker.onCreate?()
            #expect(await waitUntil { harness.model.branch == "from-the-first-list" && !harness.model.isBusy })
            #expect(await harness.settled())
            harness.panel.moreMenuOpened()
            #expect(Widgets.activateAction(harness.panel.widget, "git.stash"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(harness.model.stashCount == 1)
        }

        /// A repository replaced at the same path — its `.git` swapped for
        /// another's — is another repository: a list opened for the old one
        /// closes, and nothing chosen from it acts in the new one.
        @Test func aRepositoryReplacedAtItsPathIsAnotherRepository() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository("project")
            let replacement = try scratch.repository("replacement")
            try repo.git("branch", "develop")
            try replacement.git("branch", "develop")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            harness.panel.picker.onOpen?()
            let before = harness.model.repositoryIdentity

            try FileManager.default.moveItem(atPath: repo.path + "/.git", toPath: repo.path + "/.git-old")
            try FileManager.default.moveItem(atPath: replacement.path + "/.git", toPath: repo.path + "/.git")
            harness.model.refresh()
            #expect(await harness.settled())
            #expect(harness.model.repositoryIdentity != before)
            harness.panel.switchBranch(to: "develop")
            try await Task.sleep(for: .milliseconds(200))
            #expect(!harness.model.isBusy && harness.model.operation == nil, "nothing started")
            #expect(try repo.git("branch", "--show-current") == "main")
        }

        @Test func branchPromptNeedsAName() async throws {
            var answers: [String?] = []
            let dialog = GitBranchPrompt.make(parent: nil) { answers.append($0) }
            let entry = try #require(GitBranchPrompt.entry(of: dialog))
            let gtkDialog = terminal_gtk_dialog(dialog)
            // Return in an empty field answers nothing.
            gtk_dialog_response(gtkDialog, GitBranchPrompt.createResponse)
            #expect(answers.isEmpty)
            gtk_editable_set_text(terminal_gtk_editable(entry), "  topic  ")
            gtk_dialog_response(gtkDialog, GitBranchPrompt.createResponse)
            drainMainLoop()
            #expect(answers == ["topic"])

            let cancelled = GitBranchPrompt.make(parent: nil) { answers.append($0) }
            gtk_dialog_response(terminal_gtk_dialog(cancelled), GitBranchPrompt.cancelResponse)
            drainMainLoop()
            #expect(answers == ["topic", nil])
        }

        @Test func detachedHEADIsShownAsSuch() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "two\n")
            try repo.commit("Second")
            try repo.git("checkout", "-q", "--detach", "HEAD~1")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            #expect(harness.label(harness.panel.header.branchTitle) == "detached HEAD")
            #expect(harness.label(harness.panel.trackingBar.label) == GitText.detachedHEADTitle)
            #expect(!harness.isEnabled("push"))
            #expect(!harness.isEnabled("sync"))
        }

        // MARK: Remotes

        @Test func fetchPullPushAgainstALocalRemote() async throws {
            let scratch = try Scratch()
            let remote = try scratch.bare()
            let seed = try scratch.repository("seed")
            try seed.git("remote", "add", "origin", remote.path)
            try seed.git("push", "-q", "-u", "origin", "main")
            let mine = try scratch.clone(remote, as: "mine")
            let theirs = try scratch.clone(remote, as: "theirs")

            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(mine.path))
            #expect(harness.label(harness.panel.trackingBar.label) == "origin/main")

            try theirs.write("theirs.txt", "t\n")
            try theirs.commit("Theirs")
            try theirs.git("push", "-q")

            #expect(harness.activate("fetch"))
            // The control that started it shows it.
            #expect(harness.panel.operationTrigger == .moreMenu)
            #expect(await waitUntil { harness.model.operation?.state == .succeeded })
            #expect(await harness.settled())
            #expect(harness.model.behind == 1)
            #expect(harness.isVisible(harness.panel.trackingBar.behindBadge))
            #expect(harness.label(harness.panel.trackingBar.behindBadge) == "↓1")
            #expect(harness.isVisible(harness.panel.commitBox.syncButton))

            #expect(harness.activate("pull"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(harness.model.behind == 0)
            #expect(mine.exists("theirs.txt"))

            try mine.write("mine.txt", "m\n")
            try mine.commit("Mine")
            harness.panel.refresh(.commandFinished)
            #expect(await harness.settled())
            #expect(harness.model.ahead == 1)
            #expect(harness.activate("push"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(harness.model.ahead == 0)
            #expect(try remote.git("log", "-1", "--format=%s", "main") == "Mine")
        }

        @Test func publishAndSyncAgainstALocalRemote() async throws {
            let scratch = try Scratch()
            let remote = try scratch.bare()
            let repo = try scratch.repository()
            try repo.git("remote", "add", "origin", remote.path)
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            #expect(harness.label(harness.panel.trackingBar.label) == GitText.unpublishedBranch)
            #expect(harness.panel.moreMenuShape?.push == .publish)
            #expect(!harness.isEnabled("pull"))

            #expect(harness.activate("push"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(harness.model.upstream == "origin/main")
            #expect(harness.panel.moreMenuShape?.push == .push)

            try repo.write("README.md", "synced\n")
            try repo.commit("To sync")
            harness.panel.refresh(.commandFinished)
            #expect(await harness.settled())
            click(harness.panel.commitBox.syncButton)
            #expect(harness.panel.operationTrigger == .syncButton)
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(try remote.git("log", "-1", "--format=%s", "main") == "To sync")
        }

        @Test func rejectedPushShowsGitsOwnMessage() async throws {
            let scratch = try Scratch()
            let remote = try scratch.bare()
            let seed = try scratch.repository("seed")
            try seed.git("remote", "add", "origin", remote.path)
            try seed.git("push", "-q", "-u", "origin", "main")
            let mine = try scratch.clone(remote, as: "mine")
            let theirs = try scratch.clone(remote, as: "theirs")
            try theirs.write("theirs.txt", "t\n")
            try theirs.commit("Theirs")
            try theirs.git("push", "-q")
            try mine.write("mine.txt", "m\n")
            try mine.commit("Mine")

            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(mine.path))
            #expect(harness.activate("push"))
            #expect(await waitUntil {
                if case .failed? = harness.model.operation?.state { return true }
                return false
            })
            #expect(await harness.settled())
            let banner = harness.panel.failureBanner
            #expect(harness.isVisible(banner.widget))
            #expect(harness.label(banner.title) == "Push failed")
            #expect(harness.label(banner.output).contains("rejected"))
            #expect(harness.isVisible(banner.expandButton))
            click(banner.expandButton)
            #expect(banner.isExpanded)
            click(banner.dismissButton)
            drainMainLoop()
            #expect(harness.model.operation == nil)
            #expect(!harness.isVisible(banner.widget))
        }

        @Test func stashAndPop() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "stash me\n")
            try repo.write("loose.txt", "untracked\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            #expect(!harness.isEnabled("stash-pop"))
            #expect(harness.activate("stash"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(harness.model.totalChangeCount == 0 && harness.model.stashCount == 1)
            #expect(harness.activate("stash-pop"))
            #expect(await waitUntil { harness.model.operation?.state == .succeeded && !harness.model.isBusy })
            #expect(await harness.settled())
            #expect(try repo.read("README.md") == "stash me\n")
            #expect(repo.exists("loose.txt"))
        }

        // MARK: Merges

        @Test func mergeConflictShowsTheBannerAndTheList() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.git("switch", "-q", "-c", "other")
            try repo.write("README.md", "theirs\n")
            try repo.commit("Theirs")
            try repo.git("switch", "-q", "main")
            try repo.write("README.md", "ours\n")
            try repo.commit("Ours")
            try repo.git(["merge", "other"], allowFailure: true)

            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            let banner = harness.panel.operationBanner
            #expect(harness.isVisible(banner.widget))
            #expect(harness.label(banner.title) == "Merge in progress")
            #expect(harness.label(banner.detail) == GitText.resolveConflicts(1))
            #expect(harness.rowIDs.prefix(2) == ["section/merge", "merge/README.md"])
            let row = try #require(harness.panel.boundRow(for: "merge/README.md"))
            #expect(harness.label(row.statusLabel) == "U")
            #expect(gtk_widget_get_tooltip_text(row.stageButton).map { String(cString: $0) } == "Mark Resolved (Stage)")
            #expect(!harness.isEnabled("commit-all"))

            try repo.write("README.md", "resolved\n")
            click(row.stageButton)
            #expect(await harness.settled())
            #expect(harness.model.mergeEntries.isEmpty)
            #expect(harness.label(banner.detail) == GitText.finishOrAbort)
        }

        // MARK: Opening and reading

        @Test func rowsOpenComparisonsAndFiles() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            try repo.write("staged.txt", "s\n")
            try repo.git("add", "staged.txt")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))

            harness.panel.activate(try #require(harness.item("changed/README.md")))
            harness.panel.activate(try #require(harness.item("staged/staged.txt")))
            #expect(harness.comparisons.map(\.sides) == [.unstaged, .staged])
            #expect(harness.comparisons.map(\.path) == ["README.md", "staged.txt"])
            #expect(harness.comparisons[0].repository == GitDirectory(repo.path))

            // The history opens out, a commit to its files, a file to its diff.
            harness.panel.activate(try #require(harness.item("section/history")))
            let commit = try #require(harness.model.recentCommits.first)
            harness.panel.activate(try #require(harness.item("commit/\(commit.hash)")))
            let file = try #require(harness.panel.store.elements.first {
                if case .commitFile = $0.kind { return true }
                return false
            })
            harness.panel.activate(file)
            #expect(harness.comparisons.last?.sides == .commit(oid: commit.hash, parent: nil, shortHash: commit.shortHash))

            // The row menu acts on the row it was opened for.
            harness.panel.menuTarget = harness.item("changed/README.md")
            #expect(harness.activate("row-open-side"))
            #expect(harness.openedFiles.last?.0 == repo.file("README.md"))
            #expect(harness.openedFiles.last?.1 == .side)
            #expect(harness.activate("row-copy-relative-path"))
            #expect(harness.activate("row-copy-path"))
            #expect(harness.activate("row-reveal"))
            #expect(harness.clipboard == ["README.md", repo.file("README.md")])
            #expect(harness.revealed == [repo.file("README.md")])
            // No terminal to insert into.
            #expect(!harness.isEnabled("row-insert-path"))
            #expect(!harness.isEnabled("row-unstage"))
            #expect(harness.isEnabled("row-discard"))
        }

        @Test func historyPagesThirtyAtATime() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            for index in 1...34 {
                try repo.write("README.md", "\(index)\n")
                try repo.commit("Commit \(index)")
            }
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            #expect(harness.model.recentCommits.count == 30)
            harness.panel.activate(try #require(harness.item("section/history")))
            #expect(harness.rowIDs.last == "more")
            let commitRow = try #require(harness.panel.boundRow(for: "commit/\(harness.model.recentCommits[0].hash)"))
            #expect(harness.label(commitRow.subjectLabel) == "Commit 34")
            harness.panel.activate(try #require(harness.item("more")))
            #expect(await waitUntil { harness.model.recentCommits.count == 35 })
            #expect(await harness.settled())
            #expect(harness.rowIDs.last != "more")

            harness.panel.menuTarget = harness.item("commit/\(harness.model.recentCommits[0].hash)")
            #expect(harness.activate("commit-copy-message"))
            #expect(harness.clipboard == ["Commit 34"])
        }

        /// A subject and an author are a person's writing: an emoji's
        /// variation selector and joiners draw as the emoji, not as U+FFFD
        /// beside it, while a bidirectional override still shows. A name —
        /// a branch, a file — still shows every joiner.
        @Test func historyShowsASubjectsEmojiWholeAndItsOverridesVisible() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            let emoji = "\u{2714}\u{FE0F} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} 1\u{FE0F}\u{20E3} "
                + "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F} \u{0915}\u{094D}\u{200D}\u{0937}"
            let author = "Ana \u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}"
            try repo.write("README.md", "emoji\n")
            try repo.git("add", "-A")
            try repo.git("-c", "user.name=\(author)", "commit", "-q", "-m", "Ship \(emoji) \u{202E}gol")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            harness.panel.activate(try #require(harness.item("section/history")))
            let commit = try #require(harness.model.recentCommits.first)
            let row = try #require(harness.panel.boundRow(for: "commit/\(commit.hash)"))
            #expect(harness.label(row.subjectLabel) == "Ship \(emoji) \u{FFFD}gol")
            #expect(harness.label(row.metaLabel).hasPrefix("· \(author) ·"))
            #expect(UntrustedText.singleLine("re\u{200D}lease") == "re\u{FFFD}lease")
            #expect(UntrustedText.singleLineProse("re\u{200D}lease") == "re\u{FFFD}lease", "a joiner between ASCII letters joins nothing")
        }

        @Test func filterNarrowsTheListAndResetsWithTheRepository() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("alpha.txt", "a\n")
            try repo.write("beta.txt", "b\n")
            let other = try scratch.repository("other")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))

            gtk_toggle_button_set_active(terminal_gtk_toggle_button(harness.panel.header.filterButton), 1)
            #expect(harness.panel.isFilterShown)
            gtk_editable_set_text(terminal_gtk_editable(harness.panel.filterEntry), "alp")
            // `search-changed` waits out GTK's typing delay.
            #expect(await waitUntil { harness.panel.listState.filter == "alp" })
            #expect(harness.rowIDs == ["section/changes", "changed/alpha.txt"])
            harness.panel.commitBox.message = "draft for repo"

            #expect(await harness.show(other.path))
            #expect(!harness.panel.isFilterShown)
            #expect(harness.panel.listState.filter.isEmpty)
            #expect(harness.panel.commitBox.message.isEmpty)
        }

        @Test func sectionsCollapse() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            let header = try #require(harness.item("section/changes"))
            harness.panel.activate(header)
            #expect(harness.rowIDs == ["section/changes", "section/history"])
            harness.panel.activate(try #require(harness.item("section/changes")))
            #expect(harness.rowIDs.contains("changed/README.md"))
        }

        @Test func operationEndTellsTheApp() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let harness = PanelHarness()
            defer { harness.close() }
            var notified = 0
            harness.panel.onRepositoryChanged = { [weak panel = harness.panel] in
                notified += 1
                // What the host does: refresh every panel, this one too.
                panel?.refresh(.requested)
            }
            #expect(await harness.show(repo.path))
            #expect(harness.activate("stage-all"))
            #expect(await harness.settled())
            drainMainLoop()
            #expect(notified == 1)
            #expect(!harness.model.isRefreshing)
        }

        @Test func everyIconButtonHasAName() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let harness = PanelHarness()
            defer { harness.close() }
            #expect(await harness.show(repo.path))
            var unnamed: [String] = []
            func walk(_ widget: UnsafeMutablePointer<GtkWidget>) {
                if terminal_object_is_a(widget, gtk_button_get_type()) != 0, gtk_widget_get_visible(widget) != 0,
                   let child = gtk_button_get_child(terminal_gtk_button(widget)),
                   terminal_object_is_a(child, gtk_image_get_type()) != 0,
                   gtk_widget_get_tooltip_text(widget) == nil {
                    unnamed.append(String(cString: terminal_object_type_name(widget)))
                }
                var child = gtk_widget_get_first_child(widget)
                while let current = child {
                    walk(current)
                    child = gtk_widget_get_next_sibling(current)
                }
            }
            walk(harness.panel.widget)
            #expect(unnamed.isEmpty)
            // The commit button's arrow half, a menu button inside libadwaita's
            // split button, is named too.
            let options = try #require(harness.panel.commitBox.optionsButton)
            #expect(gtk_widget_get_tooltip_text(options).map { String(cString: $0) } == GitText.commitOptions)
        }
    }
}

/// A click on `button`, as the user's would land.
@MainActor
func click(_ button: UnsafeMutablePointer<GtkWidget>) {
    terminal_button_emit_clicked(terminal_gtk_button(button))
}

