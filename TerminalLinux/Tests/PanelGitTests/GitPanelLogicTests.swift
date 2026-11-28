//
//  GitPanelLogicTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import Testing
import TerminalCore

@testable import PanelGit

extension PanelGitSuites {
    /// The panel's rules over TerminalCore's model, against real throwaway
    /// repositories — no widget, so these run without a display.
    @Suite(.serialized)
    @MainActor
    struct GitPanelLogicTests {
        private func synced(_ path: String) async throws -> GitStatusModel {
            let model = GitStatusModel()
            model.sync(root: .local(path))
            try #require(await settle(model))
            return model
        }

        @Test func statusListsEveryKindOfChange() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("tracked.txt", "one\n")
            try repo.write("gone.txt", "bye\n")
            try repo.write("old-name.txt", "moving\n")
            try repo.write("both.txt", "a\n")
            try repo.commit("Files")

            try repo.write("tracked.txt", "one\ntwo\n")                 // modified, unstaged
            #expect(unlink(repo.file("gone.txt")) == 0)  // deleted
            try repo.write("new.txt", "fresh\n")                        // untracked
            try repo.write("added.txt", "staged\n")
            try repo.git("add", "added.txt")                            // added, staged
            try repo.git("mv", "old-name.txt", "new-name.txt")          // renamed, staged
            try repo.write("both.txt", "b\n")
            try repo.git("add", "both.txt")
            try repo.write("both.txt", "c\n")                           // staged and unstaged

            let model = try await synced(repo.path)
            let staged = Dictionary(uniqueKeysWithValues: model.stagedEntries.map { ($0.path, $0.staged) })
            let changed = Dictionary(uniqueKeysWithValues: model.changedEntries.map { ($0.path, $0.unstaged) })
            #expect(staged == ["added.txt": "A", "new-name.txt": "R", "both.txt": "M"])
            #expect(changed == ["tracked.txt": "M", "gone.txt": "D", "new.txt": "?", "both.txt": "M"])
            #expect(model.stagedEntries.first { $0.path == "new-name.txt" }?.origPath == "old-name.txt")

            let ids = GitListBuilder.rows(model, GitListState()).map(\.id)
            // Sections in macOS's order, a file in two sections under two ids,
            // and the history collapsed by default.
            #expect(ids.first == "section/staged")
            #expect(ids.contains("staged/both.txt") && ids.contains("changed/both.txt"))
            #expect(ids.firstIndex(of: "section/changes")! > ids.firstIndex(of: "staged/both.txt")!)
            #expect(ids.last == "section/history")
            #expect(!ids.contains { $0.hasPrefix("commit/") })
        }

        @Test func filterAndCollapseShapeTheList() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("src/alpha.swift", "a\n")
            try repo.write("src/beta.swift", "b\n")
            let model = try await synced(repo.path)

            var state = GitListState()
            state.filter = "ALPHA"
            let filtered = GitListBuilder.rows(model, state)
            #expect(filtered.map(\.id) == ["section/changes", "changed/src/alpha.swift"])
            // The bulk buttons stand down while a filter hides rows.
            if case .section(_, _, _, _, let isFiltering) = filtered[0].kind { #expect(isFiltering) }

            state.filter = "nothing-matches"
            #expect(GitListBuilder.rows(model, state).map(\.id) == ["placeholder/filter"])

            state = GitListState()
            state.collapsed = [.changes]
            state.expandedCommits = [model.recentCommits[0].hash]
            state.collapsed.remove(.history)
            let ids = GitListBuilder.rows(model, state).map(\.id)
            #expect(ids.contains("section/changes") && !ids.contains("changed/src/alpha.swift"))
            #expect(ids.contains("commit/\(model.recentCommits[0].hash)"))
            #expect(ids.contains { $0.hasPrefix("commit/\(model.recentCommits[0].hash)/") })
        }

