//
//  GitText.swift
//  TerminalLinux
//
//  The Git panel's strings from terminal/RightSidebarView.swift (`GitPanel`,
//  `GitSectionHeader`, `GitCommitRow`, `GitEntryRow`) at c8401e4.
//

import Foundation
import ShellPanels
import TerminalCore
import TerminalResources

/// Every string the Git panel shows, in one place.
///
/// Each key is the macOS app's English text exactly as it is keyed in
/// `terminal/Localizable.xcstrings`, so its Japanese and Simplified Chinese
/// translations carry over. The few macOS lacks are marked where they are
/// defined. Where macOS spells a key with ⌘, the Linux key replaces the glyph
/// after the lookup, so the translations still apply.
enum GitText {
    // MARK: Header

    static var finding: String {
        AppLocalization.string("Finding repository…", comment: "Git panel placeholder while the repository is located.")
    }

    static var refreshing: String {
        AppLocalization.string("Refreshing Git status", comment: "Accessibility label of the Git panel's progress indicator.")
    }

    static var filterChangedFiles: String {
        AppLocalization.string("Filter Changed Files", comment: "Git panel header button that shows the filter field.")
    }

    static var refresh: String {
        AppLocalization.string("Refresh Git Status", comment: "Git panel header button that re-reads the repository.")
    }

    static func readOnly(host: String) -> String {
        AppLocalization.string("Read-only: this repository is on \(host).", comment: "Git panel notice for a repository on another machine.")
    }

    static var detachedHEADTitle: String {
        AppLocalization.string("Detached HEAD", comment: "Git panel header title when HEAD is not on a branch.")
    }

    static func currentBranch(_ branch: String?) -> String {
        let name = branch ?? AppLocalization.string("detached HEAD", comment: "Spoken name of a detached HEAD.")
        return AppLocalization.string("Current branch, \(name)", comment: "Accessibility label of the Git panel's branch menu.")
    }

    static var createNewBranchEllipsis: String {
        AppLocalization.string("Create New Branch…", comment: "Branch menu item that asks for a new branch's name.")
    }

    static var switchOrCreateBranch: String {
        AppLocalization.string("Switch or Create Branch", comment: "Tooltip of the Git panel's branch menu.")
    }

    /// Placeholder of the branch picker's search field. Not in the macOS
    /// catalog: the macOS branch menu has no search.
    static var filterBranches: String {
        AppLocalization.string("Filter Branches", comment: "Placeholder of the field that narrows the Git panel's branch list.")
    }

    static var copyChangedPaths: String {
        AppLocalization.string("Copy Changed Paths", comment: "Git panel menu item.")
    }

    static var copyRepositoryPath: String {
        AppLocalization.string("Copy Repository Path", comment: "Git panel menu item.")
    }

    static var copyRepositoryPathWithHost: String {
        AppLocalization.string("Copy Repository Path with Host", comment: "Git panel menu item for a repository on another machine.")
    }

    /// macOS's "Reveal Repository in Finder". Not in the macOS catalog: Linux
    /// has no Finder.
    static var revealRepository: String {
        AppLocalization.string("Reveal Repository in File Manager", comment: "Git panel menu item that shows the repository in the desktop's file manager.")
    }

    static var moreActionsHelp: String {
        AppLocalization.string("More Actions…", comment: "Tooltip of the Git panel's actions menu.")
    }

    static var moreGitActions: String {
        AppLocalization.string("More Git Actions", comment: "Accessibility label of the Git panel's actions menu.")
    }

    static var fetch: String { AppLocalization.string("Fetch", comment: "Git panel menu item.") }
    static var pull: String { AppLocalization.string("Pull (Fast-forward Only)", comment: "Git panel menu item.") }
    static var push: String { AppLocalization.string("Push", comment: "Git panel menu item.") }
    static var publishBranchTo: String { AppLocalization.string("Publish Branch to", comment: "Git panel submenu listing remotes.") }
    static var publishBranch: String { AppLocalization.string("Publish Branch", comment: "Git panel menu item.") }
    static var syncChanges: String { AppLocalization.string("Sync Changes", comment: "Git panel menu item and button.") }
    static var stashAll: String { AppLocalization.string("Stash All Changes", comment: "Git panel menu item.") }

    static func popStash(count: Int) -> String {
        count == 1
            ? AppLocalization.string("Pop Stash", comment: "Git panel menu item with one stash.")
            : AppLocalization.string("Pop Stash (\(count))", comment: "Git panel menu item. The placeholder is the number of stashes.")
    }

    // MARK: Tracking and banners

