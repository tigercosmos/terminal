//
//  GitPanel+Actions.swift
//  TerminalLinux
//
//  terminal/RightSidebarView.swift's `moreMenu`, `remoteActions`,
//  `commitMenu`, `GitEntryRow.menu`, `GitSectionHeader`'s context menu and
//  `GitCommitRow`'s at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellPanels
import TerminalCore
import TerminalSurface
import WorkspaceModel

/// What decides the actions menu's entries — not whether they work (that is
/// each action's enabled state) but which entries there are and what they
/// say. The menu is rebuilt only when this changes, so an open menu is not
/// replaced under the pointer by a refresh that changed nothing in it.
struct GitMoreMenuShape: Equatable {
    var isEditable: Bool
    var push: GitMenuRules.PushEntry
    var stashCount: Int
}

extension GitPanel {
    // Every menu item names an action in the panel's `git` group (or
    // `git-remote` for the one that takes a remote's name), installed on the
    // panel's widget: menus opened anywhere inside it — the header's menu
    // buttons, a row's popover — resolve their items through it, and an item
    // greys out when its action is disabled. `refreshActions()` re-reads every
    // enabled state on each render.

    func installActions() {
        func command(_ name: String, enabled: @escaping @MainActor (GitPanel) -> Bool, run: @escaping @MainActor (GitPanel) -> Void) -> ActionCommand {
            ActionCommand(
                name: name,
                isEnabled: { [weak self] in self.map(enabled) ?? false },
                run: { [weak self] in if let self { run(self) } }
            )
        }
        let canWrite: @MainActor (GitPanel) -> Bool = { $0.model.isEditable && $0.model.isRepo && !$0.model.isBusy }
        actions = ActionTable.installLocal([
            // The actions menu, each item pinned to the repository the menu
            // was opened for (`performFromMoreMenu`)
            command("fetch", enabled: { GitMenuRules.canFetch($0.model) }) { $0.performFromMoreMenu { $0.fetch() } },
            command("pull", enabled: { GitMenuRules.canPull($0.model) }) { $0.performFromMoreMenu { $0.pull() } },
            command("push", enabled: { GitMenuRules.canPush($0.model) }) { $0.performFromMoreMenu { $0.push() } },
            command("sync", enabled: { GitMenuRules.canSync($0.model) }) { $0.performFromMoreMenu { $0.syncChanges() } },
            command("stash", enabled: { GitMenuRules.canStash($0.model) }) {
                $0.performFromMoreMenu { $0.stash(includeUntracked: true) }
            },
            command("stash-pop", enabled: { GitMenuRules.canPopStash($0.model) }) { $0.performFromMoreMenu { $0.stashPop() } },
            command("copy-changed-paths", enabled: { $0.model.totalChangeCount > 0 }) { $0.copyChangedPaths() },
            command("copy-repository-path", enabled: { $0.model.isRepo }) { $0.copyToClipboard($0.model.repoRoot) },
            command("copy-repository-path-with-host", enabled: { $0.model.isRepo && !$0.model.isEditable }) {
                $0.copyToClipboard($0.model.repoDirectory.displayPath)
            },
            command("reveal-repository", enabled: { $0.model.isRepo && $0.model.isEditable && $0.services.canReveal }) {
                guard let root = $0.model.repositoryFile.localFile else { return }
                $0.services.reveal(root)
            },

            // The commit box
            command("commit-primary", enabled: { $0.canCommit(includeAll: false) }) {
                $0.performCommit(includeAll: false, amend: false, trigger: .primaryAction)
            },
            command("commit-staged", enabled: { $0.canCommit(includeAll: false) }) {
                $0.performCommit(includeAll: false, amend: false, trigger: .commitMenu)
            },
            command("commit-all", enabled: { $0.canCommit(includeAll: true) }) {
                $0.performCommit(includeAll: true, amend: false, trigger: .commitMenu)
            },
            command("amend", enabled: { $0.canAmend(includeAll: false) }) {
                $0.performCommit(includeAll: false, amend: true, trigger: .commitMenu)
            },
            command("amend-all", enabled: { $0.canAmend(includeAll: true) }) {
                $0.performCommit(includeAll: true, amend: true, trigger: .commitMenu)
            },

            // The sections' bulk actions
            command("stage-all", enabled: { canWrite($0) && !$0.model.changedEntries.isEmpty }) { $0.performBulk(.stageAll) },
            command("unstage-all", enabled: { canWrite($0) && !$0.model.stagedEntries.isEmpty }) { $0.performBulk(.unstageAll) },
            command("discard-all", enabled: { canWrite($0) && !$0.model.changedEntries.isEmpty }) { $0.performBulk(.discardAll) },

            // A file row's menu, on `menuTarget`
            command("row-open-changes", enabled: { $0.services.canOpenComparisons && $0.targetEntry != nil }) {
                guard let (entry, kind) = $0.targetEntry else { return }
                $0.openDiff(entry, kind: kind)
            },
            command("row-open-file", enabled: { $0.services.canOpenFiles && $0.targetEntry != nil }) {
                guard let (entry, _) = $0.targetEntry else { return }
                $0.openFile(entry, placement: .tab)
            },
            command("row-open-side", enabled: { $0.services.canOpenFiles && $0.targetEntry != nil }) {
                guard let (entry, _) = $0.targetEntry else { return }
                $0.openFile(entry, placement: .side)
            },
            command("row-stage", enabled: { canWrite($0) && $0.targetEntry.map { $0.1 != .staged } == true }) {
                guard let (entry, _) = $0.targetEntry else { return }
                $0.perform(.stage, on: entry)
            },
            command("row-unstage", enabled: { canWrite($0) && $0.targetEntry?.1 == .staged }) {
                guard let (entry, _) = $0.targetEntry else { return }
                $0.perform(.unstage, on: entry)
            },
            command("row-discard", enabled: { canWrite($0) && $0.targetEntry?.1 == .unstaged }) {
                guard let (entry, _) = $0.targetEntry else { return }
                $0.perform(.discard, on: entry)
            },
            command("row-reveal", enabled: { $0.model.isEditable && $0.services.canReveal && $0.targetEntry != nil }) {
                guard let (entry, _) = $0.targetEntry, let file = $0.model.file(for: entry).localFile else { return }
                $0.services.reveal(file)
            },
            command("row-copy-path", enabled: { $0.targetEntry != nil }) {
                guard let (entry, _) = $0.targetEntry else { return }
                $0.copyToClipboard($0.model.absolutePath(for: entry))
            },
            command("row-copy-path-with-host", enabled: { $0.targetEntry != nil && $0.model.remoteHost != nil }) {
                guard let (entry, _) = $0.targetEntry, let host = $0.model.remoteHost else { return }
                $0.copyToClipboard("\(host):\($0.model.absolutePath(for: entry))")
            },
            command("row-copy-relative-path", enabled: { $0.targetEntry != nil }) {
                guard let (entry, _) = $0.targetEntry else { return }
                $0.copyToClipboard(entry.path)
            },
            command("row-insert-path", enabled: { $0.targetEntry != nil && $0.canInsertPaths }) {
                guard let (entry, _) = $0.targetEntry, $0.canInsertPaths else { return }
                // Refused, sending nothing, for a path with a control
                // character in it: see `PanelServices.insertInTerminal`.
                $0.services.insertInTerminal(ShellText.quoted($0.model.absolutePath(for: entry)) + " ")
            },

            // A commit's menu
            command("commit-copy-hash", enabled: { $0.targetCommit != nil }) {
                guard let commit = $0.targetCommit else { return }
                $0.copyToClipboard(commit.hash)
            },
            command("commit-copy-message", enabled: { $0.targetCommit != nil }) {
                guard let commit = $0.targetCommit else { return }
                $0.copyToClipboard(commit.subject)
            },
        ], on: widget, prefix: "git")

        // Publish to one of several remotes takes the remote's name, which
        // `ActionTable`'s parameterless actions cannot carry.
        let group = g_simple_action_group_new()!
        let action = g_simple_action_new("publish-to", terminal_variant_type_string())!
        GObjectSignal.onActionActivate(UnsafeMutableRawPointer(action)) { [weak self] parameter in
            guard let self, let parameter, let name = g_variant_get_string(parameter, nil) else { return }
            let remote = String(cString: name)
            // A remote chosen from the list the menu was opened with, for
            // that repository: another the terminal moved to may have a
            // remote of the same name.
            guard GitMenuRules.canPush(model) else { return }
            performFromMoreMenu { $0.publish(to: remote) }
        }
        g_action_map_add_action(terminal_g_action_map(UnsafeMutableRawPointer(group)), terminal_g_action(UnsafeMutableRawPointer(action)))
        gtk_widget_insert_action_group(widget, "git-remote", terminal_g_action_group(UnsafeMutableRawPointer(group)))
        g_object_unref(UnsafeMutableRawPointer(group))
        // The group holds the action; this pointer is only for enabling it.
        g_object_unref(UnsafeMutableRawPointer(action))
        publishAction = action

        let commitMenu = Menus.make([
            .section([
                .action(GitText.commitStaged, "git.commit-staged"),
                .action(GitText.stageAllAndCommit, "git.commit-all"),
            ]),
            .section([
                .action(GitText.amendLastCommit, "git.amend"),
                .action(GitText.stageAllAndAmend, "git.amend-all"),
            ]),
        ])
        commitBox.setMenu(commitMenu)
        g_object_unref(UnsafeMutableRawPointer(commitMenu))
    }

