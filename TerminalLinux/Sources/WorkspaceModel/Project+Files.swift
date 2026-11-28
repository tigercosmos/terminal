//
//  Project+Files.swift
//  TerminalLinux
//
//  Ported from terminal/Project.swift (`openFile`, `openFileToSide`,
//  `findFilePane`) and terminal/TerminalManager.swift (`openFile`,
//  `openFileToSide`) at c8401e4.
//

import Foundation
import TerminalCore

extension Project {
    /// Opens `file` in a new tab after the selected one and selects it — or,
    /// when a pane in this project already shows that file on that machine,
    /// selects and focuses that pane instead of opening it twice.
    /// `editorState` seeds the cursor and scroll. `confinement` is what the
    /// user's choice was checked to be (`FileConfinement`): the document's
    /// reads and saves are held to it. Returns the file's tab content, new
    /// or existing.
    @discardableResult
    public func openFile(
        _ file: LocatedFile, editorState: EditorState? = nil, confinement: FileConfinement? = nil
    ) -> FileTab {
        if let (tab, pane, shown) = findFilePane(file) {
            if let confinement { shown.document.confine(confinement) }
            select(tabID: tab.id)
            tab.focus(paneID: pane)
            return shown
        }
        // Taken before selection moves to the new tab, so its panels follow
        // the terminal the file was opened from.
        let context = selectedSession
        let previous = tabs.firstIndex { $0.id == selectedTabID }
        let opened = makeFileTab(file, editorState: editorState, confinement: confinement)
        adopt(.file(opened))
        let tab = PaneTab(content: .file(opened))
        tab.contextSession = context
        // `append` registers and selects the tab at the end; the move puts it
        // beside the selection, where new tabs open.
        append(tab)
        if let previous, previous + 1 < tabs.count - 1 {
            moveTab(tab.id, to: tabs[previous + 1].id)
        }
        return opened
    }

    /// Opens `path`, on this machine; see `openFile(_:editorState:confinement:)`.
    /// A file on another host is a `LocatedFile`, never a bare path.
    @discardableResult
    public func openFile(
        _ path: String, editorState: EditorState? = nil, confinement: FileConfinement? = nil
    ) -> FileTab {
        openFile(.local(LocalFile(path: path)), editorState: editorState, confinement: confinement)
    }

    /// Opens `file` beside the focused pane in the selected tab ("Open to the
    /// Side"), or focuses it when that tab already shows it. A tab that
    /// cannot be split — a diff is focused — or none at all gets a new tab
    /// instead.
    @discardableResult
    public func openFileToSide(_ file: LocatedFile, confinement: FileConfinement? = nil) -> FileTab {
        guard let tab = selectedTab, tab.canSplit else { return openFile(file, confinement: confinement) }
        for pane in tab.allPanes {
            if case .file(let shown) = pane.content, shown.file == file {
                if let confinement { shown.document.confine(confinement) }
                tab.focus(paneID: pane.id)
                return shown
            }
        }
        let opened = makeFileTab(file, confinement: confinement)
        adopt(.file(opened))
        tab.split(Pane(content: .file(opened)), toward: .right)
        return opened
    }

    /// Opens `path`, on this machine, beside the focused pane; see
    /// `openFileToSide(_:confinement:)`.
    @discardableResult
    public func openFileToSide(_ path: String, confinement: FileConfinement? = nil) -> FileTab {
        openFileToSide(.local(LocalFile(path: path)), confinement: confinement)
    }

    /// A new tab for `path` — on the document another view already has open
    /// for that file, when one does, so the two views share one text, one
    /// undo history and one dirty mark: saving in one never leaves the
    /// other's edits to be overwritten from its conflict bar.
    ///
    /// A local file opened without a check of the caller's is held to its
    /// own directory, checked now: no local document is left to follow a
    /// link swapped in later (`FileConfinement`).
    private func makeFileTab(
        _ file: LocatedFile, editorState: EditorState? = nil, confinement: FileConfinement? = nil
    ) -> FileTab {
        let confinement = confinement ?? file.localFile.map { FileConfinement.forOpening($0.path, under: nil) }
        if let shared = openDocument(atPath: file.path, location: file.documentLocation) {
            if let confinement { shared.confine(confinement) }
            return FileTab(document: shared, editorState: editorState)
        }
        return FileTab(
            document: FileDocument(path: file.path, location: file.documentLocation, confinement: confinement),
            editorState: editorState
        )
    }

    /// The document already open for `path` at `location` in any project of
    /// the workspace — an editor tab's, or a comparison's working-tree
    /// column — or among `restoring`, the documents a restore has made for
    /// tabs not appended yet; so a new view of a file shares its document
    /// rather than reading the file into a second one, on every path that
    /// makes a view: opening a file, a comparison, and a restore. macOS gives
    /// each view its own.
    ///
    /// A file is its path on its machine (`FileDocument.Location`):
    /// - `.local`: this machine, the path as given.
    /// - `.remote`: the same `RemoteShellDestination` — destination as
    ///   typed, reach options, working directory and agent socket — so two
    ///   terminals that ssh'd the same way share the file, from any project.
    ///   A host reached another way (an alias, another user) may be another
    ///   machine; only ssh knows, so it is another document, as it is
    ///   another connection to read and save through.
    /// - `.disconnected`: a restored remote view, by host — read-only and
    ///   unloaded, so sharing it costs nothing either way.
    /// - `.snapshot`: never shared; each is Git's bytes for one view.
    func openDocument(
        atPath path: String, location: FileDocument.Location, restoring: [FileDocument] = []
    ) -> FileDocument? {
        if case .snapshot = location { return nil }
        let projects = workspace?.projects ?? []
        let open = (projects.contains { $0 === self } ? projects : projects + [self])
            .lazy.flatMap { $0.tabs.flatMap(\.allContents) }.compactMap(\.editedDocument)
        return (restoring + open).first { $0.location == location && $0.path == path }
    }

    /// A path only names a file together with its host: `/etc/hosts` here
    /// and on a build machine are different files spelled the same.
    private func findFilePane(_ file: LocatedFile) -> (PaneTab, UUID, FileTab)? {
        for tab in tabs {
            for pane in tab.allPanes {
                if case .file(let shown) = pane.content, shown.file == file {
                    return (tab, pane.id, shown)
                }
            }
        }
        return nil
    }
}

extension Workspace {
    /// Opens `file` in the selected project; see `Project.openFile`. Does
    /// nothing with no project, as on macOS.
    @discardableResult
    public func openFile(_ file: LocatedFile, confinement: FileConfinement? = nil) -> FileTab? {
        selectedProject?.openFile(file, confinement: confinement)
    }

    /// Opens `path`, on this machine, in the selected project.
    @discardableResult
    public func openFile(_ path: String, confinement: FileConfinement? = nil) -> FileTab? {
        openFile(.local(LocalFile(path: path)), confinement: confinement)
    }

    /// Opens `file` beside the focused pane; see `Project.openFileToSide`.
    @discardableResult
    public func openFileToSide(_ file: LocatedFile, confinement: FileConfinement? = nil) -> FileTab? {
        selectedProject?.openFileToSide(file, confinement: confinement)
    }

    /// Opens `path`, on this machine, beside the focused pane.
    @discardableResult
    public func openFileToSide(_ path: String, confinement: FileConfinement? = nil) -> FileTab? {
        openFileToSide(.local(LocalFile(path: path)), confinement: confinement)
    }
}
