//
//  ToolbarText.swift
//  TerminalLinux
//
//  The bottom toolbar's strings from terminal/ContentView.swift
//  (`BottomToolbarView`, `BranchSearchField`, `ToolbarContextMenuMonitor`)
//  at c8401e4.
//

import Foundation
import TerminalResources

/// Every string the repository toolbar shows, in one place.
///
/// Each key is the macOS app's English text exactly as it is keyed in
/// `terminal/Localizable.xcstrings`, so its Japanese and Simplified Chinese
/// translations carry over. The toolbar has no text of its own beyond
/// macOS's: what a failed switch says is Git's, and the operation's name
/// is TerminalCore's.
enum ToolbarText {
    /// The bar's accessible name: the setting's own name for it.
    static var toolbar: String {
        AppLocalization.string("Toolbar", comment: "Accessible name of the bar under the panes.")
    }

    static var noRepository: String {
        AppLocalization.string("No Git Repository", comment: "Toolbar button where the focused pane is not in a repository.")
    }

    static var detachedHEAD: String {
        AppLocalization.string("detached HEAD", comment: "Toolbar branch name when HEAD is not on a branch.")
    }

    static var switchBranch: String {
        AppLocalization.string("Switch Branch", comment: "Tooltip of the toolbar's branch button.")
    }

    /// `branch` already made safe to show; nil for a detached HEAD.
    static func currentBranch(_ branch: String?) -> String {
        let name = branch ?? detachedHEAD
        return AppLocalization.string("Current branch, \(name)", comment: "Accessibility label of the toolbar's branch button.")
    }

    static var clean: String {
        AppLocalization.string("Clean", comment: "Toolbar label when the repository has no changes.")
    }

    static func lineCounts(added: Int, removed: Int) -> String {
        AppLocalization.string("+\(added), −\(removed)", comment: "Accessibility value of the toolbar's line counts.")
    }

    static var openChanges: String {
        AppLocalization.string("Open Changes", comment: "Tooltip and accessible name of the toolbar's changes button.")
    }

    static var filterBranches: String {
        AppLocalization.string("Filter branches", comment: "Placeholder of the toolbar branch switcher's search field.")
    }

    static var noMatches: String {
        AppLocalization.string("No matches", comment: "The toolbar branch switcher when no branch matches the filter.")
    }

    static var defaultBadge: String {
        AppLocalization.string("default", comment: "Badge for the repository's default branch.")
    }

    static var hide: String {
        AppLocalization.string("Hide", comment: "Toolbar context menu item that hides the toolbar.")
    }

    static func readOnly(host: String) -> String {
        AppLocalization.string("Read-only: this repository is on \(host).", comment: "Toolbar branch switcher note for a repository on another machine.")
    }

    static var dismiss: String {
        AppLocalization.string("Dismiss", comment: "Button that clears a failed branch switch from the toolbar.")
    }

    static var gitOutput: String {
        AppLocalization.string("Git Output", comment: "Accessible name of Git's message under a failed branch switch.")
    }
}
