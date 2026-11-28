//
//  ToolbarRulesTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import Testing
import WorkspaceModel

@testable import ShellToolbar

/// The bar's decisions without a widget: when it shows, what the switcher
/// lists and takes on Return, what the changes button says, and how a name
/// from the repository is drawn.
@Suite struct ToolbarRulesTests {
    @Test func showsAsMacOSDecides() {
        // Auto: only in a repository.
        #expect(ToolbarRules.isShown(visibility: .auto, hasProject: true, isRepository: true))
        #expect(!ToolbarRules.isShown(visibility: .auto, hasProject: true, isRepository: false))
        // Always Show: in every project, repository or not.
        #expect(ToolbarRules.isShown(visibility: .always, hasProject: true, isRepository: false))
        #expect(ToolbarRules.isShown(visibility: .always, hasProject: true, isRepository: true))
        // Hide, or no project at all: never.
        #expect(!ToolbarRules.isShown(visibility: .hide, hasProject: true, isRepository: true))
        #expect(!ToolbarRules.isShown(visibility: .always, hasProject: false, isRepository: false))
        #expect(!ToolbarRules.isShown(visibility: .auto, hasProject: false, isRepository: true))
    }

    @Test func onlyHideNeedsNoRepository() {
        #expect(ToolbarRules.needsRepository(.auto))
        #expect(ToolbarRules.needsRepository(.always))
        #expect(!ToolbarRules.needsRepository(.hide))
    }

    @Test func switchingNeedsAnEditableIdleRepository() {
        #expect(ToolbarRules.canSwitch(isEditable: true, isBusy: false))
        #expect(!ToolbarRules.canSwitch(isEditable: true, isBusy: true))
        // Another machine's repository is read-only.
        #expect(!ToolbarRules.canSwitch(isEditable: false, isBusy: false))
    }

    @Test func theListPutsTheCurrentBranchFirstAndFilters() {
        let branches = ["base", "feature/One", "feature/two", "main"]
        #expect(BranchList.filtered(branches, query: "", current: "main") == ["main", "base", "feature/One", "feature/two"])
        // Case-insensitive, surrounding white space ignored.
        #expect(BranchList.filtered(branches, query: "  ONE ", current: "main") == ["feature/One"])
        #expect(BranchList.filtered(branches, query: "feature", current: "feature/two") == ["feature/two", "feature/One"])
        #expect(BranchList.filtered(branches, query: "zz", current: "main").isEmpty)
        // A detached HEAD leaves the order alone.
        #expect(BranchList.filtered(branches, query: "", current: nil) == branches)
    }

    @Test func returnTakesOnlyALoneMatchThatIsNotCurrent() {
        #expect(BranchList.submitTarget(["feature/two"], current: "main") == "feature/two")
        // Two matches: a half-typed name does not pick one.
        #expect(BranchList.submitTarget(["feature/One", "feature/two"], current: "main") == nil)
        // The only match is where HEAD already is.
        #expect(BranchList.submitTarget(["main"], current: "main") == nil)
        #expect(BranchList.submitTarget([], current: "main") == nil)
    }

    @Test func changesAreCleanOnlyWithNothingChanged() {
        #expect(ChangesSummary(totalChangeCount: 0, lineAdditions: 0, lineDeletions: 0) == .clean)
        #expect(ChangesSummary(totalChangeCount: 2, lineAdditions: 5, lineDeletions: 1) == .lines(added: 5, removed: 1))
        // A changed binary or mode counts no lines but is not clean.
        #expect(ChangesSummary(totalChangeCount: 1, lineAdditions: 0, lineDeletions: 0) == .lines(added: 0, removed: 0))
    }

    @Test func aBranchNameIsDrawnOnOneLineWithItsControlsVisible() {
        #expect(UntrustedText.singleLine("feature/plain") == "feature/plain")
        #expect(UntrustedText.singleLine("two\nlines") == "two\u{240A}lines")
        #expect(UntrustedText.singleLine("tab\there") == "tab\u{2409}here")
        #expect(UntrustedText.singleLine("esc\u{1B}[31m") == "esc\u{241B}[31m")
        #expect(UntrustedText.singleLine("del\u{7F}") == "del\u{2421}")
        // Bidirectional overrides and isolates would reorder the rest.
        #expect(UntrustedText.singleLine("invoice\u{202E}fdp.exe") == "invoice\u{FFFD}fdp.exe")
        #expect(UntrustedText.singleLine("a\u{2066}b\u{2069}c") == "a\u{FFFD}b\u{FFFD}c")
        #expect(UntrustedText.singleLine("line\u{2028}sep") == "line\u{FFFD}sep")
        #expect(UntrustedText.singleLine("c1\u{85}") == "c1\u{FFFD}")
        // Git's output keeps its lines and tabs, nothing else.
        #expect(UntrustedText.multiLine("error:\n\tfile\u{1B}") == "error:\n\tfile\u{241B}")
    }
}
