//
//  ShellCheck+Browser.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CheckSupport
import Foundation
import GtkInterop
import ShellBrowser
import ShellSessions
import SurfacePointer
import TerminalApp
import WorkspaceModel

/// The browser pane, end to end: opened from the menu's action and the
/// palette, a loopback page typed into its address bar, its title and
/// address in the tab, back, forward and reload, page zoom, a link's menu,
/// a URL printed in a terminal, JavaScript dialogs and whose keyboard they
/// take, a hostile page, what a page may load from where, the WebKit
/// features a page does not get, windows a page cannot open, links too long
/// to hand on, a local file and a restored one, history steps back to a
/// local file, a file dropped on the page, Open in Default Browser and Copy
/// Address, and — after the relaunch — the page restored.
///
/// Nothing leaves the machine: every page is the check's own, served by
/// `CheckWebServer` on 127.0.0.1 at a port the system chose, or a file the
/// check wrote; the shell's browser factory sends every other request to a
/// closed loopback port (`AppEffects.browserProxy`). Open in Default
/// Browser and a page's link to another application reach the recorder.
extension ShellCheck {
    /// The link menus `surface` has built, recorded from the first call on
    /// by the observer this attaches (`BrowserSurface.linkMenuObserver`).
    func linkMenus(of surface: BrowserSurface) -> LinkMenuRecord {
        if let found = linkMenuRecords.first(where: { $0.surface.object === surface }) { return found.record }
        let record = LinkMenuRecord()
        surface.linkMenuObserver = { [weak record] offered in record?.last = offered }
        linkMenuRecords.append((Weak(surface), record))
        return record
    }