        @Test func cleanTreeSaysSo() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            let model = try await synced(repo.path)
            let rows = GitListBuilder.rows(model, GitListState())
            #expect(rows.first?.id == "placeholder/clean")
            #expect(rows.first?.kind == .placeholder(icon: "object-select-symbolic", text: GitText.clean))
            #expect(!GitCommitRules.showSyncButton(model))
        }

        @Test func commitRulesFollowTheMessageAndTheIndex() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "changed\n")
            var model = try await synced(repo.path)

            #expect(!GitCommitRules.canCommit(model, message: "Work", includeAll: false))
            #expect(GitCommitRules.canCommit(model, message: "Work", includeAll: true))
            #expect(!GitCommitRules.canCommit(model, message: "  \n", includeAll: true))
            #expect(GitCommitRules.canAmend(model, message: "Work", includeAll: false))
            #expect(GitCommitRules.commitButtonTitle(model) == GitText.commitStaged)
            #expect(GitCommitRules.placeholder(model) == "Message (stage changes to use Ctrl+Return, or choose Amend)")

            try repo.git("add", "README.md")
            model = try await synced(repo.path)
            #expect(GitCommitRules.canCommit(model, message: "Work", includeAll: false))
            #expect(GitCommitRules.commitButtonTitle(model) == GitText.commitStagedFiles(1))
            #expect(GitCommitRules.placeholder(model) == "Message (Ctrl+Return to commit on “main”)")
            #expect(GitText.commitHelp == "Commit staged changes (Ctrl+Return)")
        }

        @Test func emptyRepositoryHasABranchButNoHead() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository(initialCommit: false)
            try repo.write("first.txt", "1\n")
            let model = try await synced(repo.path)
            #expect(model.isRepo)
            #expect(model.branch == "main")
            #expect(!model.hasHead)
            #expect(model.recentCommits.isEmpty)
            #expect(model.changedEntries.map(\.path) == ["first.txt"])
            // Nothing to amend before the first commit.
            #expect(!GitCommitRules.canAmend(model, message: "First", includeAll: true))
            #expect(GitCommitRules.canCommit(model, message: "First", includeAll: true))
            #expect(GitCommitRules.placeholder(model) == "Message (stage changes to use Ctrl+Return)")
            #expect(GitTracking.text(model) == GitText.unpublishedBranch)
        }

        @Test func plainDirectoryIsNotARepository() async throws {
            let scratch = try Scratch()
            let plain = try scratch.directory("plain")
            let model = try await synced(plain)
            #expect(!model.isRepo)
            #expect(model.statusError == nil)
            #expect(GitTracking.text(model) == nil)
        }

        @Test func detachedHEADCannotPublish() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "two\n")
            try repo.commit("Second")
            try repo.git("checkout", "-q", "--detach", "HEAD~1")
            let model = try await synced(repo.path)
            #expect(model.branch == "detached HEAD")
            #expect(GitTracking.text(model) == GitText.detachedHEADTitle)
            #expect(!GitMenuRules.canPush(model))
            #expect(!GitMenuRules.canSync(model))
            #expect(GitMenuRules.pushEntry(model) == .publish)
        }

        @Test func aheadAndBehindAgainstALocalRemote() async throws {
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
            try mine.git("fetch", "-q")

            let model = try await synced(mine.path)
            #expect(model.upstream == "origin/main")
            #expect(model.ahead == 1)
            #expect(model.behind == 1)
            #expect(GitMenuRules.pushEntry(model) == .push)
            #expect(GitCommitRules.showSyncButton(model))
            #expect(GitCommitRules.syncButtonTitle(model) == "Sync Changes 1↓ 1↑")
            #expect(!GitCommitRules.showCommitButton(model, message: ""))
            #expect(GitListBuilder.rows(model, GitListState()).first?.kind
                == .placeholder(icon: "emblem-synchronizing-symbolic", text: GitText.cleanSyncPending))
        }

        @Test func mergeConflictIsListedAndBlocksCommits() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.git("switch", "-q", "-c", "other")
            try repo.write("README.md", "theirs\n")
            try repo.commit("Theirs")
            try repo.git("switch", "-q", "main")
            try repo.write("README.md", "ours\n")
            try repo.commit("Ours")
            try repo.git(["merge", "other"], allowFailure: true)

            let model = try await synced(repo.path)
            #expect(model.mergeEntries.map(\.path) == ["README.md"])
            #expect(model.repositoryOperation == "Merge in progress")
            let rows = GitListBuilder.rows(model, GitListState())
            #expect(rows.first?.id == "section/merge")
            #expect(rows.dropFirst().first?.kind == .entry(model.mergeEntries[0], .merge, status: "U"))
            #expect(!GitCommitRules.canCommit(model, message: "Merge", includeAll: true))
        }

        @Test func preparedDiscardNoticesAChangedFile() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "edited\n")
            let model = try await synced(repo.path)
            let entry = try #require(model.changedEntries.first)

            let prepared = try #require(model.prepareDiscard(entry))
            #expect(model.isCurrent(prepared))
            // Same size, different bytes: the fingerprint still moves (the
            // change time, at least) — once the kernel's coarse clock has
            // ticked, which a person answering a question always gives it.
            try await Task.sleep(for: .milliseconds(30))
            try repo.write("README.md", "Edited\n")
            #expect(!model.isCurrent(prepared))
            #expect(model.isCurrent(try #require(model.prepareDiscard(entry))))
        }

        @Test func comparisonsMatchMacOS() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("README.md", "changed\n")
            try repo.write("new.txt", "n\n")
            let model = try await synced(repo.path)
            let modified = try #require(model.changedEntries.first { $0.path == "README.md" })
            let untracked = try #require(model.changedEntries.first { $0.path == "new.txt" })
            #expect(GitOpening.comparison(for: modified, kind: .unstaged, model: model)?.sides == .unstaged)
            #expect(GitOpening.comparison(for: modified, kind: .staged, model: model)?.sides == .staged)
            #expect(GitOpening.comparison(for: untracked, kind: .unstaged, model: model)?.sides == .untracked)
            #expect(GitOpening.comparison(for: modified, kind: .unstaged, model: model)?.repository == GitDirectory(repo.path))
            let commit = try #require(model.recentCommits.first)
            let file = try #require(commit.files.first)
            let history = GitOpening.comparison(for: file, in: commit, model: model)
            #expect(history.sides == .commit(oid: commit.hash, parent: nil, shortHash: commit.shortHash))
            #expect(history.path == "README.md")
        }

        /// The discard question's title names the file too, and showed the
        /// name raw while the body was cleaned: a bidirectional override
        /// could make the title name another file than the one discarded,
        /// and a newline could start a sentence of its own.
        @Test func theDiscardTitleShowsNamesAsTheyReallyRead() async throws {
            let scratch = try Scratch()
            let repo = try scratch.repository()
            try repo.write("old\u{202E}txt.exe", "moving\n")
            try repo.commit("A file to rename")
            let spoofed = "invoice\u{202E}fdp.exe"
            try repo.write(spoofed, "a\n")
            try FileManager.default.moveItem(atPath: repo.file("old\u{202E}txt.exe"), toPath: repo.file("new\nname.txt"))
            try repo.git("add", "-N", "new\nname.txt")
            let model = try await synced(repo.path)

            let untracked = try #require(model.changedEntries.first { $0.path == spoofed })
            #expect(GitText.discardTitle(for: untracked) == "Delete invoice\u{FFFD}fdp.exe? Its contents will move to the Trash.")
            let rename = try #require(model.changedEntries.first { $0.isWorktreeRename })
            #expect(GitText.discardTitle(for: rename)
                == "Undo this rename? new\u{240A}name.txt will move to the Trash and old\u{FFFD}txt.exe will be restored.")
        }

        @Test func untrustedTextStaysOnOneLine() {
            #expect(UntrustedText.singleLine("plain branch") == "plain branch")
            // The rule Files and Compare share: a control character shows
            // as its Control Picture, a bidirectional override as U+FFFD.
            #expect(UntrustedText.singleLine("a\nb\u{1b}[31m") == "a\u{240A}b\u{241B}[31m")
            #expect(UntrustedText.singleLine("evil\u{202E}hs.txt") == "evil\u{FFFD}hs.txt")
            #expect(UntrustedText.singleLine("one\u{2028}two") == "one\u{FFFD}two")
            #expect(UntrustedText.multiLine("line one\n\tline two\u{07}") == "line one\n\tline two\u{2407}")
            #expect(GitTracking.referenceName("HEAD -> main") == "main")
            #expect(GitTracking.referenceName("tag: v1.0") == "tag: v1.0")
        }

        @Test func moreMenuOffersWhatTheRepositoryAllows() {
            func labels(_ items: [MenuItemProbe]) -> [String] { items.map(\.label) }
            let editable = GitPanel.moreMenu(GitMoreMenuShape(isEditable: true, push: .publishTo(["a", "b"]), stashCount: 3))
            let flat = MenuItemProbe.flatten(editable)
            #expect(labels(flat).contains(GitText.publishBranchTo))
            #expect(labels(flat).contains("Pop Stash (3)"))
            #expect(flat.contains { $0.action == "git-remote.publish-to" && $0.target == "b" })
            let remote = MenuItemProbe.flatten(GitPanel.moreMenu(GitMoreMenuShape(isEditable: false, push: .push, stashCount: 0)))
            #expect(!remote.contains { $0.action == "git.fetch" })
            #expect(remote.contains { $0.action == "git.copy-repository-path-with-host" })
            #expect(!remote.contains { $0.action == "git.reveal-repository" })
        }

        /// A remote's name is the repository's text: an underscore in it is
        /// shown, not taken for a mnemonic that a key press would choose.
        @Test func remoteNamesInTheMenuMarkNoMnemonic() {
            let items = GitPanel.moreMenu(GitMoreMenuShape(isEditable: true, push: .publishTo(["my_fork", "up\nstream"]), stashCount: 0))
            // The menu GTK is handed, where the escaping happens.
            let menu = Menus.make(items)
            defer { g_object_unref(UnsafeMutableRawPointer(menu)) }
            let remotes = MenuItemProbe.shown(terminal_g_menu_model(UnsafeMutableRawPointer(menu)))
                .filter { $0.action == "git-remote.publish-to" }
            #expect(remotes.map(\.label) == ["my__fork", "up\u{240A}stream"])
            #expect(remotes.map(\.target) == ["my_fork", "up\nstream"])
        }
    }
}

