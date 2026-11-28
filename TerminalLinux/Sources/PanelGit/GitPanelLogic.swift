//
//  GitPanelLogic.swift
//  TerminalLinux
//
//  The view-model half of terminal/RightSidebarView.swift's `GitPanel`
//  (`canCommit`, `canAmend`, `showSyncButton`, the titles, the filter and the
//  change list's order) at c8401e4. Its `FileFingerprint` and `PendingDiscard`
//  are TerminalCore's `GitStatusModel.PreparedDiscard`, which both panels use.
//

import Foundation
import ShellPanels
import TerminalCore

// Everything here decides what the panel shows or allows without a widget in
// sight, so the rules that guard a commit or a discard are tested on their
// own. The GTK side only draws what these say.

// MARK: - Which section a row is in

/// The macOS row kinds: what a file row's buttons and menu offer.
enum GitEntryKind: Equatable {
    case merge, staged, unstaged
}

/// The list's sections, in macOS's order.
enum GitSection: String, CaseIterable {
    case merge, staged, changes, history
}

/// What a file row's own buttons do.
enum GitEntryOperation: Equatable {
    case stage, unstage, discard
}

/// Which control started the running operation, so that control's own
/// spinner shows it — macOS's `OperationTrigger`. A banner saying "something
/// is happening" leaves you looking for what; this points at it.
enum GitOperationTrigger: Equatable {
    case branchMenu
    case moreMenu
    case primaryAction
    case commitMenu
    case syncButton
    case stageAll
    case unstageAll
    case discardAll
    case entry(path: String, operation: GitEntryOperation)
    case initializeRepository
}

/// What every row shows alike, pushed to the bound rows on each render.
struct GitRowAmbient: Equatable {
    var isBusy = false
    var isEditable = true
    /// The running operation's trigger while it runs — or `.discardAll`
    /// while Discard All is still taking its fingerprints.
    var loading: GitOperationTrigger?
}

// MARK: - Commit rules

/// When the commit box's buttons work, and what they say — macOS's
/// `canCommit`, `canAmend`, `showSyncButton` and titles, over the model's
/// state and the message typed so far.
enum GitCommitRules {
    static func hasMessage(_ message: String) -> Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func canCommit(_ model: GitStatusModel, message: String, includeAll: Bool) -> Bool {
        let hasEligibleChanges = includeAll
            ? (!model.changedEntries.isEmpty || !model.stagedEntries.isEmpty)
            : !model.stagedEntries.isEmpty
        return hasMessage(message) && hasEligibleChanges && model.mergeEntries.isEmpty && !model.isBusy
            && model.isEditable
    }

    static func canAmend(_ model: GitStatusModel, message: String, includeAll: Bool) -> Bool {
        let hasCommit = !model.recentCommits.isEmpty
        let hasEligibleChanges = !includeAll || !model.changedEntries.isEmpty || !model.stagedEntries.isEmpty
        return hasMessage(message) && hasCommit && hasEligibleChanges && model.mergeEntries.isEmpty
            && !model.isBusy && model.isEditable
    }

    /// With nothing to commit and commits waiting either way, Sync leads.
    static func showSyncButton(_ model: GitStatusModel) -> Bool {
        model.totalChangeCount == 0 && (model.ahead > 0 || model.behind > 0)
    }

    /// Whether the Commit button shows at all: macOS drops a dead Commit
    /// above a Sync that is the one thing to do.
    static func showCommitButton(_ model: GitStatusModel, message: String) -> Bool {
        !showSyncButton(model) || canCommit(model, message: message, includeAll: false)
    }

    static func syncButtonTitle(_ model: GitStatusModel) -> String {
        var title = GitText.syncChanges
        if model.behind > 0 { title += " \(model.behind)↓" }
        if model.ahead > 0 { title += " \(model.ahead)↑" }
        return title
    }

    static func commitButtonTitle(_ model: GitStatusModel) -> String {
        model.stagedEntries.isEmpty ? GitText.commitStaged : GitText.commitStagedFiles(model.stagedEntries.count)
    }

    static func placeholder(_ model: GitStatusModel) -> String {
        if model.stagedEntries.isEmpty {
            return model.recentCommits.isEmpty ? GitText.placeholderStageFirst : GitText.placeholderStageOrAmend
        }
        if let branch = model.branch { return GitText.placeholderCommit(on: UntrustedText.singleLine(branch)) }
        return GitText.placeholderCommit
    }
}

// MARK: - Menus