    func browserPane() async throws {
        let input = try unwrap(input, "the injector")
        let server = try browserServer()
        let base = "http://127.0.0.1:\(server.port)"
        let project = try unwrap(workspace.projects.first, "the first project")
        workspace.select(projectID: project.id)
        let home = try unwrap(project.tabs.first, "the first tab")
        project.select(tabID: home.id)
        try await placeAndFocusWindow()
        let tabsBefore = project.tabs.count

        // The menu has the browser's items, and a browser's keys are
        // nobody's while a terminal is focused.
        let menu = Self.menuActions(AppCommands.primaryMenu(for: workspace))
        expect(
            ["app.new-browser-tab", "app.focus-address-bar", "app.reload-page", "app.stop-loading", "app.open-in-default-browser"]
                .allSatisfy(menu.contains),
            "the menu has New Browser Tab and the Browser submenu's four items"
        )
        expect(
            !isActionEnabled("reload-page") && !isActionEnabled("focus-address-bar"),
            "with a terminal focused, Reload Page and Focus Address Bar are off, so their keys reach the terminal"
        )

        // New Browser Tab, as the menu item runs it: an empty browser beside
        // the selected tab, typing into its address bar.
        activate("new-browser-tab")
        try await until("a browser tab") { project.tabs.count == tabsBefore + 1 && project.focusedContent?.isBrowser == true }
        let restoredTab = try unwrap(project.selectedTab, "the browser's tab")
        let browser = try unwrap(project.focusedContent?.browser, "the browser")
        let surface = try unwrap(browser.surface as? BrowserSurface, "the browser's surface")
        expect(project.tabs.firstIndex { $0 === restoredTab } == 1, "it opens beside the selected tab")
        do {
            try await until("the address bar to take the keyboard") { [self] in isFocus(inside: surface.addressEntry) }
        } catch {
            let focus = focusedWidget().map { String(cString: terminal_object_type_name(UnsafeMutableRawPointer($0))) }
            throw CheckFailure("\(error); the keyboard is in \(focus ?? "nothing"), the window is active: \(gtk_window_is_active(window.window) != 0)")
        }
        expect(surface.page == .blank && browser.title == "New Tab", "an empty browser shows the globe, titled New Tab")
        try await until("Focus Address Bar to turn on") { [self] in isActionEnabled("focus-address-bar") }
        expect(true, "with a browser focused, Focus Address Bar is on")

        // Typing a loopback address: macOS's rule takes host:port over http.
        input.type("127.0.0.1:\(server.port)/one.html")
        input.tap(Keysym.returnKey)
        try await until("page one", timeout: 15) { browser.title == "Check Page One" }
        expect(browser.urlString == "\(base)/one.html", "typing 127.0.0.1:port loads it over http (\(browser.urlString))")
        expect(stripTitle(of: restoredTab) == "Check Page One", "the page's title is the tab's")
        expect(window.title == "Check Page One", "and the window's")
        let shownAddress = String(cString: gtk_editable_get_text(terminal_gtk_editable(surface.addressEntry)))
        expect(shownAddress == "\(base)/one.html", "the address bar shows the page's real address")
        try await until("the page's icon", timeout: 8) { surface.favicon != nil }
        let iconSide = surface.favicon.map { max(gdk_texture_get_width($0), gdk_texture_get_height($0)) } ?? 0
        expect(iconSide > 0 && iconSide <= 64, "the page's icon arrives, for the tab, kept at most 64 pixels (\(iconSide))")
        try await shoot("browser-page")

        // A real click on the page's link, then back, forward and reload.
        try await clickPage(surface, x: 60, y: 40)
        try await until("page two") { browser.title == "Check Page Two" }
        expect(browser.urlString == "\(base)/two.html", "clicking a link in the page follows it")
        gtk_widget_activate(surface.backButton)
        try await until("back to page one") { browser.title == "Check Page One" }
        gtk_widget_activate(surface.forwardButton)
        try await until("forward to page two") { browser.title == "Check Page Two" }
        expect(true, "Back and Forward walk the history")
        let loads = server.requests(for: "/two.html")
        surface.focus()
        activate("reload-page")
        try await until("the reload") { server.requests(for: "/two.html") > loads }
        expect(true, "Reload Page loads the page again")

        // Zoom: the page's, not the terminal font.
        let fontSize = shell!.settings.fontSize
        activate("zoom-in")
        try await until("the page's zoom") { abs(surface.zoomLevel - 1.1) < 0.001 }
        expect(shell!.settings.fontSize == fontSize, "Zoom In with a browser focused zooms the page (1.1), not the terminal font")
        try await until("Actual Size to turn on") { [self] in isActionEnabled("zoom-reset") }
        activate("zoom-reset")
        try await until("the page's own size") { abs(surface.zoomLevel - 1) < 0.001 }
        expect(true, "Actual Size takes the page back to 1")

        // A link's menu: a real right-click on it.
        surface.navigate(to: "\(base)/one.html")
        try await until("page one again") { browser.title == "Check Page One" && !browser.isLoading }
        let linkMenus = linkMenus(of: surface)
        try await rightClickPage(surface, x: 60, y: 40)
        try await until("the link's menu") { linkMenus.last != nil }
        expect(
            linkMenus.last?.link == "\(base)/two.html"
                && linkMenus.last?.items == ["Open Link in New Tab", "Open Link in New Pane", "Open Link in New Window"],
            "a link's context menu offers it in a new tab, a new pane and a new window (\(linkMenus.last.map { "\($0)" } ?? "none"))"
        )
        try await shoot("browser-link-menu", focus: false, bothThemes: false)
        input.tap(Keysym.escape)
        await settle(0.3)
        let tabCount = project.tabs.count
        activateLink(surface, "open-in-new-tab", "\(base)/two.html")
        try await until("the link's tab") { project.tabs.count == tabCount + 1 && project.focusedContent?.browser?.title == "Check Page Two" }
        expect(true, "Open Link in New Tab opens the page in a tab beside it")
        let linkTab = try unwrap(project.selectedTab, "the link's tab")
        project.close(linkTab)
        try await until("the link's tab to close") { project.tabs.count == tabCount }
        project.select(tabID: restoredTab.id)
        activateLink(surface, "open-in-new-pane", "\(base)/two.html")
        try await until("the link's pane") { restoredTab.allPanes.count == 2 }
        try await until("the pane's page") { restoredTab.focusedContent?.browser?.title == "Check Page Two" }
        expect(true, "Open Link in New Pane opens it beside the browser, in its tab")
        try await shoot("browser-two-panes")
        if let pane = restoredTab.focusedContent { project.closeContent(pane) }
        try await until("one pane again") { restoredTab.allPanes.count == 1 }

        // Open Link in New Window: a window of its own, the page a tab in
        // it beside its terminal.
        let shell = try unwrap(shell, "the shell")
        activateLink(surface, "open-in-new-window", "\(base)/two.html")
        try await until("the link's window") { shell.windows.count == 2 }
        let linkWindow = try unwrap(shell.windows.last, "the link's window")
        try await until("its page") { linkWindow.workspace.selectedBrowser?.title == "Check Page Two" }
        expect(
            linkWindow.workspace.selectedProject?.sessions.count == 1,
            "Open Link in New Window opens a window with the page as a tab beside a terminal"
        )
        shell.close(linkWindow)
        try await until("the link's window to close") { shell.windows.count == 1 }
        project.select(tabID: restoredTab.id)
        try await placeAndFocusWindow()

        // Ctrl+Shift+L, a real key: the address bar, its text selected.
        surface.focus()
        try await until("the page to have the keyboard") { [self] in
            guard let view = surface.webView else { return false }
            return isFocus(inside: view)
        }
        input.tap(UInt(Character("l").asciiValue!), holding: [Keysym.controlL, Keysym.shiftL])
        try await until("Ctrl+Shift+L to reach the address bar") { [self] in isFocus(inside: surface.addressEntry) }
        expect(true, "Ctrl+Shift+L focuses the address bar")

        try await terminalLinkOpensBrowser(project: project, home: home, url: "\(base)/two.html")
        project.select(tabID: restoredTab.id)
        try await javaScriptDialogs(surface: surface, browser: browser, base: base)
        try await dialogsTakeOnlyTheirOwnPanesKeyboard(project: project, home: home, base: base)
        project.select(tabID: restoredTab.id)
        try await hostilePages(project: project, surface: surface, browser: browser, base: base)
        try await webPagesReachNoLocalFile(project: project, surface: surface, browser: browser, base: base)
        try await pagesGetNoPeerConnectionNorWindows(surface: surface, browser: browser, base: base)
        try await cutLinksLeaveForNothing(surface: surface, browser: browser, base: base)
        try await localFile(project: project, surface: surface, browser: browser, base: base)
        project.select(tabID: restoredTab.id)

        // Anything but loopback goes to the check's closed proxy port: the
        // load fails here, and nothing leaves the machine.
        surface.navigate(to: "http://outside.invalid/")
        try await until("the outside load to fail", timeout: 15) { surface.page == .error }
        expect(surface.errorMessage != nil, "a page off the machine fails at the check's closed proxy (\(surface.errorMessage ?? ""))")
        try await shoot("browser-error")

        // Open in Default Browser: the recorder, never the desktop.
        surface.navigate(to: "\(base)/one.html")
        try await until("page one for the default browser") { browser.title == "Check Page One" && !browser.isLoading }
        let opened = recorder.openedURLs.count
        activate("open-in-default-browser")
        expect(
            recorder.openedURLs.count == opened + 1 && recorder.openedURLs.last?.absoluteString == "\(base)/one.html",
            "Open in Default Browser hands the page's address to the desktop's handler"
        )
        // Share's Copy Address, for a web page: its address, on the clipboard.
        expect(
            surface.canCopyAddress && gtk_widget_get_sensitive(surface.shareButton) != 0,
            "a web page has Share and its Copy Address"
        )
        gtk_widget_activate_action_variant(surface.widget, "browser.copy-address", nil)
        try await until("the copied address") { [self] in browserClipboardText() == "\(base)/one.html" }
        expect(true, "Copy Address puts the page's address on the clipboard")

        // Left for the relaunch: this tab, on page one, not the last tab
        // (the quit step's jobs run in the last), not selected.
        project.select(tabID: home.id)
        browserRestoreAddress = "\(base)/one.html"
    }

