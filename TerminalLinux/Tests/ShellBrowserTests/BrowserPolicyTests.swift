//
//  BrowserPolicyTests.swift
//  TerminalLinux
//

import CGtk
import Foundation
import Testing
@testable import ShellBrowser
import WorkspaceModel

/// Every decision the browser pane makes about a page, without WebKit.
struct BrowserPolicyTests {
    // MARK: - The address field, as macOS's `destination(for:)`

    @Test func explicitURLsLoadAsWritten() {
        #expect(BrowserPolicy.destination(for: "https://example.com/a?b=c")?.absoluteString == "https://example.com/a?b=c")
        #expect(BrowserPolicy.destination(for: "  http://example.com  ")?.absoluteString == "http://example.com")
        #expect(BrowserPolicy.destination(for: "file:///tmp/page.html")?.absoluteString == "file:///tmp/page.html")
        #expect(BrowserPolicy.destination(for: "about:blank")?.absoluteString == "about:blank")
        #expect(BrowserPolicy.destination(for: "data:text/html,hi")?.absoluteString == "data:text/html,hi")
        #expect(BrowserPolicy.destination(for: "HTTPS://Example.com")?.absoluteString == "HTTPS://Example.com")
        // Spaces in an explicit URL are encoded rather than searched for.
        #expect(BrowserPolicy.destination(for: "https://example.com/a b")?.absoluteString == "https://example.com/a%20b")
    }

    @Test func hostsGainASchemeAsOnMacOS() {
        let cases: [(String, String)] = [
            ("example.com", "https://example.com"),
            ("example.com/docs", "https://example.com/docs"),
            ("localhost", "http://localhost"),
            ("localhost:3000", "http://localhost:3000"),
            ("LOCALHOST:8080/x", "http://LOCALHOST:8080/x"),
            ("printer.local", "http://printer.local"),
            ("127.0.0.1:8000", "http://127.0.0.1:8000"),
            ("192.168.1.10", "http://192.168.1.10"),
            ("[::1]:8080", "http://[::1]:8080"),
            ("example.com:8443", "http://example.com:8443"),
            ("devbox:3000", "http://devbox:3000"),
            ("999.1.1.1", "https://999.1.1.1"),
        ]
        for (typed, loaded) in cases {
            #expect(BrowserPolicy.destination(for: typed)?.absoluteString == loaded, "\(typed)")
        }
    }

    @Test func everythingElseIsAGoogleSearch() throws {
        for typed in ["swift concurrency", "devbox", "/home/me/page.html", "a.b c", "mailto:someone"] {
            let url = try #require(BrowserPolicy.destination(for: typed), "\(typed)")
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(components.scheme == "https" && components.host == "www.google.com" && components.path == "/search", "\(typed)")
            #expect(components.queryItems == [URLQueryItem(name: "q", value: typed)], "\(typed)")
        }
        #expect(BrowserPolicy.destination(for: "   ") == nil)
        let ampersand = try #require(BrowserPolicy.destination(for: "rock & roll"))
        #expect(ampersand.absoluteString == "https://www.google.com/search?q=rock%20%26%20roll")
    }

    @Test func theFieldShowsTheRealAddressWithItsTricksVisible() {
        #expect(BrowserPolicy.displayAddress("https://example.com/") == "https://example.com/")
        #expect(BrowserPolicy.displayAddress("https://bank.example/\u{202E}moc.live") == "https://bank.example/\u{FFFD}moc.live")
        #expect(BrowserPolicy.displayAddress("https://a.example/\u{0A}x") == "https://a.example/\u{240A}x")
        #expect(BrowserPolicy.displayAddress("about:blank") == "")
        #expect(BrowserPolicy.displayAddress(nil) == "")
    }

    @Test func theFieldsSymbolSaysWhatKindOfPage() {
        #expect(BrowserPolicy.addressIconName(for: "https://example.com") == "channel-secure-symbolic")
        #expect(BrowserPolicy.addressIconName(for: "http://example.com") == "web-browser-symbolic")
        #expect(BrowserPolicy.addressIconName(for: "file:///tmp/a.html") == "text-x-generic-symbolic")
        #expect(BrowserPolicy.addressIconName(for: nil) == "system-search-symbolic")
        #expect(BrowserPolicy.addressIconName(for: "about:blank") == "system-search-symbolic")
    }