/// Which of the actions menu's entries work now — macOS's `remoteActions`
/// `.disabled` conditions, one per entry.
enum GitMenuRules {
    static func canFetch(_ model: GitStatusModel) -> Bool { canWrite(model) && !model.remotes.isEmpty }
    static func canPull(_ model: GitStatusModel) -> Bool { canWrite(model) && model.hasUpstream }

    /// Push with an upstream; otherwise Publish, which needs a branch and a
    /// remote to publish to (one, or a pick from the submenu).
    static func canPush(_ model: GitStatusModel) -> Bool {
        guard canWrite(model) else { return false }
        if model.hasUpstream { return true }
        return !model.remotes.isEmpty && !isDetached(model)
    }

    static func canSync(_ model: GitStatusModel) -> Bool {
        canWrite(model) && !model.remotes.isEmpty
            && (model.hasUpstream || model.remotes.count == 1) && !isDetached(model)
    }

    static func canStash(_ model: GitStatusModel) -> Bool { canWrite(model) && model.totalChangeCount > 0 }
    static func canPopStash(_ model: GitStatusModel) -> Bool { canWrite(model) && model.stashCount > 0 }

    /// What the push entry is: Push, a Publish submenu of remotes, or
    /// Publish to the only remote.
    enum PushEntry: Equatable {
        case push
        case publishTo([String])
        case publish
    }

    static func pushEntry(_ model: GitStatusModel) -> PushEntry {
        if model.hasUpstream { return .push }
        if model.remotes.count > 1 { return .publishTo(model.remotes) }
        return .publish
    }

    static func isDetached(_ model: GitStatusModel) -> Bool { model.branch == "detached HEAD" }

    private static func canWrite(_ model: GitStatusModel) -> Bool { model.isEditable && model.isRepo && !model.isBusy }
}

// MARK: - The tracking bar

enum GitTracking {
    /// The upstream's name, or why there is none; nil hides the bar (no
    /// branch at all — an unborn repository still has one).
    static func text(_ model: GitStatusModel) -> String? {
        guard let branch = model.branch else { return nil }
        if let upstream = model.upstream { return UntrustedText.singleLine(upstream) }
        return branch == "detached HEAD" ? GitText.detachedHEADTitle : GitText.unpublishedBranch
    }

    /// A branch or tag pointing at a commit, as its badge shows it.
    /// `--decorate` writes the current branch as "HEAD -> main"; only the
    /// name is worth the space.
    static func referenceName(_ reference: String) -> String {
        let name = reference.contains("->")
            ? String(reference.split(separator: ">").last ?? "").trimmingCharacters(in: .whitespaces)
            : reference
        return UntrustedText.singleLine(name)
    }
}

// MARK: - Opening

enum GitOpening {
    /// The comparison a file row opens — macOS's `openDiff` closure: an
    /// unstaged row of a staged rename or copy compares the destination in
    /// the index with that same path on disk, so it drops the original.
    static func comparison(for entry: GitStatusModel.Entry, kind: GitEntryKind, model: GitStatusModel) -> PanelComparison? {
        guard model.isCurrent(entry) else { return nil }
        var origPath = entry.origPath
        if kind == .unstaged && (entry.staged == "R" || entry.staged == "C") { origPath = nil }
        return PanelComparison(
            repository: model.repoDirectory, path: entry.path, origPath: origPath,
            sides: CompareSides(staged: kind == .staged, untracked: entry.isUntracked)
        )
    }

    /// One file as it changed in a commit, against the commit's first parent.
    static func comparison(
        for file: GitStatusModel.RecentCommit.FileChange, in commit: GitStatusModel.RecentCommit, model: GitStatusModel
    ) -> PanelComparison {
        PanelComparison(
            repository: model.repoDirectory, path: file.path, origPath: file.originalPath,
            sides: .commit(oid: commit.hash, parent: commit.parentHash, shortHash: commit.shortHash)
        )
    }
}

// MARK: - The change list