    /// The tab saved at quit comes back at its page, and loads it.
    func browserAfterRelaunch() async throws {
        let address = try unwrap(browserRestoreAddress, "the browser's saved address")
        let project = try unwrap(workspace.projects.first, "the first project")
        let browser = try unwrap(
            project.tabs.lazy.compactMap { $0.focusedContent?.browser }.first, "a restored browser"
        )
        expect(browser.snapshotURL == address, "the browser tab comes back at its address")
        try await until("the restored page", timeout: 15) { browser.title == "Check Page One" }
        expect(browser.urlString == address, "and loads it")
        if let tab = project.tabs.first(where: { $0.focusedContent?.browser === browser }) {
            project.close(tab)
        }
        browserServerInstance?.stop()
        browserServerInstance = nil
    }

    // MARK: - Parts

    /// A URL printed in a terminal, offered from its context menu.
    private func terminalLinkOpensBrowser(project: Project, home: PaneTab, url: String) async throws {
        project.select(tabID: home.id)
        let session = try unwrap(home.sessions.first, "the first tab's terminal")
        try await untilGTKFocus(on: home)
        try await run("echo \(url)", in: session, expecting: url)
        let terminal = try unwrap(surface(session), "the terminal surface")
        // A link no browser should open — a `data:` page behind an OSC 8
        // link's harmless text, another application's scheme, a web link
        // longer than a browser holds (codex-P 4), which would open empty —
        // is offered for no browser.
        expect(
            PaneLinkTarget.maximumBrowserAddressBytes == BrowserTab.maximumAddressBytes,
            "the terminal's bound on a browser link is the browser's own"
        )
        let tooLong = "\(url)#" + String(repeating: "x", count: BrowserTab.maximumAddressBytes)
        for other in ["data:text/html,%3Cscript%3Ealert(1)%3C/script%3E", "mailto:someone@example.invalid", tooLong] {
            let link = PointerLink(value: other, startLine: 0, startColumn: 0, endLine: 0, endColumn: other.count)
            let model = terminal.clipboard.contextMenuModel(link: link)
            let labels = Self.menuLabels(model)
            g_object_unref(UnsafeMutableRawPointer(model))
            expect(
                !labels.contains("New Browser Tab") && !labels.contains("New Browser Pane"),
                "a terminal's \(other.prefix(5))… link offers no browser (\(labels))"
            )
        }
        let link = PointerLink(value: url, startLine: 0, startColumn: 0, endLine: 0, endColumn: url.count)
        let model = terminal.clipboard.contextMenuModel(link: link)
        let labels = Self.menuLabels(model)
        g_object_unref(UnsafeMutableRawPointer(model))
        expect(
            labels.contains("New Browser Tab") && labels.contains("New Browser Pane"),
            "a URL's context menu in a terminal offers New Browser Tab and New Browser Pane"
        )
        let tabs = project.tabs.count
        g_action_group_activate_action(terminal.clipboard.menuActionGroup, "new-browser-tab", nil)
        try await until("the terminal link's browser tab") {
            project.tabs.count == tabs + 1 && project.focusedContent?.browser?.title == "Check Page Two"
        }
        let shownBrowser = project.focusedContent?.browser
        let opened = "\(shownBrowser?.urlString ?? "nothing") initial \(shownBrowser?.initialURL ?? "none") title \(shownBrowser?.title ?? "") uri \((shownBrowser?.surface as? BrowserSurface)?.currentURI ?? "none")"
        expect(shownBrowser?.urlString == url, "New Browser Tab opens the URL in a browser tab (\(opened))")
        if let tab = project.selectedTab { project.close(tab) }
        try await until("its tab to close") { project.tabs.count == tabs }
    }

    /// An alert shows over the pane and dismisses; a page looping alerts
    /// is stopped with one click.
    private func javaScriptDialogs(surface: BrowserSurface, browser: BrowserTab, base: String) async throws {
        surface.navigate(to: "\(base)/alert.html")
        try await until("the alert") { surface.dialogs.isShowing }
        expect(surface.dialogs.shownMessage == "Hello from the page", "a page's alert shows its message over the pane")
        expect(
            gtk_widget_get_sensitive(try unwrap(surface.webView, "the web view")) == 0 && isActionEnabled("new-session"),
            "the page waits under it, and the rest of the app does not"
        )
        try await shoot("browser-alert")
        try await click(surface.dialogs.okButton)
        try await until("the page to go on") { browser.title == "After Alert" && !surface.dialogs.isShowing }
        expect(true, "OK dismisses it and the page goes on")

        surface.navigate(to: "\(base)/loop.html")
        try await until("the first looped alert") { surface.dialogs.isShowing }
        try await click(surface.dialogs.stopButton)
        try await until("the loop to end") { browser.title == "Loop Done" && !surface.dialogs.isShowing }
        expect(true, "a page looping alert() is left with one click on Stop Dialogs from This Page")
    }

