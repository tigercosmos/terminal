//
//  BrowserTests.swift
//  TerminalLinux
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import Testing
import TerminalCore
import WorkspaceFakes

@testable import WorkspaceModel

/// The browser pane's model: what it shows, where it opens, what the commands
/// do with it, and how it is saved and restored.
@MainActor
struct BrowserTests {
    // MARK: - Untrusted titles

    @Test func aTitleCannotBreakALineOrReorderText() {
        #expect(BrowserTab.displayTitle("  Inbox\n\t(3)  ") == "Inbox (3)")
        #expect(BrowserTab.displayTitle("Safe\u{202E}txt.exe") == "Safe\u{FFFD}txt.exe")
        #expect(BrowserTab.displayTitle("a\u{2066}b\u{200F}c\u{2028}d") == "a\u{FFFD}b\u{FFFD}c\u{FFFD}d")
        #expect(BrowserTab.displayTitle("bell\u{07}escape\u{1B}[31m") == "bell\u{2407}escape\u{241B}[31m")
        #expect(BrowserTab.displayTitle("del\u{7F}c1\u{9B}") == "del\u{2421}c1\u{FFFD}")
        let long = String(repeating: "x", count: 500)
        #expect(BrowserTab.displayTitle(long) == String(repeating: "x", count: BrowserTab.maximumTitleLength) + "…")
    }

    /// A page's title is a sentence someone wrote: its emoji keep their
    /// variation selectors, joiners and flag tags; an invisible character
    /// outside one still shows.
    @Test func aTitleKeepsItsEmojiWhole() {
        let emoji = "\u{2764}\u{FE0F} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} 1\u{FE0F}\u{20E3} "
            + "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F} \u{0645}\u{06CC}\u{200C}\u{062E}"
        #expect(BrowserTab.displayTitle("News \(emoji)") == "News \(emoji)")
        #expect(BrowserTab.displayTitle("re\u{200D}port \u{FE0F}x\u{E0041}") == "re\u{FFFD}port \u{FFFD}x\u{FFFD}")
    }

    @Test func theTitleIsThePagesElseItsHostElseNewTab() {
        let browser = BrowserTab()
        #expect(browser.title == "New Tab")
        browser.handle(.addressChanged("https://example.com/docs"))
        #expect(browser.title == "example.com")
        browser.handle(.titleChanged("Docs\u{202E}"))
        #expect(browser.title == "Docs\u{FFFD}")
        browser.handle(.titleChanged("   "))
        #expect(browser.title == "example.com")
        browser.handle(.addressChanged("about:blank"))
        #expect(browser.title == "New Tab" && browser.isBlank)
    }

    @Test func onlyAWebPageGoesToAnotherBrowser() {
        let browser = BrowserTab()
        for (address, shared) in [
            ("https://example.com/", true), ("http://localhost:3000/", true), ("file:///etc/passwd", false),
            ("data:text/html,hi", false), ("about:blank", false),
        ] {
            browser.handle(.addressChanged(address))
            #expect((browser.shareURL != nil) == shared, "\(address)")
        }
    }

    @Test func theSnapshotKeepsTheOpeningAddressUntilThePageReportsOne() {
        let browser = BrowserTab(initialURL: "https://example.com", initialFocus: .none)
        #expect(browser.snapshotURL == "https://example.com")
        browser.handle(.addressChanged("https://example.com/landed"))
        #expect(browser.snapshotURL == "https://example.com/landed")
        #expect(BrowserTab().snapshotURL == nil)
        #expect(BrowserTab(initialURL: "").snapshotURL == nil)
    }

    /// codex-P 5: a restored local file left for `about:blank` is not saved
    /// again — the page has an address of its own now, one that saves
    /// nothing — while no address at all, before any page, keeps it.
    @Test func aPageGoneToAboutBlankNoLongerSavesTheOpeningAddress() {
        let browser = BrowserTab(initialURL: "file:///home/me/report.html", source: .restored, initialFocus: .none)
        #expect(browser.snapshotURL == "file:///home/me/report.html" && !browser.loadsInitialURL)
        browser.handle(.addressChanged(""))
        #expect(browser.snapshotURL == "file:///home/me/report.html", "no page yet: the waiting address is kept")
        browser.handle(.addressChanged("about:blank"))
        #expect(browser.isBlank && browser.snapshotURL == nil, "about:blank saves nothing, and nothing in its place")
        browser.handle(.addressChanged(""))
        #expect(browser.snapshotURL == nil)
    }

    @Test func theInitialFocusIsTakenOnce() {
        let browser = BrowserTab(initialURL: "https://example.com", initialFocus: .webContent)
        #expect(browser.consumeInitialFocus() == .webContent)
        #expect(browser.consumeInitialFocus() == nil)
    }

    // MARK: - Zoom