    /// Whether a row's path may be typed at the followed terminal's prompt:
    /// always for a repository here; for one on another host only while that
    /// terminal is still in ssh to it. The panel can lag a pane that has just
    /// left ssh by a poll, and a path the host chose, typed into this
    /// machine's shell, would be remote text on a local command line.
    var canInsertPaths: Bool {
        guard let session = services.followedSession else { return false }
        guard let remote = model.remote else { return true }
        return session.remoteDestination == remote
    }

    func canCommit(includeAll: Bool) -> Bool {
        GitCommitRules.canCommit(model, message: commitBox.message, includeAll: includeAll)
    }

    func canAmend(includeAll: Bool) -> Bool {
        GitCommitRules.canAmend(model, message: commitBox.message, includeAll: includeAll)
    }

    /// The file row the open menu is about, while the model still lists it.
    var targetEntry: (GitStatusModel.Entry, GitEntryKind)? {
        guard case .entry(let entry, let kind, _)? = menuTarget?.kind, model.isCurrent(entry) else { return nil }
        return (entry, kind)
    }

    var targetCommit: GitStatusModel.RecentCommit? {
        guard case .commit(let commit, _)? = menuTarget?.kind else { return nil }
        return commit
    }

    func refreshActions() {
        actions.refresh()
        g_simple_action_set_enabled(publishAction, GitMenuRules.canPush(model) ? 1 : 0)
    }