/// A `MenuItem` tree read back for assertions.
struct MenuItemProbe {
    var label: String
    var action: String?
    var target: String?

    /// A `GMenuModel`'s entries the same way, sections and submenus
    /// flattened, with string targets.
    static func shown(_ model: UnsafeMutablePointer<GMenuModel>) -> [MenuItemProbe] {
        func attribute(_ index: Int32, _ name: String) -> String? {
            guard let value = terminal_menu_item_dup_string(model, index, name) else { return nil }
            defer { g_free(value) }
            return String(cString: value)
        }
        return (0..<g_menu_model_get_n_items(model)).flatMap { index -> [MenuItemProbe] in
            var probes: [MenuItemProbe] = []
            if let label = attribute(index, "label") {
                probes.append(MenuItemProbe(label: label, action: attribute(index, "action"), target: attribute(index, "target")))
            }
            for link in ["section", "submenu"] {
                guard let child = g_menu_model_get_item_link(model, index, link) else { continue }
                probes += shown(child)
                g_object_unref(child)
            }
            return probes
        }
    }

    static func flatten(_ items: [GtkInterop.MenuItem]) -> [MenuItemProbe] {
        items.flatMap { item -> [MenuItemProbe] in
            switch item {
            case let .action(label, action, target): [MenuItemProbe(label: label, action: action, target: target)]
            case let .section(children, _): flatten(children)
            case let .submenu(label, children): [MenuItemProbe(label: label)] + flatten(children)
            }
        }
    }
}

