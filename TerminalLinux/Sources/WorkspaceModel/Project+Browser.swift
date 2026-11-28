//
//  Project+Browser.swift
//  TerminalLinux
//
//  Ported from terminal/Project.swift (`newBrowserTab`, `newBrowserPane`,
//  `makeBrowser`) at c8401e4.
//

import Foundation
import TerminalCore

extension Project {
    /// Opens a browser as a new tab beside the selection and selects it. The
    /// tab follows, for the panels, the terminal it was opened from.
    /// `source` says where `initialURL` came from (`BrowserLoadPolicy`).
    @discardableResult
    public func newBrowserTab(
        initialURL: String? = nil, source: BrowserURLSource = .restored,
        initialFocus: BrowserTab.InitialFocus = .addressBar
    ) -> BrowserTab {
        let context = selectedSession
        let browser = makeBrowser(initialURL: initialURL, source: source, initialFocus: initialFocus)
        let tab = makeTab(content: .browser(browser))
        tab.contextSession = context
        insertNextToSelected(tab)
        select(tabID: tab.id)
        return browser
    }

    /// Opens a browser on `edge` of the focused pane of the selected tab, or
    /// of `paneID` in whichever tab holds it. Nil, opening nothing, when that
    /// pane cannot be split beside — a diff or a comparison.
    @discardableResult
    public func newBrowserPane(
        toward edge: PaneDropEdge = .right, beside paneID: UUID? = nil, initialURL: String? = nil,
        source: BrowserURLSource = .restored, initialFocus: BrowserTab.InitialFocus = .addressBar
    ) -> BrowserTab? {
        let tab = paneID.flatMap { id in tabs.first { $0.layout.contains(id) } } ?? selectedTab
        guard let tab else { return nil }
        let target = paneID ?? tab.focusedPaneID
        guard tab.allPanes.first(where: { $0.id == target })?.content.canSplit == true else { return nil }
        let browser = makeBrowser(initialURL: initialURL, source: source, initialFocus: initialFocus)
        tab.split(Pane(content: .browser(browser)), toward: edge, beside: target)
        select(tabID: tab.id)
        return browser
    }

    func makeBrowser(initialURL: String?, source: BrowserURLSource, initialFocus: BrowserTab.InitialFocus) -> BrowserTab {
        let browser = BrowserTab(initialURL: initialURL, source: source, initialFocus: initialFocus)
        adopt(.browser(browser))
        return browser
    }

    /// A link the surface of content `contentID` asked to open elsewhere —
    /// a page's link menu, a page link opened in a new window by a click, a
    /// URL in a terminal's menu. Its page takes the keyboard, as macOS's
    /// browser opened on a URL does. A new pane goes beside the pane that
    /// asked; one that cannot be split beside gets a tab instead.
    ///
    /// Nothing opens for a URL its source may not open in a new browser
    /// (`BrowserLoadPolicy`): a browser's request is its page's link, from
    /// that page's address; anything else's is a terminal's. The surfaces
    /// already ask the same table; this is the model's own word on it.
    func openRequestedBrowser(_ url: String, placement: BrowserPlacement, from contentID: UUID) {
        let requester = tabs.lazy.flatMap(\.allContents).first { $0.id == contentID }
        let source: BrowserURLSource
        if case .browser(let browser)? = requester {
            source = .pageLink(browser.urlString)
        } else {
            source = .terminal
        }
        guard BrowserLoadPolicy.decision(for: url, from: source) == .load else { return }
        switch placement {
        case .tab:
            newBrowserTab(initialURL: url, source: source, initialFocus: .webContent)
        case .pane:
            let paneID = tabs.lazy.compactMap { $0.paneID(forContent: contentID) }.first
            if newBrowserPane(beside: paneID, initialURL: url, source: source, initialFocus: .webContent) == nil {
                newBrowserTab(initialURL: url, source: source, initialFocus: .webContent)
            }
        case .window:
            // With the source, as a tab here is: without it the new window's
            // browser would take the URL as restored, and a local page's
            // link to a local file would only wait in its address field.
            if let open = workspace?.openBrowserWindow {
                open(url, source)
            } else {
                newBrowserTab(initialURL: url, source: source, initialFocus: .webContent)
            }
        }
    }
}