    /// Rebuilds the actions menu when its entries change.
    func renderMenus() {
        let shape = GitMoreMenuShape(
            isEditable: model.isEditable, push: GitMenuRules.pushEntry(model), stashCount: model.stashCount
        )
        guard shape != moreMenuShape else { return }
        moreMenuShape = shape
        let menu = Menus.make(Self.moreMenu(shape))
        header.setMoreMenu(menu)
        g_object_unref(UnsafeMutableRawPointer(menu))
        // A new model is a new popover; each is watched as it opens.
        if let popover = gtk_menu_button_get_popover(terminal_gtk_menu_button(header.moreButton)) {
            GObjectSignal.connect(UnsafeMutableRawPointer(popover), "show") { [weak self] in self?.moreMenuOpened() }
        }
    }

    /// The actions menu is opening: the remotes it lists are the
    /// repository's the model is in now.
    func moreMenuOpened() {
        moreMenuRepository = model.repositoryIdentity
    }

    /// An item of the actions menu, in the repository the menu was opened
    /// for. The terminal may move to another while the menu is open; the
    /// menu closes then (`closeRepositoryMenus`), but an item activated
    /// before the close reaches it — the same turn, a menu of the same
    /// shape kept open — must not run there: a Push or a Pull for one
    /// repository is not one for the other.
    func performFromMoreMenu(_ action: (GitStatusModel) -> Void) {
        guard let pinned = moreMenuRepository, pinned == model.repositoryIdentity else { return }
        perform(.moreMenu, action)
    }