    /// A title with a bidirectional override, a pop-up without a click,
    /// and a redirect to another application's scheme.
    private func hostilePages(project: Project, surface: BrowserSurface, browser: BrowserTab, base: String) async throws {
        let tabs = project.tabs.count
        let asked = recorder.confirmedURLs.count
        surface.navigate(to: "\(base)/hostile.html")
        try await until("the hostile page") { browser.title.hasPrefix("Safe") }
        // The window's title follows on the model's next change; a moment.
        try? await until("the window's title") { [self] in window.title == browser.title }
        expect(
            browser.title == "Safe\u{FFFD}txt.exe" && window.title == browser.title,
            "a title's bidirectional override is shown, not obeyed, in the tab and the window (\(browser.title.debugDescription), window \(window.title.debugDescription))"
        )
        let server = server
        try await until("the page's scripts to run") { server.requests(for: "/after-hostile") > 0 }
        await settle(0.5)
        expect(project.tabs.count == tabs, "a pop-up the user did not click for opens nothing")
        expect(recorder.confirmedURLs.count == asked, "a script's jump to another application's scheme asks nothing and opens nothing")
    }

    /// A page the check wrote, loaded from disk; its link to another file
    /// on disk; and a local file's address restored, which waits for Return.
    private func localFile(project: Project, surface: BrowserSurface, browser: BrowserTab, base: String) async throws {
        let path = "\(root)/www/local.html"
        try FileManager.default.createDirectory(atPath: "\(root)/www", withIntermediateDirectories: true)
        let style = "<style>body{margin:0}#link{position:absolute;left:0;top:0;width:320px;height:120px;display:block}</style>"
        try Data("<!doctype html><title>Local Page</title>\(style)<a id=link href=local-two.html>two</a>".utf8)
            .write(to: URL(fileURLWithPath: path))
        try Data("<!doctype html><title>Local Two</title><p>also from disk</p>".utf8)
            .write(to: URL(fileURLWithPath: "\(root)/www/local-two.html"))
        surface.navigate(to: "file://\(path)")
        try await until("the local page") { browser.title == "Local Page" }
        expect(browser.urlString == "file://\(path)" && browser.shareURL == nil, "a file: page loads, and is not handed to another browser")
        try await until("the local page to finish loading") { !browser.isLoading }
        // codex-P 6: as on macOS, a local page has no Share — nor its Copy
        // Address — and no Open in Default Browser.
        expect(
            !surface.canCopyAddress && gtk_widget_get_sensitive(surface.shareButton) == 0
                && gtk_widget_get_sensitive(surface.openButton) == 0,
            "a file: page offers no Share, no Copy Address and no Open in Default Browser"
        )
        await settle(0.5)
        try await clickPage(surface, x: 60, y: 40)
        try await until("the local page's link", timeout: 8) { browser.title == "Local Two" }
        expect(true, "a local page's link to another local file is followed")

        // cursor-P 1-3: a step back through the pane's own history to a
        // local file, from a web page, asked for by no toolbar button —
        // here the page's own `history.back()`, as the touchpad's swipe
        // asks — goes there: it is a page this pane already had open.
        let localPages = "file://\(root)/www/"
        surface.navigate(to: "\(base)/history-back.html")
        try await until("back to the local page from the web page", timeout: 8) {
            browser.title == "Local Two" && browser.urlString == localPages + "local-two.html"
        }
        expect(true, "a back step from a web page to a local file of the pane's history is taken, whoever asked")
        // Two quick Backs from a web page: each a step of the history, so
        // neither is judged as the page's navigation to a local file.
        surface.navigate(to: "\(base)/two.html")
        try await until("a web page after the local ones") { browser.title == "Check Page Two" && !browser.isLoading }
        gtk_widget_activate(surface.backButton)
        gtk_widget_activate(surface.backButton)
        try await until("two quick steps back", timeout: 8) {
            browser.urlString.hasPrefix(localPages) && !browser.isLoading
        }
        expect(
            browser.title == "Local Two" || browser.title == "Local Page",
            "two quick Backs from a web page land on the local pages before it (\(browser.title))"
        )

        // cursor-P 5: a local file dropped on the page from a file manager
        // is the user's own, loaded as if typed — over a web page too.
        surface.navigate(to: "\(base)/two.html")
        try await until("a web page to drop on") { browser.title == "Check Page Two" && !browser.isLoading }
        try await dragFile(path, onto: surface)
        try await until("the dropped file", timeout: 8) { browser.title == "Local Page" }
        expect(browser.urlString == "file://\(path)", "a local file dropped on a web page loads, as typed")

        // The same in a new window: it loads there as in a new tab, rather
        // than waiting in the address field as a restored file would.
        let shell = try unwrap(shell, "the shell")
        activateLink(surface, "open-in-new-window", "file://\(path)")
        try await until("the local link's window") { shell.windows.count == 2 }
        let fileWindow = try unwrap(shell.windows.last, "the local link's window")
        let loaded = (try? await until("the local page in the new window", timeout: 8) {
            fileWindow.workspace.selectedBrowser?.title == "Local Page"
        }) != nil
        expect(
            loaded && fileWindow.workspace.selectedBrowser?.urlString == "file://\(path)",
            "a local page's link to a local file opened in a new window loads there"
                + " (\(fileWindow.workspace.selectedBrowser.map { "\($0.title), \($0.urlString)" } ?? "no browser"))"
        )
        shell.close(fileWindow)
        try await until("the local link's window to close") { shell.windows.count == 1 }
        try await placeAndFocusWindow()

        // A local file's address from the snapshot: shown, not loaded,
        // until the user presses Return in the field.
        let waiting = project.newBrowserTab(initialURL: "file://\(path)", source: .restored, initialFocus: .none)
        let waitingSurface = try unwrap(waiting.surface as? BrowserSurface, "the restored file's surface")
        await settle(1)
        let field = String(cString: gtk_editable_get_text(terminal_gtk_editable(waitingSurface.addressEntry)))
        expect(
            waitingSurface.currentURI == nil && waitingSurface.page == .blank && waiting.title == "New Tab" && field == "file://\(path)",
            "a local file restored from the snapshot is shown in the address field over the empty page, not loaded (\(field))"
        )
        try await shoot("browser-restored-file")
        waitingSurface.focusAddressBar()
        try await until("the field to take the keyboard") { [self] in isFocus(inside: waitingSurface.addressEntry) }
        input?.tap(Keysym.returnKey)
        try await until("the restored file on Return", timeout: 8) { waiting.title == "Local Page" }
        expect(true, "Return in its field loads it, as if typed")
        if let tab = project.tabs.first(where: { $0.focusedContent?.browser === waiting }) { project.close(tab) }
    }

