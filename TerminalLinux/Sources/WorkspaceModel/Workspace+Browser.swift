//
//  Workspace+Browser.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalManager.swift (`newBrowserTab`,
//  `newBrowserPane`, `selectedBrowser` and the Browser menu's actions) at
//  c8401e4.
//

import Foundation
import TerminalCore

extension Workspace {
    /// Opens a browser tab in the selected project. Terminal stays
    /// project-oriented, so with no project open one is made first — with
    /// its terminal — and the browser opens beside it, as on macOS. An empty
    /// browser types into its address bar; one opened on a URL into its page.
    /// `source` is where the URL came from; a caller that cannot say gets
    /// `BrowserLoadPolicy`'s strictest rule.
    @discardableResult
    public func newBrowserTab(initialURL: String? = nil, source: BrowserURLSource = .restored) -> BrowserTab {
        let project = selectedProject ?? newProject()
        return project.newBrowserTab(
            initialURL: initialURL, source: source, initialFocus: initialURL == nil ? .addressBar : .webContent
        )
    }

    /// Opens a browser to the right of the focused pane; nil when it cannot
    /// be split beside.
    @discardableResult
    public func newBrowserPane(initialURL: String? = nil, source: BrowserURLSource = .restored) -> BrowserTab? {
        selectedProject?.newBrowserPane(
            initialURL: initialURL, source: source, initialFocus: initialURL == nil ? .addressBar : .webContent
        )
    }

    /// The focused pane's browser, if a browser is focused: what the Browser
    /// menu, its keys and the zoom keys act on.
    public var selectedBrowser: BrowserTab? {
        if case .browser(let browser)? = selectedProject?.focusedContent { return browser }
        return nil
    }
}