    /// The actions menu: remote and stash actions for a repository this
    /// machine may change, then the copy and reveal actions.
    static func moreMenu(_ shape: GitMoreMenuShape) -> [MenuItem] {
        var items: [MenuItem] = []
        if shape.isEditable {
            let push: MenuItem = switch shape.push {
            case .push: .action(GitText.push, "git.push")
            case .publish: .action(GitText.publishBranch, "git.push")
            case .publishTo(let remotes):
                .submenu(GitText.publishBranchTo, remotes.map { .action(UntrustedText.singleLine($0), "git-remote.publish-to", target: $0) })
            }
            items.append(.section([
                .action(GitText.fetch, "git.fetch"),
                .action(GitText.pull, "git.pull"),
                push,
                .action(GitText.syncChanges, "git.sync"),
            ]))
            items.append(.section([
                .action(GitText.stashAll, "git.stash"),
                .action(GitText.popStash(count: shape.stashCount), "git.stash-pop"),
            ]))
        }
        var copy: [MenuItem] = [
            .action(GitText.copyChangedPaths, "git.copy-changed-paths"),
            .action(GitText.copyRepositoryPath, "git.copy-repository-path"),
        ]
        if !shape.isEditable {
            copy.append(.action(GitText.copyRepositoryPathWithHost, "git.copy-repository-path-with-host"))
        } else {
            copy.append(.action(GitText.revealRepository, "git.reveal-repository"))
        }
        items.append(.section(copy))
        return items
    }

    /// The menu for one row, or nil for a row that has none.
    func rowMenu(for item: GitRowItem) -> [MenuItem]? {
        switch item.kind {
        case let .entry(entry, kind, _):
            var items: [MenuItem] = [.section([
                .action(GitText.openChanges, "git.row-open-changes"),
                .action(kind == .merge ? GitText.openConflictedFile : GitText.openFile, "git.row-open-file"),
                .action(GitText.openFileToSide, "git.row-open-side"),
            ])]
            if model.isEditable {
                let change: [MenuItem] = switch kind {
                case .merge: [.action(GitText.markResolved, "git.row-stage")]
                case .staged: [.action(GitText.unstageChanges, "git.row-unstage")]
                case .unstaged: [
                    .action(GitText.stageChanges, "git.row-stage"),
                    .action(GitText.discardMenuTitle(for: entry), "git.row-discard"),
                ]
                }
                items.append(.section(change))
            }
            var paths: [MenuItem] = []
            // Left out for another machine's row: the path names a file
            // there, and the file manager would show whatever sits at the
            // same path here.
            if model.isEditable { paths.append(.action(GitText.reveal, "git.row-reveal")) }
            paths.append(.action(GitText.copyPath, "git.row-copy-path"))
            if model.remoteHost != nil { paths.append(.action(GitText.copyPathWithHost, "git.row-copy-path-with-host")) }
            paths.append(.action(GitText.copyRelativePath, "git.row-copy-relative-path"))
            if canInsertPaths { paths.append(.action(GitText.insertPath, "git.row-insert-path")) }
            items.append(.section(paths))
            return items
        case let .section(section, _, _, _, isFiltering):
            guard model.isEditable, !isFiltering else { return nil }
            switch section {
            case .staged: return [.action(GitText.unstageAll, "git.unstage-all")]
            case .changes: return [.action(GitText.discardAll, "git.discard-all"), .action(GitText.stageAll, "git.stage-all")]
            case .merge, .history: return nil
            }
        case .commit:
            return [.action(GitText.copyCommitHash, "git.commit-copy-hash"), .action(GitText.copyCommitMessage, "git.commit-copy-message")]
        case .commitFile, .commitNoFiles, .showMore, .placeholder:
            return nil
        }
    }

    /// Opens `item`'s menu at `point` in `widget`. The row actions read the
    /// target, so their enabled states are refreshed for it first.
    func showMenu(for item: GitRowItem, at point: (x: Double, y: Double), in widget: UnsafeMutablePointer<GtkWidget>) {
        guard !isClosed, let items = rowMenu(for: item) else { return }
        menuTarget = item
        refreshActions()
        let menu = Menus.make(items)
        let popover = Menus.popover(menu, at: point, in: widget)
        g_object_unref(UnsafeMutableRawPointer(menu))
        // The row actions act on `menuTarget` only while its menu is open,
        // as Files and Compare clear theirs: a dismissed menu must not leave
        // `git.row-discard` and the rest enabled against a row no one is
        // looking at. After the chosen item has run — GTK closes the menu
        // first and activates the item next, in the same turn.
        GObjectSignal.connect(popover, "closed") { [weak self] in
            GLibTimeout.once(after: 0) { [weak self] in
                guard let self, menuTarget === item else { return }
                menuTarget = nil
                refreshActions()
            }
        }
    }

    /// Every changed path once, sorted, one per line.
    func copyChangedPaths() {
        let paths = Set((model.mergeEntries + model.stagedEntries + model.changedEntries).map(\.path)).sorted()
        copyToClipboard(paths.joined(separator: "\n"))
    }
}