    /// codex-P 3: a link to another application's scheme, clicked, is asked
    /// about with its real address; one longer than the browser reads whole
    /// — in the pane or in a new window — asks nothing and opens nothing,
    /// rather than hand on its start, a different link.
    private func cutLinksLeaveForNothing(surface: BrowserSurface, browser: BrowserTab, base: String) async throws {
        let asked = recorder.confirmedURLs.count
        surface.navigate(to: "\(base)/short-mailto.html")
        try await until("the mailto page") { browser.title == "Short Mailto" && !browser.isLoading }
        try await clickLink(surface, browser)
        try await until("the mailto link's question", timeout: 8) { [self] in recorder.confirmedURLs.count == asked + 1 }
        expect(
            recorder.confirmedURLs.last?.absoluteString == "mailto:someone@example.invalid",
            "a mailto link clicked is asked about, its real address shown"
        )
        for (page, title) in [("/long-mailto.html", "Long Mailto"), ("/long-mailto-window.html", "Long Mailto Window")] {
            surface.navigate(to: "\(base)\(page)")
            try await until("the \(title) page") { browser.title == title && !browser.isLoading }
            try await clickLink(surface, browser)
            await settle(1)
            expect(
                recorder.confirmedURLs.count == asked + 1,
                "a mailto link too long to read whole\(page.contains("window") ? ", for a new window," : "") asks nothing and opens nothing"
                    + " (\(recorder.confirmedURLs.last.map { "\($0.absoluteString.utf8.count) bytes asked" } ?? "none"))"
            )
        }
    }

    /// A real click on the page's link, which says it was clicked by
    /// retitling its page: clicked again, up to three times, until it does —
    /// a click that lands before the page takes the pointer reaches no link,
    /// and a check that nothing was asked must know the link was clicked.
    private func clickLink(_ surface: BrowserSurface, _ browser: BrowserTab) async throws {
        for _ in 1...3 {
            await settle(0.5)
            try await clickPage(surface, x: 60, y: 40)
            if (try? await until("the link's click", timeout: 3) { browser.title == "Clicked" }) != nil { return }
        }
        throw CheckFailure("the page's link took no click (title \(browser.title))")
    }

    /// Drags `path` as a file, as a file manager offers one, from a small
    /// window of the check's own onto the middle of `surface`'s page, with
    /// real pointer input.
    private func dragFile(_ path: String, onto surface: BrowserSurface) async throws {
        let input = try unwrap(input, "the injector")
        let view = try unwrap(surface.webView, "the web view")
        let sourceWidget = gtk_window_new()!
        let source = terminal_gtk_window(UnsafeMutableRawPointer(sourceWidget))!
        let label = gtk_label_new("local.html")!
        gtk_widget_set_size_request(label, 220, 90)
        gtk_window_set_child(source, label)
        let drag = gtk_drag_source_new()!
        gtk_drag_source_set_actions(drag, GDK_ACTION_COPY)
        GObjectSignal.onDragPrepare(UnsafeMutableRawPointer(drag)) { _, _ in
            let copy = strdup(path)
            defer { free(copy) }
            var paths: [UnsafePointer<CChar>?] = [UnsafePointer(copy), nil]
            return paths.withUnsafeMutableBufferPointer { terminal_file_list_provider_new($0.baseAddress) }
        }
        gtk_widget_add_controller(label, drag)
        gtk_window_present(source)
        defer { gtk_window_destroy(source) }
        try await until("the file's window") { gtk_widget_get_mapped(label) != 0 }
        let xid = try unwrap(xid(of: source), "the file's X window")
        input.moveWindow(xid, toX: 1540, y: 1080)
        try await until("the file's window in its corner") { [self] in
            rootCenter(of: label).map { $0.x > 1540 && $0.y > 1080 } == true
        }
        let start = try unwrap(rootCenter(of: label), "a point on the file")
        let end = try unwrap(rootCenter(of: view), "the middle of the page")
        input.move(toRootX: start.x, y: start.y)
        await settle(0.1)
        input.button(1, down: true)
        await settle(0.1)
        // Past GTK's drag threshold first, then across to the page.
        for step in 1...4 {
            input.move(toRootX: start.x - step * 6, y: start.y - step * 6)
            await settle(0.05)
        }
        for step in 1...12 {
            input.move(
                toRootX: start.x + (end.x - start.x) * step / 12, y: start.y + (end.y - start.y) * step / 12
            )
            await settle(0.05)
        }
        await settle(0.3)
        input.button(1, down: false)
        await settle(0.5)
    }

    /// The text on the nested display's clipboard, if any.
    private func browserClipboardText() -> String? {
        guard let display = gtk_widget_get_display(window.widget),
              let provider = gdk_clipboard_get_content(gdk_display_get_clipboard(display)) else { return nil }
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        defer { g_value_unset(&value) }
        guard gdk_content_provider_get_value(provider, &value, nil) != 0, let text = g_value_get_string(&value)
        else { return nil }
        return String(cString: text)
    }