/// One row of the change list. The list is one `GtkListView` with header
/// rows in it — GTK 4.6 has no list sections — so headers, files, commits,
/// a commit's files, "Show More" and the placeholders are all rows.
///
/// Immutable: a change is a new item, which `ListStore.update` swaps in,
/// rebinding only that row. What every row shows alike — whether the model
/// is busy, whether the repository can be changed — is not part of an item:
/// the panel pushes it to the bound rows, so a busy flag flipping does not
/// rebuild the whole list and lose its scroll position.
final class GitRowItem {
    enum Kind: Equatable {
        /// `isFiltering`: macOS drops a section's bulk buttons while a filter
        /// hides some of its rows, so "Stage All" never reaches files the
        /// user cannot see.
        case section(GitSection, title: String, count: Int, isCollapsed: Bool, isFiltering: Bool)
        case entry(GitStatusModel.Entry, GitEntryKind, status: Character)
        case commit(GitStatusModel.RecentCommit, isExpanded: Bool)
        case commitFile(GitStatusModel.RecentCommit.FileChange, commit: GitStatusModel.RecentCommit)
        case commitNoFiles
        case showMore(isLoading: Bool)
        case placeholder(icon: String, text: String)
    }

    let id: String
    let kind: Kind

    init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }
}

/// What the list is built from: the model's lists and the panel's own
/// state for this repository.
struct GitListState {
    var filter = ""
    var collapsed: Set<GitSection> = [.history]
    var expandedCommits: Set<String> = []
}

enum GitListBuilder {
    static func matches(_ entry: GitStatusModel.Entry, filter: String) -> Bool {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || entry.path.localizedCaseInsensitiveContains(query)
    }

    /// The rows, top to bottom, as macOS's `changeList` lays them out.
    static func rows(_ model: GitStatusModel, _ state: GitListState) -> [GitRowItem] {
        let merge = model.mergeEntries.filter { matches($0, filter: state.filter) }
        let staged = model.stagedEntries.filter { matches($0, filter: state.filter) }
        let changed = model.changedEntries.filter { matches($0, filter: state.filter) }
        let filtering = !state.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var rows: [GitRowItem] = []

        if model.totalChangeCount == 0 {
            let pending = model.ahead > 0 || model.behind > 0
            rows.append(GitRowItem(id: "placeholder/clean", kind: .placeholder(
                icon: pending ? "emblem-synchronizing-symbolic" : "object-select-symbolic",
                text: pending ? GitText.cleanSyncPending : GitText.clean
            )))
        } else if merge.count + staged.count + changed.count == 0 {
            rows.append(GitRowItem(id: "placeholder/filter", kind: .placeholder(
                icon: "edit-find-symbolic", text: GitText.noMatch(UntrustedText.singleLine(state.filter))
            )))
        }

        func section(_ section: GitSection, _ title: String, _ entries: [GitStatusModel.Entry], _ kind: GitEntryKind) {
            guard !entries.isEmpty else { return }
            let isCollapsed = state.collapsed.contains(section)
            rows.append(GitRowItem(id: "section/\(section.rawValue)", kind: .section(
                section, title: title, count: entries.count, isCollapsed: isCollapsed, isFiltering: filtering
            )))
            guard !isCollapsed else { return }
            for entry in entries {
                let (id, status): (String, Character) = switch kind {
                case .merge: (entry.mergeRowID, "U")
                case .staged: (entry.stagedRowID, entry.staged)
                case .unstaged: (entry.changedRowID, entry.unstaged)
                }
                rows.append(GitRowItem(id: id, kind: .entry(entry, kind, status: status)))
            }
        }
        section(.merge, GitText.mergeChanges, merge, .merge)
        section(.staged, GitText.stagedChanges, staged, .staged)
        section(.changes, GitText.changes, changed, .unstaged)

        if !filtering, !model.recentCommits.isEmpty {
            let isCollapsed = state.collapsed.contains(.history)
            rows.append(GitRowItem(id: "section/history", kind: .section(
                .history, title: GitText.recentCommits, count: model.recentCommits.count, isCollapsed: isCollapsed,
                isFiltering: false
            )))
            if !isCollapsed {
                for commit in model.recentCommits {
                    let isExpanded = state.expandedCommits.contains(commit.hash)
                    rows.append(GitRowItem(id: "commit/\(commit.hash)", kind: .commit(commit, isExpanded: isExpanded)))
                    guard isExpanded else { continue }
                    if commit.files.isEmpty {
                        rows.append(GitRowItem(id: "commit/\(commit.hash)/none", kind: .commitNoFiles))
                    }
                    for file in commit.files {
                        rows.append(GitRowItem(id: "commit/\(commit.hash)/\(file.id)", kind: .commitFile(file, commit: commit)))
                    }
                }
                if model.hasMoreRecentCommits {
                    rows.append(GitRowItem(id: "more", kind: .showMore(isLoading: model.isLoadingMoreCommits)))
                }
            }
        }
        return rows
    }
}
