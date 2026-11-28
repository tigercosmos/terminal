//
//  CompareText.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TerminalResources

/// Every string the Compare panel shows. Keys are the macOS panel's English
/// text (`terminal/ComparePanelView.swift`), so a translation added there
/// carries over. Most of them are not in `terminal/Localizable.xcstrings`
/// yet — the fork's Compare panel has no translations — and the few that are
/// ("Finding repository…", "Move to Trash", "Copy Path", the status names)
/// match it exactly. The ones macOS does not have at all are marked.
nonisolated enum CompareText {
    static var compare: String { AppLocalization.string("Compare", comment: "Right sidebar tab that compares the working tree against a branch or commit.") }

    // MARK: Header

    static var findingRepository: String { AppLocalization.string("Finding repository…", comment: "Shown while the panel looks for the Git repository around the terminal's directory.") }
    static var openRepository: String { AppLocalization.string("Open a Git repository to compare against a branch or commit.", comment: "Compare panel placeholder outside a Git repository.") }
    static var reverting: String { AppLocalization.string("Reverting a file", comment: "Accessibility label of the Compare panel's progress indicator while a revert runs.") }
    static var refreshing: String { AppLocalization.string("Refreshing the comparison", comment: "Accessibility label of the Compare panel's progress indicator.") }
    static var cancel: String { AppLocalization.string("Cancel", comment: "Button that dismisses a question without doing anything.") }
    static var filter: String { AppLocalization.string("Filter Compared Files", comment: "Compare panel button that shows the filter fields.") }
    static var refresh: String { AppLocalization.string("Refresh Comparison", comment: "Compare panel button that re-reads the comparison.") }
    static var clearTarget: String { AppLocalization.string("Clear Comparison Target", comment: "Compare panel button that drops the comparison target.") }
    static var dismiss: String { AppLocalization.string("Dismiss", comment: "Button that hides an error message.") }
    static var followsTip: String { AppLocalization.string("follows the branch tip", comment: "Compare panel subtitle under a branch target.") }
    static var pinned: String { AppLocalization.string("pinned to this commit", comment: "Compare panel subtitle under a commit or revision target.") }
    static var changeTarget: String { AppLocalization.string("Change what the working tree is compared against", comment: "Tooltip of the Compare panel's target button.") }

    /// Not in macOS, whose remote rows simply leave the revert out; TerminalCore
    /// has the same sentence for the refusal itself.
    static func readOnly(host: String) -> String {
        AppLocalization.string("This repository is on \(host), which Terminal compares but does not change.", comment: "Compare panel note for a repository on another machine.")
    }

    // MARK: Choosing a target

    static var prompt: String { AppLocalization.string("Compare against a branch or commit to see every file that differs — and keep editing while you read.", comment: "Compare panel text before a target is chosen.") }
    static var chooseTarget: String { AppLocalization.string("Choose Target…", comment: "Compare panel button that opens the target picker.") }
    static var pickerPlaceholder: String { AppLocalization.string("Branch, tag, SHA, or HEAD~2", comment: "Placeholder of the Compare panel's target search field.") }
    static var noChoiceMatches: String { AppLocalization.string("No branch or commit matches", comment: "Compare panel target picker with nothing matching the search.") }
    static func compareWith(_ text: String) -> String {
        AppLocalization.string("Compare with “\(text)”", comment: "Target picker row that compares against whatever was typed.")
    }
    static var revisionDetail: String { AppLocalization.string("tag, SHA, or revision expression", comment: "Detail under the target picker's typed-revision row.") }
    /// Not in macOS: the accessible name of the picker's list.
    static var targets: String { AppLocalization.string("Comparison Targets", comment: "Accessibility label of the Compare panel's list of branches and commits.") }
    /// The model's own wording for the same refusal, here so the panel can
    /// refuse before calling it.
    static var leadingDash: String { AppLocalization.string("A revision cannot begin with “-”.", comment: "Error when a typed comparison target starts with a dash.") }
    /// Not in macOS.
    static var controlCharacter: String { AppLocalization.string("A revision cannot contain control characters.", comment: "Error when a typed comparison target holds a control character such as a line break.") }

    // MARK: Filter

    static var searchPlaceholder: String { AppLocalization.string("Search compared files", comment: "Placeholder of the Compare panel's content search.") }
    static var matchCase: String { AppLocalization.string("Match Case", comment: "Search option.") }
    static var wholeWord: String { AppLocalization.string("Match Whole Word", comment: "Search option.") }
    static var regex: String { AppLocalization.string("Use Regular Expression", comment: "Search option.") }
    static var include: String { AppLocalization.string("include", comment: "Placeholder of the Compare panel's include-globs field.") }
    static var exclude: String { AppLocalization.string("exclude", comment: "Placeholder of the Compare panel's exclude-globs field.") }
    static var globHelp: String { AppLocalization.string("Comma-separated globs, e.g. *.swift, terminal/, **/*Test*", comment: "Tooltip of the Compare panel's include and exclude fields.") }
    /// Not in macOS, whose search has no time limit.
    static var searchTooSlow: String { AppLocalization.string("The search took too long and was stopped. Try a simpler expression.", comment: "Compare panel message when a content search runs out of time.") }
    /// Not in macOS, whose globs have no time limit.
    static var globTooSlow: String { AppLocalization.string("The include or exclude pattern took too long to match, so it was not applied.", comment: "Compare panel message when a glob runs out of time.") }

    // MARK: The list

    static var comparing: String { AppLocalization.string("Comparing…", comment: "Compare panel while the first comparison runs.") }
    static func treeMatches(_ target: String) -> String {
        AppLocalization.string("Your tree matches \(target)", comment: "Compare panel when nothing differs from the target.")
    }
    static var noFilterMatches: String { AppLocalization.string("No compared files match the filter", comment: "Compare panel when the filter hides every file.") }
    static var changedFiles: String { AppLocalization.string("CHANGED FILES", comment: "Compare panel section header.") }
    /// Not in macOS, whose rows have no counts.
    static func lineCounts(added: Int, removed: Int) -> String {
        AppLocalization.string("\(added) lines added, \(removed) lines removed", comment: "Accessibility description of a Compare panel row's line counts.")
    }
    static var binary: String { AppLocalization.string("Binary file", comment: "In place of line counts for a binary file.") }

    static func rowLabel(_ fileName: String, _ status: String) -> String {
        AppLocalization.string("\(fileName), \(status)", comment: "Accessibility label of a file row: its name and its status.")
    }

    static func statusName(_ status: Character) -> String {
        switch status {
        case "M": AppLocalization.string("Modified", comment: "Git file status.")
        case "A": AppLocalization.string("Added", comment: "Git file status.")
        case "?": AppLocalization.string("Untracked", comment: "Git file status.")
        case "D": AppLocalization.string("Deleted", comment: "Git file status.")
        case "R": AppLocalization.string("Renamed", comment: "Git file status.")
        case "C": AppLocalization.string("Copied", comment: "Git file status.")
        case "T": AppLocalization.string("Type changed", comment: "Git file status.")
        default: AppLocalization.string("Changed", comment: "Git file status.")
        }
    }

    // MARK: Row actions

    static var openComparison: String { AppLocalization.string("Open Comparison", comment: "Compare panel row menu item.") }
    static var openFile: String { AppLocalization.string("Open File", comment: "Menu item that opens a file in the editor.") }
    static var openToSide: String { AppLocalization.string("Open File to the Side", comment: "Menu item that opens a file beside the focused pane.") }
    static var revertMenu: String { AppLocalization.string("Revert to Comparison Target…", comment: "Compare panel row menu item.") }
    static var revertTooltip: String { AppLocalization.string("Revert to Comparison Target", comment: "Tooltip of a Compare panel row's revert button.") }
    static var revertLabel: String { AppLocalization.string("Revert to comparison target", comment: "Accessibility label of a Compare panel row's revert button.") }
    /// macOS says "Reveal in Finder".
    static var reveal: String { AppLocalization.string("Reveal in File Manager", comment: "Menu item that shows a file in the desktop's file manager.") }
    static var copyPath: String { AppLocalization.string("Copy Path", comment: "Menu item.") }
    static var copyPathWithHost: String { AppLocalization.string("Copy Path with Host", comment: "Menu item.") }
    static var copyRelativePath: String { AppLocalization.string("Copy Relative Path", comment: "Menu item.") }

    // MARK: Revert

    static func revertTitle(for entry: GitCompareModel.Entry, target: GitCompareModel.Target) -> String {
        if entry.isAddition {
            return AppLocalization.string(
                "Move “\(entry.fileName)” to the Trash? It does not exist at \(target.displayName).",
                comment: "Revert confirmation for a file the comparison target does not have."
            )
        }
        return AppLocalization.string(
            "Discard your changes to “\(entry.fileName)” and restore it from \(target.displayName)?",
            comment: "Revert confirmation for a file that exists at the comparison target."
        )
    }

    static func revertAction(for entry: GitCompareModel.Entry) -> String {
        entry.isAddition
            ? AppLocalization.string("Move to Trash", comment: "Button that moves a file to the Trash.")
            : AppLocalization.string("Restore from Target", comment: "Button that restores a file from the comparison target.")
    }

    /// Not in macOS, where the sheet is modal over the panel.
    static var targetChangedDuringConfirmation: String {
        AppLocalization.string("The comparison target changed while the confirmation was open, so nothing was reverted.", comment: "Compare panel error when the target moved while a revert was being confirmed.")
    }

    /// Not in macOS, where the sheet is modal over the panel.
    static func targetMovedDuringConfirmation(_ target: String) -> String {
        AppLocalization.string("“\(target)” moved to another commit while the confirmation was open, so nothing was reverted.", comment: "Compare panel error when the branch being compared against moved to a new commit while a revert was being confirmed. The placeholder is the branch name.")
    }
}