    /// A page served over http, its link, its script, its frame and its
    /// new-window link to a local file: none reaches it.
    private func webPagesReachNoLocalFile(project: Project, surface: BrowserSurface, browser: BrowserTab, base: String) async throws {
        surface.navigate(to: "\(base)/file-link.html")
        try await until("the file-link page") { browser.title == "File Link Page" && !browser.isLoading }
        try await clickPage(surface, x: 60, y: 40)
        await settle(1)
        expect(
            browser.title == "File Link Page" && browser.urlString == "\(base)/file-link.html",
            "a web page's link to a local file, clicked, is not followed (\(browser.urlString))"
        )
        try await rightClickPage(surface, x: 60, y: 40)
        await settle(0.5)
        expect(linkMenus(of: surface).last == nil, "and its menu offers it in no new tab, pane or window")
        input?.tap(Keysym.escape)
        await settle(0.3)

        let tabs = project.tabs.count
        surface.navigate(to: "\(base)/file-window.html")
        try await until("the file-window page") { browser.title == "File Window Page" && !browser.isLoading }
        try await clickPage(surface, x: 60, y: 40)
        await settle(1)
        expect(project.tabs.count == tabs, "a web page's target=_blank link to a local file opens no tab")

        surface.navigate(to: "\(base)/file-script.html")
        try await until("the file-script page's scripts", timeout: 8) { browser.title == "Script Stayed" }
        expect(
            browser.urlString == "\(base)/file-script.html",
            "a web page's script cannot take the pane to a local file (\(browser.urlString))"
        )
    }

    /// WebRTC and media capture are not there for a page, and neither
    /// `window.print()` nor a colour input opens a window over the app's.
    private func pagesGetNoPeerConnectionNorWindows(surface: BrowserSurface, browser: BrowserTab, base: String) async throws {
        surface.navigate(to: "\(base)/features.html")
        try await until("the features page") { browser.title.hasPrefix("rtc:") }
        expect(
            browser.title == "rtc:undefined media:undefined",
            "a page has no RTCPeerConnection to learn the machine's addresses with, nor media capture (\(browser.title))"
        )
        let toplevels = g_list_model_get_n_items(gtk_window_get_toplevels())
        surface.navigate(to: "\(base)/print.html")
        try await until("the print page") { browser.title == "Printed" }
        await settle(1)
        expect(
            g_list_model_get_n_items(gtk_window_get_toplevels()) == toplevels,
            "window.print() opens no print dialog over the window"
        )
        surface.navigate(to: "\(base)/color.html")
        try await until("the colour page") { browser.title == "Colour Page" && !browser.isLoading }
        try await clickPage(surface, x: 60, y: 40)
        await settle(1)
        expect(
            g_list_model_get_n_items(gtk_window_get_toplevels()) == toplevels,
            "a colour input clicked opens no colour chooser window"
        )
    }

    /// A page beside the terminal the user types in raises a prompt: it
    /// waits, without the keyboard, and answering it leaves the keyboard in
    /// the terminal. A deferred focus report from a pane focus has already
    /// left is dropped. With the pane's own keyboard, the prompt takes it.
    private func dialogsTakeOnlyTheirOwnPanesKeyboard(project: Project, home: PaneTab, base: String) async throws {
        project.select(tabID: home.id)
        let session = try unwrap(home.sessions.first, "the first tab's terminal")
        let terminalPane = try unwrap(home.focusedPaneID, "the terminal's pane")
        let terminal = try unwrap(surface(session), "the terminal surface")
        let browser = try unwrap(
            project.newBrowserPane(beside: terminalPane, initialURL: "\(base)/late-prompt.html", source: .terminal, initialFocus: .none),
            "the browser beside the terminal"
        )
        let surface = try unwrap(browser.surface as? BrowserSurface, "its surface")
        home.focus(paneID: terminalPane)
        try await untilGTKFocus(on: home)
        try await until("the late prompt", timeout: 10) { surface.dialogs.isShowing }
        expect(
            surface.dialogs.isWaitingForKeyboard && gtk_widget_has_focus(terminal.pane.drawingArea) != 0,
            "a page's prompt beside the terminal being typed in waits, and the keyboard stays in the terminal"
        )
        try await shoot("browser-dialog-waiting")
        input?.type("zz")
        await settle(0.3)
        expect(
            String(cString: gtk_editable_get_text(terminal_gtk_editable(surface.dialogs.entry))).isEmpty,
            "what the user types does not reach the page's prompt"
        )
        // It reached the shell's line instead: cleared, for the steps after.
        input?.tap(UInt(Character("u").asciiValue!), holding: [Keysym.controlL])
        gtk_widget_activate(surface.dialogs.cancelButton)
        try await until("the prompt answered") { browser.title == "Answered:null" }
        await settle(0.3)
        expect(
            gtk_widget_has_focus(terminal.pane.drawingArea) != 0 && home.focusedPaneID == terminalPane,
            "answering it leaves the keyboard in the terminal"
        )

        // Focus that only passes through the browser on its way back to the
        // terminal: the browser's report is dropped, else it would select
        // the browser, move the keyboard there and make the terminal's own
        // report stale.
        // The layout selects a pane as focus enters it, there and then
        // (PaneSlot); watched from after both moves, what is left is the
        // surfaces' own reports, sent a turn later.
        let browserPane = try unwrap(home.paneID(forContent: browser.id), "the browser's pane")
        var focusedPanes: [UUID] = []
        home.focus(paneID: terminalPane)
        gtk_widget_grab_focus(terminal.pane.drawingArea)
        await settle(0.3)
        gtk_widget_grab_focus(surface.addressEntry)
        gtk_widget_grab_focus(terminal.pane.drawingArea)
        let watch = home.$focusedPaneID.dropFirst().sink { focusedPanes.append($0) }
        await settle(0.5)
        watch.cancel()
        expect(
            !focusedPanes.contains(browserPane) && home.focusedPaneID == terminalPane
                && gtk_widget_has_focus(terminal.pane.drawingArea) != 0,
            "focus that passed through the browser for an instant never selects it (\(focusedPanes.map { $0 == browserPane ? "browser" : "other" }))"
        )
        home.focus(paneID: terminalPane)
        try await untilGTKFocus(on: home)

        // The browser's own keyboard: its prompt takes it, Escape answers.
        _ = project.reveal(contentID: browser.id)
        surface.focus()
        try await until("the browser's keyboard") { [self] in isFocus(inside: surface.widget) }
        surface.navigate(to: "\(base)/late-prompt.html")
        try await until("the second prompt", timeout: 10) { surface.dialogs.isShowing }
        try await until("the prompt to take the keyboard") { [self] in isFocus(inside: surface.dialogs.entry) }
        expect(!surface.dialogs.isWaitingForKeyboard, "a prompt in the pane that has the keyboard takes it")
        input?.tap(Keysym.escape)
        try await until("the second prompt answered") { browser.title == "Answered:null" }
        expect(true, "Escape answers it")
        project.closeContent(.browser(browser))
        try await until("the browser pane to close") { home.allPanes.count == 1 }
    }

