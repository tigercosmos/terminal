//
//  AppShell+Panels.swift
//  TerminalLinux
//
//  The panel wiring of terminal/RightSidebarView.swift (the closures each
//  panel is built with) at c8401e4.
//

import Foundation
import PanelCompare
import PanelFiles
import PanelGit
import PanelInfo
import ShellPanels
import ShellSessions
import TerminalCore
import WorkspaceModel

extension AppWindow {
    /// Fills in what the panels ask of the app (`PanelServices`) and
    /// registers Info, Files, Git and Compare with this window's host.
    ///
    /// One `GitStatusModel` per window: the Git panel's, which the Files
    /// panel's badges read too (`FilesPanel(gitStatus:)`, never driven by
    /// it) and the repository toolbar shows. Two models read the
    /// repository twice for every command while the toolbar followed and
    /// Files was on screen, and the badges could disagree with the bar's
    /// counts. The Git panel drives it, following while hidden whenever the
    /// toolbar or the Files panel needs it (`installToolbar`).
    func installPanels(effects: TerminalSurfaceEffects) {
        let host = window.panelHost
        let services = host.services
        services.toastHandler = { [weak self] message in self?.window.showToast(message) }
        services.openFileHandler = { [weak self] file, placement in
            guard let self else { return }
            // A file on this machine is checked as it is chosen, and the
            // document is held to what was found, inside the panels' root
            // (`FileConfinement`): a link swapped in after the click is not
            // followed out of the project.
            let root = window.panelHost.location?.localPath
            let confinement = file.localFile.map { FileConfinement.forOpening($0.path, under: root) }
            switch placement {
            case .tab: workspace.openFile(file, confinement: confinement)
            case .side: workspace.openFileToSide(file, confinement: confinement)
            }
        }
        services.openComparisonHandler = { [weak self] comparison in
            self?.workspace.openComparison(
                repository: comparison.repository, path: comparison.path, origPath: comparison.origPath,
                sides: comparison.sides
            )
        }
        // Selecting a file in its folder hands it to no application, so it
        // needs no question, as a terminal link's reveal does not.
        services.revealHandler = { [weak self] file in
            effects.revealFile(file.url, self?.dialogParent)
        }
        // The file tab menu's Reveal in File Manager, the same way.
        window.tabs.revealFile = { [weak self] file in
            effects.revealFile(file.url, self?.dialogParent)
        }
        // A browser tab menu's Open in Default Browser: an http or https
        // page, which the user chose to hand on.
        window.tabs.openInDefaultBrowser = { [weak self] url in
            effects.openURL(url, self?.dialogParent)
        }
        // The desktop's default application for a file may run it, and a
        // file name is untrusted: asked first, showing the real target, as a
        // link outside the browser is.
        services.openExternallyHandler = { [weak self] file in
            let url = file.url
            effects.confirmURL(url, self?.dialogParent) { [weak self] in
                effects.openURL(url, self?.dialogParent)
            }
        }
        // `confirmHandler` keeps the host's own: a warning dialog over the
        // window, Cancel first and the default.

        let git = GitPanel(services: services)
        git.onRepositoryChanged = { [weak host] in host?.refresh() }
        host.register(FilesPanel(services: services, gitStatus: git.model))
        host.register(git)
        host.register(ComparePanel(services: services))
        // A port opens as `http://localhost:<port>`, which only a browser
        // handles: opened as a link to a web page is, with no question.
        let info = InfoPanel(services: services)
        info.openURL = { [weak self] url in effects.openURL(url, self?.dialogParent) }
        host.register(info)
    }
}