    @Test func zoomWalksMacOSsStepsAndStopsAtTheEnds() throws {
        #expect(BrowserTab.zoomStep(from: 1, by: 1) == 1.1)
        #expect(BrowserTab.zoomStep(from: 1, by: -1) == 0.9)
        #expect(BrowserTab.zoomStep(from: 1.05, by: 1) == 1.1)
        #expect(BrowserTab.zoomStep(from: 3, by: 1) == nil)
        #expect(BrowserTab.zoomStep(from: 0.5, by: -1) == nil)

        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let browser = workspace.newBrowserTab(initialURL: "https://example.com")
        let surface = try #require(browser.surface as? FakeBrowserSurface)
        #expect(!browser.canResetZoom && browser.canZoom(by: 1))
        browser.zoom(by: 1)
        browser.zoom(by: 1)
        #expect(surface.zoomLevel == 1.25 && browser.canResetZoom)
        surface.zoomLevel = 3
        #expect(!browser.canZoom(by: 1) && browser.canZoom(by: -1))
        browser.resetZoom()
        #expect(surface.zoomLevel == 1)
        #expect(!BrowserTab().canZoom(by: 1), "no surface, nothing to zoom: the key goes elsewhere")
    }

    // MARK: - Opening

    @Test func aBrowserTabOpensBesideTheSelectionFollowingItsTerminal() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let project = try #require(workspace.selectedProject)
        let terminal = try #require(project.selectedSession)
        project.newSession()
        project.select(index: 0)
        let browser = workspace.newBrowserTab()
        #expect(project.tabs.count == 3)
        #expect(project.tabs[1].focusedContent?.id == browser.id && project.selectedTab === project.tabs[1])
        #expect(project.tabs[1].contextSession === terminal)
        #expect(browser.consumeInitialFocus() == .addressBar, "an empty browser types into its address bar")
        #expect(workspace.newBrowserTab(initialURL: "https://example.com").consumeInitialFocus() == .webContent)
        #expect(project.selectedSession === terminal, "the panels still follow the terminal")
    }

    @Test func aBrowserTabWithNoProjectOpensOneFirst() throws {
        let workspace = Workspace()
        let factory = FakeSurfaceFactory()
        defer { withExtendedLifetime(factory) {} }
        workspace.surfaceFactory = factory
        workspace.newBrowserTab(initialURL: "https://example.com")
        let project = try #require(workspace.selectedProject)
        #expect(project.tabs.count == 2 && project.sessions.count == 1)
        #expect(project.focusedContent.map { if case .browser = $0 { true } else { false } } == true)
    }

    @Test func aBrowserPaneOpensRightOfTheFocusedPane() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let tab = try #require(workspace.tab)
        let terminal = try #require(tab.focusedPane)
        let browser = try #require(workspace.newBrowserPane(initialURL: "https://example.com"))
        guard case .split(let split) = tab.layout else {
            Issue.record("expected a split")
            return
        }
        #expect(split.axis == .horizontal && split.first.allPanes.first?.id == terminal.id)
        #expect(tab.focusedContent?.id == browser.id)
    }

    /// The links a surface asks to open: a page's or a terminal's menu.
    @Test func requestedBrowsersOpenWhereTheyWereAskedFor() throws {
        let (workspace, factory) = makeWorkspace()
        let project = try #require(workspace.selectedProject)
        let terminal = try #require(factory.surface(for: project.selectedSession))

        terminal.report(.requestedBrowser(url: "https://example.com/a", placement: .tab))
        #expect(project.tabs.count == 2)
        let tabBrowser = try #require(workspace.selectedBrowser)
        #expect(tabBrowser.initialURL == "https://example.com/a" && tabBrowser.consumeInitialFocus() == .webContent)

        let surface = try #require(tabBrowser.surface as? FakeBrowserSurface)
        surface.report(.requestedBrowser(url: "https://example.com/b", placement: .pane))
        let tab = try #require(project.selectedTab)
        #expect(tab.allPanes.count == 2 && workspace.selectedBrowser?.initialURL == "https://example.com/b")

        // No window to open: a tab instead. With one, the app's hook.
        surface.report(.requestedBrowser(url: "https://example.com/c", placement: .window))
        #expect(project.tabs.count == 3 && workspace.selectedBrowser?.initialURL == "https://example.com/c")
        var windows: [(url: String, source: BrowserURLSource)] = []
        workspace.openBrowserWindow = { windows.append(($0, $1)) }
        surface.report(.requestedBrowser(url: "https://example.com/d", placement: .window))
        #expect(windows.map(\.url) == ["https://example.com/d"] && project.tabs.count == 3)
        // Where the link came from goes with it: the page's, so a local
        // page's link to a local file loads in the new window, as in a tab.
        #expect(windows.map(\.source) == [.pageLink(tabBrowser.urlString)])
        surface.report(.addressChanged("file:///srv/docs/index.html"))
        surface.report(.requestedBrowser(url: "file:///srv/docs/two.html", placement: .window))
        #expect(windows.last?.source == .pageLink("file:///srv/docs/index.html"))
        terminal.report(.requestedBrowser(url: "https://example.com/e", placement: .window))
        #expect(windows.last?.url == "https://example.com/e" && windows.last?.source == .terminal)
    }

    @Test func thePageReportsReachTheTabAndTheProject() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let browser = workspace.newBrowserTab()
        let surface = try #require(browser.surface as? FakeBrowserSurface)
        var changes = 0
        let observation = workspace.objectWillChange.sink { changes += 1 }
        surface.report(.addressChanged("https://example.com/"))
        surface.report(.titleChanged("Example"))
        surface.report(.loadingChanged(true))
        surface.report(.faviconChanged)
        #expect(browser.urlString == "https://example.com/" && browser.title == "Example" && browser.isLoading)
        #expect(browser.faviconRevision == 1)
        #expect(workspace.tab?.displayTitle == "Example")
        #expect(changes >= 4)
        observation.cancel()
        surface.report(.focusChanged(true))
        #expect(workspace.selectedBrowser === browser)
    }

    @Test func closingABrowserClosesItsSurface() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let browser = workspace.newBrowserTab()
        let surface = try #require(browser.surface as? FakeBrowserSurface)
        workspace.selectedProject?.closeFocusedPane()
        #expect(surface.closeCount == 1)
        #expect(workspace.selectedBrowser == nil)
    }

    // MARK: - Commands

    @Test func theBrowserCommandsActOnlyOnAFocusedBrowser() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let ids: [CommandID] = [.focusAddressBar, .reloadPage, .stopLoading]
        for id in ids {
            #expect(Command.named(id)?.isEnabled(in: workspace) == false, "\(id) with a terminal focused")
        }
        #expect(Command.named(.newBrowserTab)?.isEnabled(in: workspace) == true)
        #expect(Command.named(.newBrowserPane)?.isEnabled(in: workspace) == true)

        let browser = workspace.newBrowserTab()
        let surface = try #require(browser.surface as? FakeBrowserSurface)
        for id in ids {
            let command = try #require(Command.named(id))
            #expect(command.isEnabled(in: workspace), "\(id) with a browser focused")
            command.run(in: workspace)
        }
        #expect(surface.addressFocusCount == 1 && surface.reloadCount == 1 && surface.stopCount == 1)
        #expect(!workspace.canFind, "a page has no Find, as on macOS")
    }

    @Test func openInDefaultBrowserTakesOnlyAWebPage() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        var opened: [URL] = []
        workspace.setHook({ workspace in workspace.selectedBrowser?.shareURL.map { opened.append($0) } }, for: .openInDefaultBrowser)
        let command = try #require(Command.named(.openInDefaultBrowser))
        #expect(!command.isEnabled(in: workspace))
        let browser = workspace.newBrowserTab()
        let surface = try #require(browser.surface as? FakeBrowserSurface)
        surface.report(.addressChanged("file:///home/me/page.html"))
        #expect(!command.isEnabled(in: workspace))
        surface.report(.addressChanged("https://example.com/"))
        command.run(in: workspace)
        #expect(opened.map(\.absoluteString) == ["https://example.com/"])
    }

    /// The Mac's ⌘L and ⌘R, with Alt for ⌘, and the Linux Ctrl+Shift keys
    /// beside them.
    @Test func theBrowserKeysAreTheMacOnes() {
        #expect(Command.named(.focusAddressBar)?.accelerators == ["<Alt>l", "<Control><Shift>l"])
        #expect(Command.named(.reloadPage)?.accelerators == ["<Alt>r", "<Control><Shift>r"])
        #expect(Command.named(.newBrowserTab)?.accelerators == [])
    }

    // MARK: - Saving and restoring

    @Test func aBrowserIsSavedAndRestoredAtItsAddress() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let project = try #require(workspace.selectedProject)
        let tabBrowser = workspace.newBrowserTab(initialURL: "https://example.com/start")
        (tabBrowser.surface as? FakeBrowserSurface)?.report(.addressChanged("https://example.com/landed"))
        project.select(index: 0)
        let paneBrowser = try #require(workspace.newBrowserPane())
        #expect(paneBrowser.snapshotURL == nil)

        let saved = workspace.makeSnapshot().snapshot
        let data = try SessionSnapshotFile.encode([saved])
        let decoded = try #require(try SessionSnapshotFile.decode(data).first)
        let restored = Workspace()
        let restoredFactory = FakeSurfaceFactory()
        defer { withExtendedLifetime(restoredFactory) {} }
        restored.surfaceFactory = restoredFactory
        #expect(restored.restore(from: decoded))
        let tabs = try #require(restored.selectedProject?.tabs)
        #expect(tabs.count == 2)
        let browsers = tabs.flatMap(\.allContents).compactMap { content -> BrowserTab? in
            if case .browser(let browser) = content { return browser }
            return nil
        }
        #expect(browsers.map(\.initialURL) == [nil, "https://example.com/landed"])
        #expect(browsers.allSatisfy { $0.consumeInitialFocus() == BrowserTab.InitialFocus.none })
        #expect(tabs[0].focusedContent?.id == browsers[0].id, "the split's browser keeps the focus")
    }
}