    private var server: CheckWebServer { browserServerInstance! }

    private func browserServer() throws -> CheckWebServer {
        if let browserServerInstance { return browserServerInstance }
        let server = try CheckWebServer(pages: Self.browserPages)
        browserServerInstance = server
        return server
    }

    private func activateLink(_ surface: BrowserSurface, _ action: String, _ url: String) {
        g_action_group_activate_action(
            terminal_g_action_group(UnsafeMutableRawPointer(surface.linkActions)), action, g_variant_new_string(url)
        )
    }

    /// The tab strip's title for `tab`, in the selected project.
    private func stripTitle(of tab: PaneTab) -> String? {
        guard let view = adw_tab_bar_get_view(terminal_gtk_adw_tab_bar(UnsafeMutableRawPointer(window.tabs.tabBar))),
              let project = workspace.selectedProject, let index = project.tabs.firstIndex(where: { $0 === tab }),
              index < Int(adw_tab_view_get_n_pages(view)), let page = adw_tab_view_get_nth_page(view, Int32(index))
        else { return nil }
        return adw_tab_page_get_title(page).map { String(cString: $0) }
    }

    /// A real click at (`x`, `y`) in the page.
    private func clickPage(_ surface: BrowserSurface, x: Double, y: Double) async throws {
        try await pressPage(surface, x: x, y: y, button: 1)
    }

    private func rightClickPage(_ surface: BrowserSurface, x: Double, y: Double) async throws {
        try await pressPage(surface, x: x, y: y, button: 3)
    }

    private func pressPage(_ surface: BrowserSurface, x: Double, y: Double, button: UInt32) async throws {
        let input = try unwrap(input, "the injector")
        let view = try unwrap(surface.webView, "the web view")
        let center = try unwrap(rootCenter(of: view), "the web view on screen")
        let left = center.x - Int(gtk_widget_get_width(view)) / 2
        let top = center.y - Int(gtk_widget_get_height(view)) / 2
        input.move(toRootX: left + Int(x), y: top + Int(y))
        await settle(0.1)
        input.button(button, down: true)
        input.button(button, down: false)
        await settle(0.3)
    }

    /// Every action name in a menu, submenus included.
    static func menuActions(_ items: [MenuItem]) -> Set<String> {
        var names: Set<String> = []
        for item in items {
            switch item {
            case .action(_, let action, _): names.insert(action)
            case .section(let inner, _), .submenu(_, let inner): names.formUnion(menuActions(inner))
            }
        }
        return names
    }

    /// Every item's label in a `GMenuModel`, sections included.
    static func menuLabels(_ model: UnsafeMutablePointer<GMenuModel>) -> [String] {
        var labels: [String] = []
        for index in 0..<g_menu_model_get_n_items(model) {
            if let section = g_menu_model_get_item_link(model, index, G_MENU_LINK_SECTION) {
                labels += menuLabels(section)
                g_object_unref(UnsafeMutableRawPointer(section))
            }
            if let label = g_menu_model_get_item_attribute_value(model, index, "label", nil) {
                labels.append(String(cString: g_variant_get_string(label, nil)))
                g_variant_unref(label)
            }
        }
        return labels
    }

