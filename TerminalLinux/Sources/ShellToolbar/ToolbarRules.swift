//
//  ToolbarRules.swift
//  TerminalLinux
//
//  The decisions of terminal/ContentView.swift's `ContentView.body` (when
//  the bottom toolbar shows) and `BottomToolbarView` (`filteredBranches`,
//  the search field's Return, the changes summary) at c8401e4, apart from
//  any widget so they are tested without a display.
//

import Foundation
import WorkspaceModel

/// When the repository toolbar shows, and what it may offer.
public enum ToolbarRules {
    /// macOS's condition, word for word: a project is open, the setting is
    /// not Hide, and either the focused pane is in a repository or the
    /// setting is Always Show. Auto is "Shows the toolbar only in Git
    /// repositories"; Always Show keeps the bar in every project, saying
    /// "No Git Repository" where there is none.
    public static func isShown(visibility: ToolbarVisibility, hasProject: Bool, isRepository: Bool) -> Bool {
        hasProject && visibility != .hide && (isRepository || visibility == .always)
    }

    /// Whether the repository has to be kept current for the bar at all:
    /// under Auto it decides whether the bar shows, under Always Show what
    /// it says. Under Hide nothing reads it for the bar.
    public static func needsRepository(_ visibility: ToolbarVisibility) -> Bool {
        visibility != .hide
    }

    /// Whether choosing a branch can switch to it. A repository on another
    /// machine is read-only, as in the Git panel (`GitStatusModel.isEditable`),
    /// and one operation runs at a time.
    static func canSwitch(isEditable: Bool, isBusy: Bool) -> Bool {
        isEditable && !isBusy
    }
}

/// The switcher's list: what a query leaves, in macOS's order.
enum BranchList {
    /// `branches` narrowed to the ones containing `query`, ignoring case and
    /// the white space around it, with the current branch moved to the top,
    /// as macOS's `filteredBranches` orders them.
    static func filtered(_ branches: [String], query: String, current: String?) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var shown = trimmed.isEmpty ? branches : branches.filter { $0.localizedCaseInsensitiveContains(trimmed) }
        if let current, let index = shown.firstIndex(of: current), index != shown.startIndex {
            shown.remove(at: index)
            shown.insert(current, at: shown.startIndex)
        }
        return shown
    }

    /// The branch Return in the search field switches to: the only match,
    /// unless that is the current branch. macOS takes Return only when the
    /// query has narrowed the list to one, so a half-typed name never
    /// switches to whichever branch happens to sort first; the arrow keys
    /// reach the rest.
    static func submitTarget(_ shown: [String], current: String?) -> String? {
        guard shown.count == 1, let only = shown.first, only != current else { return nil }
        return only
    }
}

/// What the changes button says: macOS shows "Clean" when nothing is
/// changed, staged or conflicted, and otherwise the added and removed line
/// counts — even when both are zero, as for a binary or a mode change.
enum ChangesSummary: Equatable {
    case clean
    case lines(added: Int, removed: Int)

    init(totalChangeCount: Int, lineAdditions: Int, lineDeletions: Int) {
        self = totalChangeCount == 0 ? .clean : .lines(added: lineAdditions, removed: lineDeletions)
    }
}