    static var unpublishedBranch: String {
        AppLocalization.string("Unpublished branch", comment: "Git panel tracking bar for a branch with no upstream.")
    }

    static func incoming(_ count: Int) -> String {
        AppLocalization.string("\(count) incoming commits", comment: "Accessibility label of the behind badge.")
    }

    static func outgoing(_ count: Int) -> String {
        AppLocalization.string("\(count) outgoing commits", comment: "Accessibility label of the ahead badge.")
    }

    static var finishOrAbort: String {
        AppLocalization.string("Finish or abort from the terminal", comment: "Git merge guidance with no conflicts left.")
    }

    static func resolveConflicts(_ count: Int) -> String {
        AppLocalization.string("Resolve and stage \(count) conflicted files", comment: "Git merge guidance. The placeholder is the number of conflicted files.")
    }

    static var hideOutput: String { AppLocalization.string("Hide Git Output", comment: "Failure banner button.") }
    static var showOutput: String { AppLocalization.string("Show Git Output", comment: "Failure banner button.") }
    static var dismiss: String { AppLocalization.string("Dismiss", comment: "Tooltip of the failure banner's close button.") }
    static var dismissError: String { AppLocalization.string("Dismiss Git Error", comment: "Accessibility label of the failure banner's close button.") }
    static var gitOutput: String { AppLocalization.string("Git Output", comment: "Accessibility label of a failed command's output.") }

    // MARK: Creating a branch

    static var createNewBranch: String { AppLocalization.string("Create New Branch", comment: "Title of the new branch dialog.") }
    static var enterBranchName: String { AppLocalization.string("Enter a name for the new branch.", comment: "New branch dialog text.") }
    static var branchName: String { AppLocalization.string("Branch name", comment: "Placeholder of the new branch name field.") }
    static var create: String { AppLocalization.string("Create", comment: "New branch dialog button.") }
    static var cancel: String { AppLocalization.string("Cancel", comment: "Button that dismisses a question without doing anything.") }

    // MARK: Commit box

    /// The Linux key for the commit box's shortcut, spelled where macOS
    /// writes ⌘⏎ or ⌘Return.
    static let commitKey = "Ctrl+Return"

    static var commitHelp: String {
        AppLocalization.string("Commit staged changes (⌘Return)", comment: "Tooltip of the commit button.")
            .replacingOccurrences(of: "⌘Return", with: commitKey)
    }

    static var syncHelp: String {
        AppLocalization.string("Pull remote commits, then push local ones", comment: "Tooltip of the Sync Changes button.")
    }

    static var commitStaged: String { AppLocalization.string("Commit Staged", comment: "Commit menu item and button.") }
    static var stageAllAndCommit: String { AppLocalization.string("Stage All & Commit", comment: "Commit menu item.") }
    static var amendLastCommit: String { AppLocalization.string("Amend Last Commit", comment: "Commit menu item.") }
    static var stageAllAndAmend: String { AppLocalization.string("Stage All & Amend", comment: "Commit menu item.") }
    static var commitOptions: String { AppLocalization.string("Commit Options", comment: "The commit button's menu.") }

    static func commitStagedFiles(_ count: Int) -> String {
        AppLocalization.string("Commit \(count) Staged Files", comment: "Commit button title. The placeholder is the number of staged files.")
    }

    static var placeholderStageFirst: String {
        AppLocalization.string("Message (stage changes to use ⌘⏎)", comment: "Commit message placeholder.")
            .replacingOccurrences(of: "⌘⏎", with: commitKey)
    }

    static var placeholderStageOrAmend: String {
        AppLocalization.string("Message (stage changes to use ⌘⏎, or choose Amend)", comment: "Commit message placeholder.")
            .replacingOccurrences(of: "⌘⏎", with: commitKey)
    }

    static func placeholderCommit(on branch: String) -> String {
        AppLocalization.string("Message (⌘⏎ to commit on “\(branch)”)", comment: "Commit message placeholder. The placeholder is the current branch name.")
            .replacingOccurrences(of: "⌘⏎", with: commitKey)
    }

    static var placeholderCommit: String {
        AppLocalization.string("Message (⌘⏎ to commit)", comment: "Commit message placeholder.")
            .replacingOccurrences(of: "⌘⏎", with: commitKey)
    }

    static var filterPlaceholder: String {
        AppLocalization.string("Filter changed files", comment: "Placeholder of the Git panel's filter field.")
    }

    // MARK: Lists