    /// The check's pages. The first's link fills its top-left corner, where
    /// the steps click.
    static let browserPages: [String: (type: String, body: Data)] = {
        let style = "<style>body{margin:0;font:16px sans-serif}#link{position:absolute;left:0;top:0;width:320px;"
            + "height:120px;display:block;background:#cde}</style>"
        let icon = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAALklEQVR4nGO8o6Hxn4ECwESJ5sFhAAu6gPL163g13NXUpK4LRg0YDAYwjuYFBgAKjAd3uCm+lAAAAABJRU5ErkJggg==")!
        func html(_ text: String) -> (type: String, body: Data) { ("text/html; charset=utf-8", Data(text.utf8)) }
        return [
            "/one.html": html(
                "<!doctype html><html><head><meta charset=utf-8><title>Check Page One</title>"
                    + "<link rel=icon href=/icon.png>\(style)</head><body><a id=link href=/two.html>Page two</a>"
                    + "<p style=margin-top:140px>One</p></body></html>"
            ),
            "/two.html": html("<!doctype html><title>Check Page Two</title><p>Two</p>"),
            "/alert.html": html(
                "<!doctype html><title>Alert Page</title><script>alert(\"Hello from the page\");"
                    + "document.title = \"After Alert\";</script>"
            ),
            "/loop.html": html(
                "<!doctype html><title>Loop Page</title><script>for (let i = 0; i < 300; i++) { alert(\"Again \" + i); }"
                    + "document.title = \"Loop Done\";</script>"
            ),
            "/hostile.html": html(
                "<!doctype html><title>Safe&#x202E;txt.exe</title><script>window.open(\"/two.html\");"
                    + "location.href = \"mailto:someone@example.invalid\";"
                    + "setTimeout(() => fetch(\"/after-hostile\"), 300);</script>"
            ),
            "/after-hostile": ("text/plain", Data("ok".utf8)),
            "/file-link.html": html(
                "<!doctype html><title>File Link Page</title>\(style)<a id=link href=\"file:///etc/hostname\">a file</a>"
            ),
            "/file-window.html": html(
                "<!doctype html><title>File Window Page</title>\(style)"
                    + "<a id=link target=_blank href=\"file:///etc/hostname\">a file elsewhere</a>"
            ),
            "/file-script.html": html(
                "<!doctype html><title>File Script</title><iframe src=\"file:///etc/hostname\"></iframe><script>"
                    + "setTimeout(() => { location.href = \"file:///etc/hostname\"; }, 100);"
                    + "setTimeout(() => { document.title = \"Script Stayed\"; }, 1200);</script>"
            ),
            "/features.html": html(
                "<!doctype html><title>Features</title><script>document.title = \"rtc:\" + typeof RTCPeerConnection"
                    + " + \" media:\" + typeof navigator.mediaDevices;</script>"
            ),
            "/print.html": html(
                "<!doctype html><title>Print Page</title><script>window.print(); window.print();"
                    + "document.title = \"Printed\";</script>"
            ),
            "/color.html": html(
                "<!doctype html><title>Colour Page</title><style>body{margin:0}input{position:absolute;left:0;top:0;"
                    + "width:320px;height:120px}</style><input type=color>"
            ),
            "/late-prompt.html": html(
                "<!doctype html><title>Late Prompt</title><script>setTimeout(() => {"
                    + "const answer = prompt(\"Type here\", \"\"); document.title = \"Answered:\" + answer; }, 1500);</script>"
            ),
            "/short-mailto.html": html(
                "<!doctype html><title>Short Mailto</title>\(style)"
                    + "<a id=link onclick=\"document.title='Clicked'\" href=\"mailto:someone@example.invalid\">mail</a>"
            ),
            "/long-mailto.html": html(
                "<!doctype html><title>Long Mailto</title>\(style)"
                    + "<a id=link onclick=\"document.title='Clicked'\" href=\"\(ShellCheck.longMailto)\">mail</a>"
            ),
            "/long-mailto-window.html": html(
                "<!doctype html><title>Long Mailto Window</title>\(style)"
                    + "<a id=link onclick=\"document.title='Clicked'\" target=_blank href=\"\(ShellCheck.longMailto)\">mail</a>"
            ),
            "/history-back.html": html(
                "<!doctype html><title>History Back</title><script>setTimeout(() => history.back(), 300);</script>"
            ),
            "/icon.png": ("image/png", icon),
        ]
    }()

    /// A `mailto:` link past `BrowserTab.maximumAddressBytes`.
    static let longMailto = "mailto:someone@example.invalid?body=" + String(repeating: "x", count: BrowserTab.maximumAddressBytes)
}

private extension PaneContent {
    var browser: BrowserTab? {
        if case .browser(let browser) = self { return browser }
        return nil
    }

    var isBrowser: Bool { browser != nil }
}

/// What one browser surface's last context menu offered: the link and the
/// items it added, or nil — before any menu, or after one on no link.
final class LinkMenuRecord {
    var last: (link: String, items: [String])?
}

/// The check's loopback web server, and the address its browser tab was
/// saved at, across the relaunch.
@MainActor private var browserServerInstance: CheckWebServer?
@MainActor private var browserRestoreAddress: String?

/// A web server for the check's own pages: 127.0.0.1 only, on a port the
/// system picks, one connection a request, closed after the answer. Every
/// request is counted by path, so a step can tell a reload happened.
///
/// Threading: accepts on a thread of its own and answers each connection on
/// a global queue; `requests(for:)` is safe from any thread.
nonisolated final class CheckWebServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let pages: [String: (type: String, body: Data)]
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    init(pages: [String: (type: String, body: Data)]) throws {
        self.pages = pages
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        self.listener = listener
        guard listener >= 0 else { throw CheckFailure("the web server's socket: \(errno)") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listener, 16) == 0 else { throw CheckFailure("the web server's bind: \(errno)") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    func requests(for path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[path, default: 0]
    }

    /// Ends the accept loop: the listening socket goes.
    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func acceptLoop() {
        while true {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            DispatchQueue.global().async { [self] in answer(connection) }
        }
    }

    private func answer(_ connection: Int32) {
        defer { close(connection) }
        // A connection WebKit opens ahead of a request may never send one.
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while request.count < 65536, !request.contains(Data("\r\n\r\n".utf8)) {
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            request.append(contentsOf: buffer[0..<count])
        }
        guard let line = String(decoding: request, as: UTF8.self).split(separator: "\r\n").first else { return }
        let parts = line.split(separator: " ")
        let path = parts.count > 1 ? String(parts[1]) : "/"
        lock.lock()
        counts[path, default: 0] += 1
        lock.unlock()
        let page = pages[path]
        let body = page?.body ?? Data("not found".utf8)
        let head = "HTTP/1.1 \(page == nil ? "404 Not Found" : "200 OK")\r\n"
            + "Content-Type: \(page?.type ?? "text/plain")\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        let response = Data(head.utf8) + body
        response.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = send(connection, bytes.baseAddress! + sent, bytes.count - sent, Int32(MSG_NOSIGNAL))
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}
