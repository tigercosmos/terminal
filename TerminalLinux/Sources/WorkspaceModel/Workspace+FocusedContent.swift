//
//  Workspace+FocusedContent.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalManager.swift (`performFindAction`,
//  `canFind`, `canReplace`, `saveSelectedFile`, `fileRenamed`) and
//  terminal/Project.swift (`updateFilePaths`, `repoint`) at c8401e4.
//

import Foundation
import TerminalCore

extension Workspace {
    /// Runs a Find action on the focused pane. Driven by the focused pane
    /// rather than by keyboard focus, so the find keys keep working while
    /// the find bar's own entry has focus. A terminal runs it through its
    /// `TerminalFind`; a file, or the editable column of a comparison or a
    /// Git panel diff — an ordinary editor — through `performEditorFind`.
    /// Returns false when nothing acted on it: no pane, or no editor yet.
    @discardableResult
    public func performFindAction(_ action: FindAction) -> Bool {
        guard let content = selectedProject?.focusedContent else { return false }
        switch content {
        case .session(let session):
            guard let find = session.find else { return false }
            find.perform(action)
            return true
        case .file, .diff, .compare:
            guard let performEditorFind else { return false }
            performEditorFind(content, action)
            return true
        case .browser:
            // macOS has no Find in a page either.
            return false
        }
    }

    /// Whether the focused pane has something Find can search: file panes,
    /// and the right column of a comparison or diff, once the editor is
    /// installed; a terminal once it has a surface.
    public var canFind: Bool {
        switch selectedProject?.focusedContent {
        case .session(let session): session.find != nil
        case .file, .diff, .compare: performEditorFind != nil
        case .browser, nil: false
        }
    }

    /// Whether Find and Replace has an editable pane to act on: terminal
    /// output is read-only, so only a file — or the editable column of a
    /// comparison or diff — qualifies. A read-only column says so itself.
    public var canReplace: Bool {
        switch selectedProject?.focusedContent {
        case .file, .diff, .compare: performEditorFind != nil
        case .session, .browser, nil: false
        }
    }

    /// Saves the focused pane when it holds a file, or a comparison or Git
    /// panel diff whose editable column is a file buffer like any other.
    /// Returns false when there was nothing to save it with.
    @discardableResult
    public func saveSelectedFile() -> Bool {
        guard let content = selectedProject?.focusedContent, let saveEditorContent else { return false }
        switch content {
        case .file, .diff, .compare:
            saveEditorContent(content)
            return true
        case .session, .browser:
            return false
        }
    }

    /// Follows a rename made in the file tree into every open file pane of
    /// every project, so panes on the moved file — or on files under a moved
    /// directory — keep pointing at it.
    ///
    /// `remote` is the connection the renamed file was reached through, nil
    /// for this machine. Only panes on that same machine follow: the same
    /// path on another host — or here, for a rename there — is another file,
    /// and re-pointing it would have its next save write somewhere the user
    /// never chose.
    public func fileRenamed(from oldPath: String, to newPath: String, on remote: RemoteShellDestination? = nil) {
        projects.forEach { $0.updateFilePaths(from: oldPath, to: newPath, on: remote) }
    }
}

extension Project {
    /// Re-points file panes on `remote`'s machine (nil: this one) after a
    /// rename of `oldPath`. A comparison follows only in its editable
    /// column; its other side reads a commit, which a move on disk cannot
    /// change.
    public func updateFilePaths(from oldPath: String, to newPath: String, on remote: RemoteShellDestination? = nil) {
        for content in tabs.flatMap(\.allContents) {
            switch content {
            case .file(let file):
                guard file.location == FileDocument.Location(reachedBy: remote) else { continue }
                Self.repointed(file.path, from: oldPath, to: newPath).map(file.updatePath)
            case .compare(let compare):
                guard compare.repository.remote == remote else { continue }
                // The rename is of absolute paths, and `updatePath` takes
                // one; `compare.path` is relative to the repository.
                Self.repointed(compare.absolutePath, from: oldPath, to: newPath).map(compare.updatePath)
            case .diff(let compare) where compare.showsWorkingTree:
                guard compare.repository.remote == remote else { continue }
                // A Git panel diff of the working tree is editable and saves
                // here, so it follows too — else a save would recreate the
                // old name. macOS leaves `.diff` out, having no save for it.
                // A staged or commit diff reads Git only, under its old name.
                Self.repointed(compare.absolutePath, from: oldPath, to: newPath).map(compare.updatePath)
            default:
                continue
            }
        }
    }

    /// `path` after `oldPath` became `newPath`: the renamed file itself, or a
    /// file beneath a renamed directory. Nil when the rename does not touch it.
    private static func repointed(_ path: String, from oldPath: String, to newPath: String) -> String? {
        if path == oldPath { return newPath }
        guard path.hasPrefix(oldPath + "/") else { return nil }
        return newPath + path.dropFirst(oldPath.count)
    }
}