    static var mergeChanges: String { AppLocalization.string("MERGE CHANGES", comment: "Git panel section.") }
    static var stagedChanges: String { AppLocalization.string("STAGED CHANGES", comment: "Git panel section.") }
    static var changes: String { AppLocalization.string("CHANGES", comment: "Git panel section.") }
    static var recentCommits: String { AppLocalization.string("RECENT COMMITS", comment: "Git panel section.") }
    static var unstageAll: String { AppLocalization.string("Unstage All Changes", comment: "Section button.") }
    static var discardAll: String { AppLocalization.string("Discard All Changes", comment: "Section button and confirmation.") }
    static var stageAll: String { AppLocalization.string("Stage All Changes", comment: "Section button.") }

    static func noMatch(_ filter: String) -> String {
        AppLocalization.string("No changed files match “\(filter)”", comment: "Git panel placeholder when the filter hides everything.")
    }

    static var loading: String { AppLocalization.string("Loading…", comment: "Show-more row while loading.") }
    static var showMore: String { AppLocalization.string("Show More", comment: "Row that loads more commits.") }
    static var cleanSyncPending: String { AppLocalization.string("Working tree clean, sync is pending", comment: "Git panel placeholder.") }
    static var clean: String { AppLocalization.string("Working tree clean", comment: "Git panel placeholder.") }

    static func sectionLabel(_ title: String, count: Int) -> String {
        AppLocalization.string("\(title), \(count) items", comment: "Accessibility label of a Git panel section header.")
    }

    static var collapsed: String { AppLocalization.string("Collapsed", comment: "Accessibility value of a collapsed section.") }
    static var expanded: String { AppLocalization.string("Expanded", comment: "Accessibility value of an expanded section.") }

    // MARK: Discarding

    /// The names in it are the repository's own and shown as they really
    /// read: a newline or a bidirectional override in a file name could
    /// otherwise make the question name another file than the one discarded.
    static func discardTitle(for entry: GitStatusModel.Entry) -> String {
        let name = UntrustedText.singleLine(entry.fileName)
        if entry.isUntracked {
            return AppLocalization.string(
                "Delete \(name)? Its contents will move to the Trash.",
                comment: "Discard confirmation. The placeholder is an untracked file name."
            )
        }
        if entry.isWorktreeRename, let original = entry.origPath {
            let originalName = UntrustedText.singleLine((original as NSString).lastPathComponent)
            return AppLocalization.string(
                "Undo this rename? \(name) will move to the Trash and \(originalName) will be restored.",
                comment: "Rename discard confirmation. The placeholders are the new and old file names."
            )
        }
        if entry.isWorktreeCopy {
            return AppLocalization.string(
                "Discard this copy? \(name) will move to the Trash.",
                comment: "Copy discard confirmation. The placeholder is a file name."
            )
        }
        return AppLocalization.string("Discard changes in \(name)?", comment: "Discard confirmation. The placeholder is a file name.")
    }

    static func discardAction(for entry: GitStatusModel.Entry) -> String {
        if entry.isUntracked || entry.isWorktreeCopy {
            return AppLocalization.string("Move to Trash", comment: "Destructive button of a discard confirmation.")
        }
        if entry.isWorktreeRename { return AppLocalization.string("Undo Rename", comment: "Destructive button of a discard confirmation.") }
        return discardChanges
    }

    static func discardMenuTitle(for entry: GitStatusModel.Entry) -> String {
        if entry.isUntracked || entry.isWorktreeCopy {
            return AppLocalization.string("Move to Trash…", comment: "Row menu item that discards an untracked file.")
        }
        if entry.isWorktreeRename { return AppLocalization.string("Undo Rename…", comment: "Row menu item.") }
        return AppLocalization.string("Discard Changes…", comment: "Row menu item.")
    }

    static func discardAllTitle(count: Int) -> String {
        AppLocalization.string(
            "Discard the \(count) reviewed changes? Untracked and moved files go to the Trash.",
            comment: "Discard-all confirmation. The placeholder is the number of files."
        )
    }

    static var discardChanges: String { AppLocalization.string("Discard Changes", comment: "Row button and confirmation button.") }

    // MARK: Empty and failed states

    static var cantTellWhere: String { AppLocalization.string("Can’t Tell Where This Terminal Is", comment: "Git panel empty state title.") }
    static var noRepository: String { AppLocalization.string("No Git Repository", comment: "Git panel empty state title.") }
    static var initializeRepository: String { AppLocalization.string("Initialize Repository", comment: "Git panel button.") }

