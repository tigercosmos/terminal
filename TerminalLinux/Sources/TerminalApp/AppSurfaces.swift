//
//  AppSurfaces.swift
//  TerminalLinux
//
//  The editor hooks of terminal/TerminalManager.swift (`performFindAction`,
//  `saveSelectedFile`) and terminal/Project.swift (`confirmCloseUnsaved`)
//  at c8401e4, answered for both the editor and the diff view.
//

import CGtk
import Foundation
import GtkInterop
import ShellBrowser
import ShellDiff
import ShellEditor
import ShellSessions
import TerminalCore
import WorkspaceModel

/// The workspace's one `PaneSurfaceFactory`: terminals from the sessions
/// piece, file panes from the editor, diffs and comparisons from the diff
/// view, browsers from the browser piece. The pieces never import one
/// another; this is where they meet.
///
/// Ownership: the shell owns this and the four factories; the workspace
/// holds it weakly.
///
/// Threading: main actor.
final class AppSurfaceFactory: PaneSurfaceFactory {
    let terminals: TerminalSurfaceFactory
    let editors: FileEditors
    let diffs: DiffSurfaceFactory
    let browsers: BrowserSurfaceFactory

    init(
        terminals: TerminalSurfaceFactory, editors: FileEditors, diffs: DiffSurfaceFactory,
        browsers: BrowserSurfaceFactory
    ) {
        self.terminals = terminals
        self.editors = editors
        self.diffs = diffs
        self.browsers = browsers
        // A diff's right column is the editor's buffer for the file, and
        // its Find the editor's bar.
        diffs.editorLink = DiffEditorLink(
            sharedBuffer: { [weak editors] document in editors?.sourceBuffer(for: document) },
            makeFindBar: { [weak editors] buffer in editors?.makeFindBar(for: buffer) }
        )
    }

    func makeTerminalSurface(for session: TerminalSession) -> (any TerminalPaneSurface)? {
        terminals.makeTerminalSurface(for: session)
    }

    func makeSurface(for content: PaneContent) -> (any PaneSurface)? {
        switch content {
        case .file: editors.makeSurface(for: content)
        case .diff, .compare: diffs.makeSurface(for: content)
        case .browser: browsers.makeSurface(for: content)
        case .session: nil
        }
    }

    // MARK: - The editor hooks

    /// The workspace's three editor hooks, which the editor and the diff
    /// view would each set for themselves alone, dispatched by content, and
    /// the commands that act on the focused one: Find, which tries the
    /// focused terminal before the editor, and the diff view's next and
    /// previous change. After `editors.install(on:)`, which sets the
    /// editor-scope commands' hooks this keeps.
    ///
    /// `parentWindow` is the workspace's own window, asked when a prompt
    /// opens — a file's and a diff's alike — so a prompt sits over the
    /// window whose document it is, never over whichever is in front.
    func installEditorHooks(on workspace: Workspace, parentWindow: @escaping @MainActor () -> UnsafeMutablePointer<GtkWindow>?) {
        workspace.performEditorFind = { [weak self] content, action in
            guard let self else { return }
            switch content {
            case .file:
                editors.performFind(content, action)
            case .diff(let compare), .compare(let compare):
                (compare.surface as? DiffSurface)?.perform(action)
            case .session, .browser:
                break
            }
        }
        workspace.saveEditorContent = { [weak self] content in
            guard let self else { return }
            switch content {
            case .file:
                editors.save(content)
            case .diff(let compare), .compare(let compare):
                Self.save(compare)
            case .session, .browser:
                break
            }
        }
        workspace.confirmUnsavedClose = { [weak self] content in
            guard let self else { return false }
            switch content {
            // The editor's prompt for a comparison too, saving through the
            // shared document: the compare tab's own `save()` refuses a
            // read-only (remote) column whose edits are an editor tab's,
            // which turned Save into Cancel.
            case .file, .diff, .compare:
                return await editors.confirmClose(content, parent: parentWindow()) ?? false
            case .session, .browser:
                return true
            }
        }
        // Find: the focused terminal's bar when a terminal is focused, else
        // the focused editor's.
        workspace.setHook({ workspace in
            if !TerminalSurfaceFactory.performFind(in: workspace) { workspace.performFindAction(.show) }
        }, for: .find)
        workspace.setHook({ Self.focusedDiff(in: $0)?.goToNextChange() }, for: .nextChange)
        workspace.setHook({ Self.focusedDiff(in: $0)?.goToPreviousChange() }, for: .previousChange)
    }

    private static func focusedDiff(in workspace: Workspace) -> DiffSurface? {
        switch workspace.selectedProject?.focusedContent {
        case .diff(let compare)?, .compare(let compare)?: compare.surface as? DiffSurface
        default: nil
        }
    }

    /// Saves a comparison's right column, through its surface when it has
    /// one so its Save action's state follows. Whether it is on disk.
    @discardableResult
    static func save(_ compare: CompareTab) -> Bool {
        if let surface = compare.surface as? DiffSurface { return surface.save() }
        return compare.save()
    }

}

/// The editor's find bar is what the diff view puts over its columns.
extension FindBarController: DiffFindBar {}
