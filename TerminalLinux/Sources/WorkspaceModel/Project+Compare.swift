//
//  Project+Compare.swift
//  TerminalLinux
//
//  Ported from terminal/Project.swift (`openDiff`, `openCommitDiff`,
//  `findDiffPane`, `openCompare`, `findComparePane`) and
//  terminal/TerminalManager.swift (`openDiff`, `openCommitDiff`,
//  `openCompare`) at c8401e4.
//

import Foundation
import TerminalCore

extension Project {
    /// Opens a file's two versions side by side in a new tab after the
    /// selected one and selects it — or, when a tab already shows the same
    /// comparison, reloads that one and selects and focuses its pane, so
    /// each repository, path and pair of sides has one tab.
    ///
    /// A `.revision` comparison opens as `.compare` content, the Git panel's
    /// and a commit's sides as `.diff`. A revision is matched by the commit
    /// it resolved to, not the name it was chosen under, as on macOS: the
    /// same commit picked as a branch and as a tag is one comparison, and a
    /// branch that has moved is a different one, so an open tab never
    /// changes underneath unsaved edits.
    ///
    /// The repository is matched with its host: the same path on another
    /// machine is a different file, so it gets a tab of its own rather than
    /// reloading this one over the wrong connection.
    @discardableResult
    public func openComparison(
        repository: GitDirectory, path: String, origPath: String? = nil, sides: CompareSides
    ) -> CompareTab {
        if let (tab, paneID, compare) = findComparisonPane(repository: repository, path: path, sides: sides) {
            compare.reload()
            // A commit's two sides are both blobs; the others show the file
            // on disk, which may have moved on while the tab was not shown.
            compare.reloadFromDiskIfClean()
            select(tabID: tab.id)
            tab.focus(paneID: paneID)
            return compare
        }
        // Taken before selection moves, so the new tab's panels follow the
        // terminal it was opened from.
        let context = selectedSession
        // The working-tree column shares the document an editor tab (or
        // another comparison) has open for the same file, on this machine or
        // over the same connection.
        let shared = sides.rightSpec(path: path) == nil
            ? openDocument(atPath: repository.appending(path), location: .init(reachedBy: repository.remote)) : nil
        let compare = CompareTab(repository: repository, path: path, origPath: origPath, sides: sides, sharing: shared)
        let content: PaneContent = if case .revision = sides { .compare(compare) } else { .diff(compare) }
        adopt(content)
        let tab = makeTab(content: content)
        tab.contextSession = context
        insertNextToSelected(tab)
        select(tabID: tab.id)
        return compare
    }

    /// A Git panel row: the index against the file, HEAD against the index,
    /// or an untracked file against nothing.
    @discardableResult
    public func openDiff(
        repository: GitDirectory, path: String, staged: Bool, untracked: Bool, origPath: String? = nil
    ) -> CompareTab {
        openComparison(
            repository: repository, path: path, origPath: origPath,
            sides: CompareSides(staged: staged, untracked: untracked)
        )
    }

    /// One file as it changed in a commit, against the commit's first
    /// parent; both sides read-only. A root commit has no parent.
    @discardableResult
    public func openCommitDiff(
        repository: GitDirectory, path: String, origPath: String? = nil,
        commitHash: String, parentHash: String?, shortHash: String
    ) -> CompareTab {
        openComparison(
            repository: repository, path: path, origPath: origPath,
            sides: .commit(oid: commitHash, parent: parentHash, shortHash: shortHash)
        )
    }

    /// The file against a branch or commit picked in the Compare panel.
    @discardableResult
    public func openCompare(
        repository: GitDirectory, path: String, origPath: String? = nil, targetOID: String, targetName: String
    ) -> CompareTab {
        openComparison(
            repository: repository, path: path, origPath: origPath,
            sides: .revision(oid: targetOID, name: targetName)
        )
    }

    /// The tab and pane already showing that comparison.
    private func findComparisonPane(
        repository: GitDirectory, path: String, sides: CompareSides
    ) -> (PaneTab, UUID, CompareTab)? {
        for tab in tabs {
            for pane in tab.allPanes {
                switch (pane.content, sides) {
                case (.compare(let compare), .revision(let oid, _)):
                    if compare.repository == repository, compare.path == path, compare.targetOID == oid {
                        return (tab, pane.id, compare)
                    }
                case (.diff(let compare), _):
                    if compare.matches(repository: repository, path: path, sides: sides) {
                        return (tab, pane.id, compare)
                    }
                default:
                    continue
                }
            }
        }
        return nil
    }
}

extension Workspace {
    /// Opens a comparison in the selected project; see
    /// `Project.openComparison`. Does nothing with no project, as on macOS.
    @discardableResult
    public func openComparison(
        repository: GitDirectory, path: String, origPath: String? = nil, sides: CompareSides
    ) -> CompareTab? {
        selectedProject?.openComparison(repository: repository, path: path, origPath: origPath, sides: sides)
    }

    @discardableResult
    public func openDiff(
        repository: GitDirectory, path: String, staged: Bool, untracked: Bool, origPath: String? = nil
    ) -> CompareTab? {
        selectedProject?.openDiff(
            repository: repository, path: path, staged: staged, untracked: untracked, origPath: origPath
        )
    }

    @discardableResult
    public func openCommitDiff(
        repository: GitDirectory, path: String, origPath: String? = nil,
        commitHash: String, parentHash: String?, shortHash: String
    ) -> CompareTab? {
        selectedProject?.openCommitDiff(
            repository: repository, path: path, origPath: origPath,
            commitHash: commitHash, parentHash: parentHash, shortHash: shortHash
        )
    }

    @discardableResult
    public func openCompare(
        repository: GitDirectory, path: String, origPath: String? = nil, targetOID: String, targetName: String
    ) -> CompareTab? {
        selectedProject?.openCompare(
            repository: repository, path: path, origPath: origPath, targetOID: targetOID, targetName: targetName
        )
    }
}