    // MARK: - What a page may do

    @Test func webSchemesLoadAndOthersLeaveOnlyFromAClick() {
        for uri in ["https://a.example", "http://a.example", "about:blank", "data:,x", "blob:https://a/1"] {
            #expect(BrowserPolicy.navigation(to: PageAddress(uri), from: "https://a.example/", userClickedLink: false) == .allow, "\(uri)")
        }
        let mail = URL(string: "mailto:someone@example.invalid")!
        #expect(BrowserPolicy.navigation(to: PageAddress(mail.absoluteString), from: nil, userClickedLink: true) == .askToOpenOutside(mail))
        #expect(BrowserPolicy.navigation(to: PageAddress(mail.absoluteString), from: nil, userClickedLink: false) == .refuse)
        #expect(BrowserPolicy.navigation(to: PageAddress("vscode://open?x"), from: nil, userClickedLink: false) == .refuse)
        #expect(BrowserPolicy.navigation(to: PageAddress("javascript:alert(1)"), from: nil, userClickedLink: true) == .refuse)
    }

    /// cursor-P 2: `<a href="file:///etc/passwd">` on a hostile site, clicked.
    @Test func aWebPageCannotTakeThePaneToALocalFile() {
        for page in ["https://evil.example/", "http://127.0.0.1:9/", nil] {
            #expect(
                BrowserPolicy.navigation(to: PageAddress("file:///etc/passwd"), from: page, userClickedLink: true) == .refuse,
                "\(page ?? "none")"
            )
            #expect(BrowserPolicy.navigation(to: PageAddress("file:///etc/passwd"), from: page, userClickedLink: false) == .refuse)
        }
        let local = "file:///home/me/docs/index.html"
        #expect(BrowserPolicy.navigation(to: PageAddress("file:///home/me/docs/b.html"), from: local, userClickedLink: true) == .allow)
        #expect(
            BrowserPolicy.navigation(to: PageAddress("file:///etc/passwd"), from: local, userClickedLink: false, isRedirect: true)
                == .refuse,
            "a redirect is the server's, whatever page is shown"
        )
    }

    @Test func aPageOpensATabOnlyForTheUsersOwnClick() {
        let page = "https://a.example/"
        func newWindow(_ uri: String, from page: String = page, gesture: Bool = true) -> BrowserPolicy.NewWindowDecision {
            BrowserPolicy.newWindow(to: PageAddress(uri), from: page, userGesture: gesture)
        }
        #expect(newWindow("https://a.example/x") == .openTab("https://a.example/x"))
        #expect(newWindow("https://a.example/x", gesture: false) == .refuse)
        #expect(newWindow("about:blank") == .refuse)
        #expect(newWindow("data:text/html,x") == .refuse)
        #expect(newWindow("blob:https://a.example/1") == .refuse)
        #expect(newWindow("file:///etc/passwd") == .refuse)
        #expect(newWindow("file:///tmp/b.html", from: "file:///tmp/a.html") == .openTab("file:///tmp/b.html"))
        let mail = URL(string: "mailto:a@example.invalid")!
        #expect(newWindow(mail.absoluteString) == .askToOpenOutside(mail))
        #expect(newWindow(mail.absoluteString, gesture: false) == .refuse)
    }

    @Test func theLinkMenuOffersWebLinksAndALocalPagesFiles() {
        let page = "https://a.example/"
        func openable(_ uri: String, from page: String = page) -> String? {
            BrowserPolicy.openableLink(PageAddress(uri), from: page)
        }
        #expect(openable("https://a.example/x") == "https://a.example/x")
        #expect(openable("file:///tmp/x") == nil, "a web page's file link is not offered")
        #expect(openable("file:///tmp/x", from: "file:///tmp/index.html") == "file:///tmp/x")
        #expect(openable("data:text/html,x", from: "file:///tmp/index.html") == nil)
        #expect(openable("javascript:alert(1)") == nil)
        #expect(openable("mailto:a@example.invalid") == nil)
        #expect(BrowserPolicy.openableLink(nil, from: page) == nil)
        let huge = "https://a.example/#" + String(repeating: "x", count: BrowserTab.maximumAddressBytes)
        #expect(openable(huge) == nil, "nor one too long for the model to hold")
    }

    /// codex-P 3: a link read only in part — a `mailto:` or another
    /// application's scheme past the bound — is refused, never handed on as
    /// its start, which is another link.
    @Test func aCutLinkNeverLeavesForAnotherApplication() {
        let long = "mailto:a@example.invalid?body=" + String(repeating: "x", count: BrowserTab.maximumAddressBytes)
        let bytes = Array(long.utf8CString)
        let read = bytes.withUnsafeBufferPointer { PageAddress(reading: $0.baseAddress) }
        #expect(read?.isWhole == false && read.map { $0.text.utf8.count <= BrowserTab.maximumAddressBytes } == true)
        #expect(read.map { long.hasPrefix($0.text) } == true, "the start, cut")
        if let read {
            #expect(BrowserPolicy.navigation(to: read, from: "https://a.example/", userClickedLink: true) == .refuse)
            #expect(BrowserPolicy.newWindow(to: read, from: "https://a.example/", userGesture: true) == .refuse)
            #expect(BrowserPolicy.openableLink(read, from: "https://a.example/") == nil)
            // A cut web address is still judged by its scheme: WebKit loads
            // the request it holds, not this text.
            let web = PageAddress("https://a.example/#" + String(repeating: "x", count: BrowserTab.maximumAddressBytes))
            #expect(!web.isWhole && BrowserPolicy.navigation(to: web, from: nil, userClickedLink: true) == .allow)
        }
        let exact = "mailto:" + String(repeating: "x", count: BrowserTab.maximumAddressBytes - 7)
        #expect(PageAddress(exact).isWhole && PageAddress(exact).wholeURL != nil, "an address at the bound is whole")
        #expect(PageAddress(reading: nil) == nil)
    }

    /// cursor-P 1, 2, 3: a step back or forward goes to any page of the
    /// pane's own history — a local file from a web page included — and to
    /// nothing else.
    @Test func aHistoryStepGoesToAPageOfThePanesOwnHistory() {
        let entries = ["file:///home/me/docs/index.html", "http://127.0.0.1:8000/two.html", "https://a.example/docs/"]
        #expect(BrowserPolicy.historyNavigation(to: PageAddress("file:///home/me/docs/index.html"), entries: entries))
        #expect(BrowserPolicy.historyNavigation(to: PageAddress("file://localhost/home/me/docs/index.html#top"), entries: entries))
        #expect(BrowserPolicy.historyNavigation(to: PageAddress("https://A.example/docs/"), entries: entries))
        #expect(!BrowserPolicy.historyNavigation(to: PageAddress("file:///etc/passwd"), entries: entries), "not in the history")
        #expect(!BrowserPolicy.historyNavigation(to: PageAddress("file:///home/me/docs/index.html"), entries: []))
        let long = "file:///home/me/" + String(repeating: "x", count: BrowserTab.maximumAddressBytes)
        #expect(!BrowserPolicy.historyNavigation(to: PageAddress(long), entries: [long]), "nor one read only in part")
    }

    /// cursor-P 5: a file dropped on the page is the user's, as if typed.
    @Test func aDroppedFileLoadsAsTyped() {
        #expect(BrowserPolicy.droppedAddress([PageAddress("file:///home/me/readme.html")]) == "file:///home/me/readme.html")
        #expect(
            BrowserPolicy.droppedAddress([PageAddress("https://a.example/"), PageAddress("file:///b")]) == "https://a.example/",
            "the first"
        )
        #expect(BrowserPolicy.droppedAddress([PageAddress("sftp://host/file")]) == nil, "nothing the field would not load")
        #expect(BrowserPolicy.droppedAddress([PageAddress("javascript:alert(1)")]) == nil)
        #expect(BrowserPolicy.droppedAddress([]) == nil)
        let long = "file:///home/me/" + String(repeating: "x", count: BrowserTab.maximumAddressBytes)
        #expect(BrowserPolicy.droppedAddress([PageAddress(long)]) == nil, "nor one read only in part")
    }

    /// codex-P 1, cursor-P 4: a failed load's message is read bounded, and
    /// the error page shows a line of it.
    @Test func aFailuresMessageIsReadAndShownBounded() {
        let marks = "e" + String(repeating: "\u{0301}", count: 1_000_000)
        let bytes = Array(marks.utf8CString)
        let read = bytes.withUnsafeBufferPointer { BrowserLoadFailure.message($0.baseAddress) }
        #expect(read.utf8.count <= BrowserLoadFailure.maximumMessageBytes)
        #expect(BrowserLoadFailure.message(nil) == "")
        let shown = BrowserLoadFailure.shown(marks)
        #expect(shown.unicodeScalars.count <= BrowserLoadFailure.maximumShownMessageLength && shown.hasSuffix("…"))
        #expect(BrowserLoadFailure.shown("Could not\nconnect \u{202E}x") == "Could not\u{240A}connect \u{FFFD}x")
    }

    @Test func nothingIsEverDownloaded() {
        #expect(BrowserPolicy.response(canShow: true, isMainResource: true) == .show)
        #expect(BrowserPolicy.response(canShow: false, isMainResource: true) == .refuse(tellUser: true))
        #expect(BrowserPolicy.response(canShow: false, isMainResource: false) == .refuse(tellUser: false))
    }

    @Test func anEnvironmentWithoutTheSandboxShowsNoPages() {
        #expect(!BrowserPolicy.sandboxIsDisabled(in: [:]))
        #expect(!BrowserPolicy.sandboxIsDisabled(in: ["WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": "0"]))
        #expect(BrowserPolicy.sandboxIsDisabled(in: ["WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": "1"]))
        #expect(BrowserPolicy.sandboxIsDisabled(in: ["WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": ""]))
    }

    @Test func aPictureIsNoIcon() {
        #expect(BrowserPolicy.acceptsFavicon(width: 16, height: 16))
        #expect(BrowserPolicy.acceptsFavicon(width: 256, height: 256))
        #expect(!BrowserPolicy.acceptsFavicon(width: 4096, height: 16))
        #expect(!BrowserPolicy.acceptsFavicon(width: 8192, height: 8192))
        #expect(!BrowserPolicy.acceptsFavicon(width: 0, height: 16))
        #expect(256 * 256 * 4 <= BrowserPolicy.maximumFaviconBytes, "what is taken stays within macOS's byte cap")
    }

    @Test func anIconIsKeptAsASixtyFourPixelThumbnail() {
        #expect(BrowserPolicy.faviconThumbnailSize(width: 16, height: 16) == (16, 16))
        #expect(BrowserPolicy.faviconThumbnailSize(width: 64, height: 64) == (64, 64))
        #expect(BrowserPolicy.faviconThumbnailSize(width: 256, height: 256) == (64, 64))
        #expect(BrowserPolicy.faviconThumbnailSize(width: 256, height: 128) == (64, 32))
        #expect(BrowserPolicy.faviconThumbnailSize(width: 100, height: 200) == (32, 64))
        #expect(BrowserPolicy.faviconThumbnailSize(width: 256, height: 1) == (64, 1))
    }

    /// A 256-pixel icon from a page: WebKit's texture is copied once and
    /// kept as a 64-pixel one; a larger one is not copied at all.
    @Test func theKeptIconIsTheAppsOwnSmallTexture() throws {
        func texture(_ width: Int32, _ height: Int32) -> OpaquePointer {
            let pixels = [UInt8](repeating: 0xFF, count: Int(width * height) * 4)
            let bytes = pixels.withUnsafeBufferPointer { g_bytes_new($0.baseAddress, gsize($0.count)) }
            defer { g_bytes_unref(bytes) }
            return gdk_memory_texture_new(width, height, BrowserFavicon.downloadFormat, bytes, gsize(width) * 4)!
        }
        let large = texture(256, 256)
        defer { g_object_unref(UnsafeMutableRawPointer(large)) }
        let thumbnail = try #require(BrowserFavicon.thumbnail(of: large))
        #expect(thumbnail.texture != large)
        #expect(gdk_texture_get_width(thumbnail.texture) == 64 && gdk_texture_get_height(thumbnail.texture) == 64)
        var corner = [UInt8](repeating: 0, count: 64 * 64 * 4)
        corner.withUnsafeMutableBufferPointer { gdk_texture_download(thumbnail.texture, $0.baseAddress, 64 * 4) }
        #expect(corner.allSatisfy { $0 == 0xFF }, "an opaque white icon stays opaque white")

        let small = texture(16, 16)
        defer { g_object_unref(UnsafeMutableRawPointer(small)) }
        #expect(BrowserFavicon.thumbnail(of: small)?.texture == small, "an icon-sized one is WebKit's own")

        let picture = texture(1024, 1024)
        defer { g_object_unref(UnsafeMutableRawPointer(picture)) }
        #expect(BrowserFavicon.thumbnail(of: picture) == nil)
        #expect(BrowserFavicon.thumbnail(of: nil) == nil)
    }

    @Test func scalingAveragesEachBox() {
        // Two by one, black and white, to one pixel: grey.
        let scaled = BrowserFavicon.scale([0, 0, 0, 255, 255, 255, 255, 255], width: 2, height: 1, to: (1, 1))
        #expect(scaled == [127, 127, 127, 255])
    }

    // MARK: - JavaScript dialogs

    @Test func stoppedDialogsStayStoppedForTheSiteOnly() {
        var gate = ScriptDialogGate()
        #expect(gate.shows(from: "https://spam.example/a"))
        gate.suppress(from: "https://spam.example/a")
        #expect(!gate.shows(from: "https://spam.example/b"), "another page of the same site")
        #expect(!gate.shows(from: "https://SPAM.example/a?reload"))
        #expect(gate.shows(from: "https://other.example/"))
        #expect(gate.shows(from: "http://spam.example/"), "another scheme is another origin")
        gate.pageChanged(to: "https://spam.example/c")
        #expect(!gate.shows(from: "https://spam.example/c"), "a reload or a page of the site keeps them stopped")
        gate.pageChanged(to: "https://other.example/")
        #expect(gate.shows(from: "https://spam.example/a"), "leaving for another site lets the first ask again")
        #expect(ScriptDialogGate.origin(of: "http://localhost:3000/x") == "http://localhost:3000")
        #expect(ScriptDialogGate.origin(of: nil) == nil)
    }

    /// codex-P 11: a page drops its explicit default port after Stop.
    @Test func aDefaultPortIsTheSameOrigin() {
        var gate = ScriptDialogGate()
        gate.suppress(from: "https://spam.example:443/a")
        #expect(!gate.shows(from: "https://spam.example/b"))
        gate.pageChanged(to: "https://SPAM.example/c")
        #expect(!gate.shows(from: "https://spam.example:443/"), "still the same site")
        #expect(gate.shows(from: "https://spam.example:8443/"), "another port is another origin")
        #expect(ScriptDialogGate.origin(of: "HTTP://A.example:80/") == "http://a.example")
        #expect(ScriptDialogGate.origin(of: "http://a.example:443/") == "http://a.example:443")
    }

    @Test func theFieldShowsAPagesAddressCut() {
        let long = "https://a.example/#" + String(repeating: "\u{0301}", count: 1_000_000)
        let shown = BrowserPolicy.displayAddress(long)
        #expect(shown.utf8.count <= BrowserPolicy.maximumShownAddressBytes * 3 + 3 && shown.hasSuffix("…"))
    }

    @Test func aDialogsMessageIsShownAsTextAndBounded() {
        #expect(ScriptDialogCard.shown("two\nlines") == "two\nlines")
        #expect(ScriptDialogCard.shown("pay \u{202E}0001$") == "pay \u{FFFD}0001$")
        #expect(ScriptDialogCard.shown("tab\there") == "tab\u{2409}here")
        // A page's sentence keeps its emoji whole, its stray joiners shown.
        #expect(ScriptDialogCard.shown("Saved \u{2714}\u{FE0F}\n\u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}")
            == "Saved \u{2714}\u{FE0F}\n\u{1F9D1}\u{1F3FD}\u{200D}\u{1F4BB}")
        #expect(ScriptDialogCard.shown("pay\u{200D}0001$") == "pay\u{FFFD}0001$")
        let long = String(repeating: "a", count: ScriptDialogCard.maximumMessageLength + 50)
        #expect(ScriptDialogCard.shown(long).count == ScriptDialogCard.maximumMessageLength + 1)
    }
}
