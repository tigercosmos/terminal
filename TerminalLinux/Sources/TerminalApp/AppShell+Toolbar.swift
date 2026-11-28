//
//  AppShell+Toolbar.swift
//  TerminalLinux
//
//  The wiring of terminal/ContentView.swift's `BottomToolbarView` (its
//  closures, the visibility condition's inputs, and `syncGit`) at c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import PanelGit
import ShellPanels
import ShellToolbar
import TerminalCore
import WorkspaceModel

extension AppWindow {
    /// Puts the repository toolbar under this window's panes and joins it
    /// to the rest.
    ///
    /// One `GitStatusModel` for the bar and the Git panel, as macOS keeps one
    /// in the window for both: the Git panel's. Where it looks is the panel
    /// host's resolution — the focused pane's directory, the host it has
    /// ssh'd into, the project's pin — and when it re-reads is the host's
    /// too (a command finishing in the project, the window coming forward, a
    /// move), delivered to the Git panel, which drives the model. So the bar
    /// re-derives nothing and adds no Git reads of its own.
    ///
    /// The cost macOS also pays: while the setting is Auto or Always Show,
    /// the Git panel follows with the sidebar closed (`followsWhileHidden`),
    /// so the repository is read after each command even when no panel is
    /// open, and the host's timer keeps where it looks current — an agent's
    /// move to a worktree, a remote repository's changes — as it does for a
    /// panel on screen. The bar shows that, and under Auto decides from it
    /// whether to show at all. Under Hide nothing is read for the bar, and
    /// the timer stops at its next tick unless a panel is on screen.
    func installToolbar() {
        guard let settings = shell?.settings, let git = window.panelHost.panel(for: .git) as? GitPanel else { return }
        let toolbar = RepositoryToolbar(model: git.model)
        gtk_box_append(terminal_gtk_box(window.toolbarSlot), toolbar.widget)

        toolbar.onToggleGitPanel = { [weak self] in
            guard let self else { return }
            Command.named(.toggleGitPanel)?.run(in: workspace)
        }
        toolbar.onHide = { [weak settings] in settings?.toolbarVisibility = .hide }
        toolbar.returnFocus = { [weak self] in
            guard let self, dialogParent != nil else { return }
            workspace.selectedProject?.focusedContent?.surface?.focus()
        }

        // The Git panel's model follows while the bar needs it, and while the
        // Files panel is on screen, whose badges are the same model
        // (`installPanels`). Handed the setting: inside its publisher the
        // property still holds the old one.
        let updateFollowing = { [weak self, weak git] (visibility: ToolbarVisibility) in
            guard let self, let git else { return }
            let showsFiles = workspace.isRightPanelVisible && workspace.rightPanel == .files
            let follows = ToolbarRules.needsRepository(visibility) || showsFiles
            guard git.followsWhileHidden != follows else { return }
            git.followsWhileHidden = follows
            guard follows else { return }
            // Bring the model to where the panes are now: the host delivers
            // the location if it moved while nothing followed, and if it did
            // not, the model is read once anyway — it was not kept current.
            window.panelHost.refresh()
            if !git.model.isRefreshing { git.refresh(.requested) }
        }
        settings.$toolbarVisibility.bind(owner: toolbar.widget) { [weak toolbar] visibility in
            toolbar?.visibility = visibility
            updateFollowing(visibility)
        }
        workspace.observe(owner: toolbar.widget) { [weak self, weak toolbar] in
            guard let self, let toolbar else { return }
            toolbar.hasProject = workspace.selectedProject != nil
            updateFollowing(toolbar.visibility)
        }
    }

    /// The bar under the panes, once `installToolbar` has placed it.
    var toolbar: RepositoryToolbar? {
        gtk_widget_get_first_child(window.toolbarSlot).flatMap { Ownership.controller(of: $0, as: RepositoryToolbar.self) }
    }
}

extension AppShell {
    /// The front window's bar.
    package var toolbar: RepositoryToolbar? { frontWindow?.toolbar }
}