    static func remoteLoginDetail(host: String, directory: String) -> String {
        AppLocalization.string(
            "\(host) couldn’t say which directory this terminal is in — a shell inside screen or tmux can’t be followed — so Terminal looked in \(directory), where an ssh command lands. Open the repository’s directory in a new terminal to work on it here.",
            comment: "Git panel empty state on a remote host whose working directory could not be established. The placeholders are a hostname and the directory that was searched."
        )
    }

    static func remoteNotRepository(_ displayPath: String) -> String {
        AppLocalization.string("\(displayPath) is not in a repository.", comment: "Git panel empty state for a remote directory outside any repository. The placeholder is a host-qualified path.")
    }

    static var initializeDetail: String {
        AppLocalization.string("Initialize the terminal’s current directory to start tracking changes.", comment: "Git panel empty state detail.")
    }

    static var statusUnavailable: String { AppLocalization.string("Git Status Unavailable", comment: "Git panel failure title.") }
    static var retry: String { AppLocalization.string("Retry", comment: "Git panel failure button.") }

    // MARK: Commits

    static var noFileChanges: String { AppLocalization.string("No file changes", comment: "Expanded commit with no files.") }
    static var copyCommitHash: String { AppLocalization.string("Copy Commit Hash", comment: "Commit menu item.") }
    static var copyCommitMessage: String { AppLocalization.string("Copy Commit Message", comment: "Commit menu item.") }

    static func commitLabel(subject: String, shortHash: String, author: String, date: String) -> String {
        AppLocalization.string("\(subject), \(shortHash), by \(author), \(date)", comment: "Accessibility label of a commit row.")
    }

    static var hideChangedFiles: String { AppLocalization.string("Hide changed files", comment: "Accessibility hint of an expanded commit.") }
    static var showChangedFiles: String { AppLocalization.string("Show changed files", comment: "Accessibility hint of a collapsed commit.") }

    static func fileCount(_ count: Int) -> String {
        AppLocalization.string("\(count) files", comment: "Number of files a commit changed.")
    }

    static func renamedFrom(_ path: String) -> String {
        AppLocalization.string("Renamed from \(path)", comment: "Tooltip of a renamed file in a commit.")
    }

    static func openAsChanged(in shortHash: String) -> String {
        AppLocalization.string("Open this file as it changed in \(shortHash)", comment: "Tooltip of a file in a commit.")
    }

    // MARK: Rows

    static var markResolved: String { AppLocalization.string("Mark Resolved (Stage)", comment: "Conflict row action.") }
    static var unstageChanges: String { AppLocalization.string("Unstage Changes", comment: "Staged row action.") }
    static var stageChanges: String { AppLocalization.string("Stage Changes", comment: "Changed row action.") }
    static var openChanges: String { AppLocalization.string("Open Changes", comment: "Row menu item.") }
    static var openConflictedFile: String { AppLocalization.string("Open Conflicted File", comment: "Conflict row menu item.") }
    static var openFile: String { AppLocalization.string("Open File", comment: "Row menu item.") }
    static var openFileToSide: String { AppLocalization.string("Open File to the Side", comment: "Row menu item.") }

    /// macOS's "Reveal in Finder". Not in the macOS catalog: Linux has no
    /// Finder.
    static var reveal: String {
        AppLocalization.string("Reveal in File Manager", comment: "Row menu item that shows the file in the desktop's file manager.")
    }

    static var copyPath: String { AppLocalization.string("Copy Path", comment: "Row menu item.") }
    static var copyPathWithHost: String { AppLocalization.string("Copy Path with Host", comment: "Row menu item.") }
    static var copyRelativePath: String { AppLocalization.string("Copy Relative Path", comment: "Row menu item.") }
    static var insertPath: String { AppLocalization.string("Insert Absolute Path in Terminal", comment: "Row menu item.") }
    static var opensConflict: String { AppLocalization.string("Opens conflict changes", comment: "Accessibility hint of a conflict row.") }
    static var opensChanges: String { AppLocalization.string("Opens changes", comment: "Accessibility hint of a changed row.") }

    static func statusName(_ status: Character) -> String {
        switch status {
        case "M": AppLocalization.string("Modified", comment: "Git status of a file.")
        case "A": AppLocalization.string("Added", comment: "Git status of a file.")
        case "?": AppLocalization.string("Untracked", comment: "Git status of a file.")
        case "D": AppLocalization.string("Deleted", comment: "Git status of a file.")
        case "R": AppLocalization.string("Renamed", comment: "Git status of a file.")
        case "C": AppLocalization.string("Copied", comment: "Git status of a file.")
        case "U": AppLocalization.string("Conflict", comment: "Git status of a file.")
        default: AppLocalization.string("Changed", comment: "Git status of a file.")
        }
    }
}
