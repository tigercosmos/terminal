//
//  Project+PanelRoot.swift
//  TerminalLinux
//
//  Ported from terminal/Project.swift (`PanelRootSource`, `panelRoot`,
//  `isLinkedWorktree`, `closestGitRepository`) at c8401e4.
//

import Foundation
import TerminalCore

extension Project {
    /// Which rule produced the panel root, so a label can describe it
    /// truthfully instead of just saying "automatic".
    public nonisolated enum PanelRootSource: Equatable, Sendable {
        /// The directory pinned on the project row.
        case pinned
        /// The repository the shell itself sits in.
        case shell
        /// The repository the terminal's foreground job sits in — a coding
        /// agent that moved to another checkout of the same project. Whether
        /// that checkout is a linked worktree is resolved here, once per
        /// refresh, so views can label it without touching the disk.
        case foreground(isWorktree: Bool)
    }

    /// Root for the file tree and git panels: the pinned directory when the
    /// user set one and it still exists, else the repository the terminal's
    /// foreground job moved to (an agent's worktree), else the closest git
    /// repository containing `cwd`, else `cwd` itself. Everything but the pin
    /// is worked out again on every call, so the panels follow the session in
    /// and out of repositories without sticking.
    ///
    /// Local only; a terminal inside ssh roots its panels through
    /// `TerminalSession.remoteRoot(on:)` instead. Reads the disk, so call it on a refresh,
    /// not per frame.
    public func panelRoot(
        followingSessionAt cwd: String, foregroundAt foregroundCwd: String? = nil
    ) -> (root: String, source: PanelRootSource) {
        if let pinned = customDirectory, FileManager.default.fileExists(atPath: pinned) {
            return (pinned, .pinned)
        }
        let shellRoot = Self.closestGitRepository(containing: cwd) ?? cwd
        // Only a *different repository* re-roots the panels. A foreground job
        // in a subdirectory of the shell's own checkout resolves to the same
        // root and is ignored, which keeps the file tree from collapsing its
        // expanded rows every time a command runs.
        if let foregroundCwd,
           let foregroundRoot = Self.closestGitRepository(containing: foregroundCwd),
           foregroundRoot != shellRoot {
            return (foregroundRoot, .foreground(isWorktree: Self.isLinkedWorktree(foregroundRoot)))
        }
        return (shellRoot, .shell)
    }

    /// Whether `root` is a linked worktree rather than a normal checkout: its
    /// `.git` is a file pointing into the main repository's `worktrees`
    /// directory (a submodule's points into `modules` instead).
    nonisolated static func isLinkedWorktree(_ root: String) -> Bool {
        let gitPath = (root as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard !ProtectedDirectories.denies(root),
              FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let contents = try? String(contentsOfFile: gitPath, encoding: .utf8)
        else { return false }
        return contents.contains("/worktrees/")
    }

    /// The directory of the nearest enclosing git repository: walks up from
    /// `path` looking for a `.git` entry — a directory in a normal checkout,
    /// a file in a worktree or submodule.
    nonisolated static func closestGitRepository(containing path: String) -> String? {
        var directory = (path as NSString).standardizingPath
        guard directory.hasPrefix("/") else { return nil }
        while true {
            if FileManager.default.fileExists(atPath: (directory as NSString).appendingPathComponent(".git")) {
                return directory
            }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory { return nil }
            directory = parent
        }
    }
}
