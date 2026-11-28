//
//  BrowserLoadPolicyTests.swift
//  TerminalLinux
//

import Foundation
import Testing
import TerminalCore
import WorkspaceFakes

@testable import WorkspaceModel

/// What a browser loads from where — every cell of `BrowserLoadPolicy`'s
/// table — and the bounds on what a page chooses: its title and address.
@MainActor
struct BrowserLoadPolicyTests {
    // MARK: - The table

    /// One URL of each scheme the table has a column for.
    static let samples: [(column: String, uri: String)] = [
        ("http", "http://example.com/a"), ("https", "https://example.com/a"), ("file", "file:///etc/passwd"),
        ("about", "about:blank"), ("data", "data:text/html,<script>alert(1)</script>"), ("blob", "blob:https://a.example/1"),
        ("javascript", "javascript:alert(1)"), ("other", "mailto:someone@example.invalid"),
    ]

    private func row(_ source: BrowserURLSource) -> [String: BrowserURLDecision] {
        Dictionary(uniqueKeysWithValues: Self.samples.map { ($0.column, BrowserLoadPolicy.decision(for: $0.uri, from: source)) })
    }

    @Test func theAddressFieldLoadsWhatMacOSsFieldLoads() {
        #expect(row(.addressField) == [
            "http": .load, "https": .load, "file": .load, "about": .load, "data": .load,
            "blob": .refuse, "javascript": .refuse, "other": .refuse,
        ])
    }

    @Test func aWebPageNeverReachesALocalFile() {
        for page in ["https://evil.example/", "http://127.0.0.1:8000/x", nil, "data:text/html,x", "about:blank"] {
            #expect(row(.page(page)) == [
                "http": .load, "https": .load, "file": .refuse, "about": .load, "data": .load, "blob": .load,
                "javascript": .refuse, "other": .otherApplication,
            ], "\(page ?? "no page") in its own pane")
            #expect(row(.pageLink(page)) == [
                "http": .load, "https": .load, "file": .refuse, "about": .refuse, "data": .refuse, "blob": .refuse,
                "javascript": .refuse, "other": .otherApplication,
            ], "\(page ?? "no page")'s link in a new browser")
        }
    }

    @Test func aLocalPageMayOpenOtherLocalFiles() {
        let page = "file:///home/me/docs/index.html"
        #expect(BrowserLoadPolicy.decision(for: "file:///home/me/docs/b.html", from: .page(page)) == .load)
        #expect(BrowserLoadPolicy.decision(for: "file:///home/me/docs/b.html", from: .pageLink(page)) == .load)
        #expect(BrowserLoadPolicy.decision(for: "FILE:///x", from: .page("File:///y")) == .load, "in any case")
        #expect(BrowserLoadPolicy.decision(for: "data:text/html,x", from: .pageLink(page)) == .refuse)
    }

    @Test func aTerminalsLinkOpensOnlyAWebPage() {
        #expect(row(.terminal) == [
            "http": .load, "https": .load, "file": .refuse, "about": .refuse, "data": .refuse, "blob": .refuse,
            "javascript": .refuse, "other": .refuse,
        ])
        #expect(BrowserLoadPolicy.decision(for: "vscode://open?x", from: .terminal) == .refuse)
    }

    @Test func aRestoredAddressLoadsOnlyAWebPageAndShowsAFile() {
        #expect(row(.restored) == [
            "http": .load, "https": .load, "file": .showAddress, "about": .refuse, "data": .refuse, "blob": .refuse,
            "javascript": .refuse, "other": .refuse,
        ])
    }

    @Test func noSchemeIsNothingToLoad() {
        for source: BrowserURLSource in [.addressField, .page(nil), .pageLink(nil), .terminal, .restored] {
            #expect(BrowserLoadPolicy.decision(for: "example.com", from: source) == .refuse)
            #expect(BrowserLoadPolicy.decision(for: "", from: source) == .refuse)
            #expect(BrowserLoadPolicy.decision(for: ":x", from: source) == .refuse)
        }
        #expect(BrowserLoadPolicy.scheme(of: "HTTPS://a") == "https")
        #expect(BrowserLoadPolicy.scheme(of: "svn+ssh://a") == "svn+ssh")
        #expect(BrowserLoadPolicy.scheme(of: "1http://a") == nil)
        #expect(BrowserLoadPolicy.scheme(of: "/tmp/a:b") == nil)
    }

    @Test func thePanesOwnLoadIsMatchedAsWebKitSpellsIt() {
        #expect(BrowserLoadPolicy.sameDocument("file:///tmp/a b.html", "file:///tmp/a%20b.html"))
        #expect(BrowserLoadPolicy.sameDocument("file:///tmp/a.html", "file://localhost/tmp/a.html"))
        #expect(BrowserLoadPolicy.sameDocument("https://Example.com", "https://example.com/"))
        #expect(BrowserLoadPolicy.sameDocument("file:///tmp/a.html", "file:///tmp/a.html#part"))
        #expect(!BrowserLoadPolicy.sameDocument("file:///tmp/a.html", "file:///etc/passwd"))
        #expect(!BrowserLoadPolicy.sameDocument("file:///tmp/a.html", "https:///tmp/a.html"))
        #expect(!BrowserLoadPolicy.sameDocument("https://a.example/?q=1", "https://a.example/?q=2"))
    }

    // MARK: - A browser opened on a URL

    @Test func aBrowserOpensOnlyWhatItsSourceMayOpen() {
        let web = BrowserTab(initialURL: "https://example.com/", source: .terminal)
        #expect(web.initialURL == "https://example.com/" && web.loadsInitialURL)
        let script = BrowserTab(initialURL: "data:text/html,<script>x</script>", source: .terminal)
        #expect(script.initialURL == nil && !script.loadsInitialURL)
        let restoredFile = BrowserTab(initialURL: "file:///home/me/.ssh/id_rsa", source: .restored)
        #expect(restoredFile.initialURL == "file:///home/me/.ssh/id_rsa" && !restoredFile.loadsInitialURL)
        let restoredData = BrowserTab(initialURL: "data:text/html,x", source: .restored)
        #expect(restoredData.initialURL == nil)
        let mail = BrowserTab(initialURL: "mailto:a@example.invalid", source: .pageLink("https://a.example/"))
        #expect(mail.initialURL == nil, "another application's scheme is never a browser's page")
        let localLink = BrowserTab(initialURL: "file:///tmp/b.html", source: .pageLink("file:///tmp/a.html"))
        #expect(localLink.initialURL == "file:///tmp/b.html" && localLink.loadsInitialURL)
        #expect(BrowserTab(initialURL: "file:///tmp/b.html").loadsInitialURL == false, "no source: the strictest")
        let huge = "https://example.com/#" + String(repeating: "a", count: BrowserTab.maximumAddressBytes)
        #expect(BrowserTab(initialURL: huge, source: .terminal).initialURL == nil)
    }

    @Test func aTerminalOrAPageAsksAndTheModelChecksToo() throws {
        let (workspace, factory) = makeWorkspace()
        defer { withExtendedLifetime(factory) {} }
        let project = try #require(workspace.selectedProject)
        let terminal = try #require(factory.surface(for: project.selectedSession))
        for url in ["data:text/html,<script>x</script>", "mailto:a@example.invalid", "file:///etc/passwd", "javascript:x"] {
            terminal.report(.requestedBrowser(url: url, placement: .tab))
            terminal.report(.requestedBrowser(url: url, placement: .pane))
        }
        #expect(project.tabs.count == 1 && project.selectedTab?.allPanes.count == 1, "a terminal opens no browser on those")

        let browser = workspace.newBrowserTab()
        let surface = try #require(browser.surface as? FakeBrowserSurface)
        surface.report(.addressChanged("https://evil.example/"))
        let tabs = project.tabs.count
        surface.report(.requestedBrowser(url: "file:///etc/passwd", placement: .tab))
        surface.report(.requestedBrowser(url: "data:text/html,x", placement: .pane))
        #expect(project.tabs.count == tabs && project.selectedTab?.allPanes.count == 1, "nor a web page on a file or data:")

        surface.report(.addressChanged("file:///home/me/docs/a.html"))
        surface.report(.requestedBrowser(url: "file:///home/me/docs/b.html", placement: .tab))
        #expect(project.tabs.count == tabs + 1)
        let opened = try #require(workspace.selectedBrowser)
        #expect(opened.initialURL == "file:///home/me/docs/b.html" && opened.loadsInitialURL, "a local page's local link opens")
    }

    // MARK: - The snapshot

    @Test func theSnapshotKeepsOnlyWhatARestoreTakesBack() {
        let browser = BrowserTab(initialURL: "https://example.com/start", source: .terminal, initialFocus: .none)
        #expect(browser.snapshotURL == "https://example.com/start", "before the page reports, where it opened")
        browser.handle(.addressChanged("https://example.com/landed"))
        #expect(browser.snapshotURL == "https://example.com/landed")
        browser.handle(.addressChanged("about:blank"))
        #expect(browser.snapshotURL == nil, "a page gone to about:blank is not saved, as on macOS — not its opening address")
        browser.handle(.addressChanged("data:text/html,<script>x</script>"))
        #expect(browser.snapshotURL == nil, "nor a data: page")
        browser.handle(.addressChanged("file:///tmp/a.html"))
        #expect(browser.snapshotURL == "file:///tmp/a.html", "a local file is, to come back shown but not loaded")
        let waiting = BrowserTab(initialURL: "file:///tmp/a.html", source: .restored)
        waiting.handle(.addressChanged(""))
        #expect(waiting.snapshotURL == "file:///tmp/a.html", "a file waiting in the field keeps waiting")
    }

    @Test func aRestoredFileWaitsAndAScriptPageIsDropped() throws {
        let pane: (String) -> ProjectSnapshot.LayoutSnapshot = {
            .pane(ProjectSnapshot.PaneSnapshot(content: .browser(url: $0), weight: 1))
        }
        let snapshot = SessionSnapshot(projects: [ProjectSnapshot(tabs: [
            ProjectSnapshot.TabSnapshot(layout: pane("file:///home/me/.ssh/id_rsa"), focusedPaneIndex: 0),
            ProjectSnapshot.TabSnapshot(layout: pane("data:text/html,<script>fetch('x')</script>"), focusedPaneIndex: 0),
            ProjectSnapshot.TabSnapshot(layout: pane("https://example.com/"), focusedPaneIndex: 0),
        ])])
        let workspace = Workspace()
        let factory = FakeSurfaceFactory()
        defer { withExtendedLifetime(factory) {} }
        workspace.surfaceFactory = factory
        #expect(workspace.restore(from: snapshot))
        let browsers = try #require(workspace.selectedProject?.tabs).compactMap { tab -> BrowserTab? in
            if case .browser(let browser)? = tab.focusedContent { return browser }
            return nil
        }
        #expect(browsers.map(\.initialURL) == ["file:///home/me/.ssh/id_rsa", nil, "https://example.com/"])
        #expect(browsers.map(\.loadsInitialURL) == [false, false, true])
    }

    @Test func theSnapshotWriterRefusesAFileTheNextLaunchWouldNotRead() throws {
        let temporary = TemporaryPaths()
        let url = temporary.paths.sessionSnapshotFile
        let small = SessionSnapshot(projects: [])
        try SessionSnapshotFile.save([small], to: url)
        let before = try Data(contentsOf: url)
        let pane = ProjectSnapshot.LayoutSnapshot.pane(
            ProjectSnapshot.PaneSnapshot(content: .browser(url: "https://example.com/" + String(repeating: "a", count: 4096)), weight: 1)
        )
        let big = SessionSnapshot(projects: [ProjectSnapshot(tabs: [ProjectSnapshot.TabSnapshot(layout: pane, focusedPaneIndex: 0)])])
        #expect(throws: POSIXError.self) { try SessionSnapshotFile.save([big], to: url, maximumSize: 2048) }
        #expect(try Data(contentsOf: url) == before, "the file on disk is kept as it was")
    }

    // MARK: - What a page chooses, bounded in bytes

    // The bound itself is TerminalCore's (`UntrustedTextTests`); these are
    // the places the browser applies it.

    @Test func aTitleIsBoundedWhereItIsKept() {
        let browser = BrowserTab()
        let marks = "e" + String(repeating: "\u{0301}", count: 1_000_000)
        browser.handle(.titleChanged(marks))
        #expect(browser.title.utf8.count <= BrowserTab.maximumTitleBytes + 3)
        #expect(BrowserTab.displayTitle(marks).utf8.count <= BrowserTab.maximumTitleBytes + 3)
    }

    @Test func anAddressTooLongToHoldIsShownCutAndNeverSaved() {
        let browser = BrowserTab()
        let long = "https://example.com/#" + String(repeating: "x", count: 3_000_000)
        browser.handle(.addressChanged(long))
        #expect(browser.isAddressTooLong && browser.urlString.utf8.count <= BrowserTab.maximumAddressBytes)
        #expect(browser.snapshotURL == nil && browser.shareURL == nil)
        #expect(browser.title == "example.com")
        browser.handle(.addressChanged("https://example.com/short"))
        #expect(!browser.isAddressTooLong && browser.snapshotURL == "https://example.com/short")
    }
}
