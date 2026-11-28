//
//  BrowserPolicy.swift
//  TerminalLinux
//
//  `destination(for:)` and its helpers, `displayAddress`, the navigation
//  policy and the link menu's schemes are terminal/BrowserView.swift's
//  (`BrowserTab`, `BrowserWebView`) at c8401e4.
//

import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

/// Every decision the browser pane makes about what a page may do, with no
/// WebKit in it, so each can be tested alone. `BrowserSurface` asks these and
/// does what they say.
///
/// A web page is the most hostile input the app shows: it chooses its title,
/// its address bar text by redirecting, the links a user clicks, the
/// dialogs it opens, the windows it asks for and the files it serves. The
/// rules are macOS's where macOS has one, and stricter where macOS leaves a
/// default that WebKitGTK would answer differently (see each).
enum BrowserPolicy {
    // MARK: - The address field

    /// The search macOS's combined address field falls back to.
    static let searchURL = "https://www.google.com/search"

    /// What typing `input` into the address field loads, as on macOS: an
    /// explicit URL as written; something that looks like a host — has a
    /// dot, is `localhost`, an IPv6 literal, or names a port — over https,
    /// or plain http for `localhost`, `.local`, an IPv4 address, `[::…]` or
    /// an explicit port; anything else, a web search. Nil for nothing typed.
    static func destination(for address: String) -> URL? {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        let lowercased = input.lowercased()
        let explicitPrefixes = ["http://", "https://", "file://", "about:", "data:"]
        if explicitPrefixes.contains(where: lowercased.hasPrefix) {
            return urlAllowingSpaces(input)
        }

        if !input.contains(where: \.isWhitespace), looksLikeHost(input) {
            let host = host(in: input).lowercased()
            let useHTTP = host == "localhost"
                || host.hasSuffix(".local")
                || isIPv4(host)
                || host.hasPrefix("[::")
                || hasExplicitPort(input)
            return urlAllowingSpaces("\(useHTTP ? "http" : "https")://\(input)")
        }

        var components = URLComponents(string: searchURL)
        components?.queryItems = [URLQueryItem(name: "q", value: input)]
        return components?.url
    }

    private static func looksLikeHost(_ input: String) -> Bool {
        let host = host(in: input)
        if host.caseInsensitiveCompare("localhost") == .orderedSame { return true }
        if host.hasPrefix("[") && host.contains("]") { return true }
        if host.contains(".") { return true }
        return hasExplicitPort(input)
    }

    private static func host(in input: String) -> String {
        let authority = input.split(separator: "/", maxSplits: 1).first.map(String.init) ?? input
        if authority.hasPrefix("["), let bracket = authority.firstIndex(of: "]") {
            return String(authority[...bracket])
        }
        return authority.split(separator: ":", maxSplits: 1).first.map(String.init) ?? authority
    }

    private static func isIPv4(_ host: String) -> Bool {
        let components = host.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 4
            && components.allSatisfy {
                guard let octet = Int($0) else { return false }
                return (0...255).contains(octet)
            }
    }

    private static func hasExplicitPort(_ input: String) -> Bool {
        let authority = input.split(separator: "/", maxSplits: 1).first.map(String.init) ?? input
        if authority.hasPrefix("["), let bracket = authority.firstIndex(of: "]") {
            let remainder = authority[authority.index(after: bracket)...]
            return remainder.first == ":" && Int(remainder.dropFirst()) != nil
        }
        guard let colon = authority.lastIndex(of: ":") else { return false }
        return Int(authority[authority.index(after: colon)...]) != nil
    }

    private static func urlAllowingSpaces(_ string: String) -> URL? {
        if let url = URL(string: string) { return url }
        return string.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
    }

    /// The page's address as the field shows it: the real URL, character
    /// for character, with any control or bidirectional formatting
    /// character made visible (`UntrustedText`), so a page cannot make its
    /// address read as another site's. Empty for no page and `about:blank`.
    /// Cut, with an ellipsis, past `maximumShownAddressBytes`: a page sets
    /// its own address, and an entry is no place for megabytes of it.
    static func displayAddress(_ uri: String?) -> String {
        guard let uri, !uri.isEmpty, uri != "about:blank" else { return "" }
        let shown = UntrustedText.prefix(uri, maxBytes: maximumShownAddressBytes)
        return UntrustedText.singleLine(shown) + (shown.utf8.count < uri.utf8.count ? "…" : "")
    }

    /// The most of an address the field shows, in UTF-8 bytes.
    static let maximumShownAddressBytes = 4 * 1_024

    /// The field's leading symbol: macOS's lock for https, globe for http, a
    /// document for anything else, a magnifier with no page.
    static func addressIconName(for uri: String?) -> String {
        guard let uri, !displayAddress(uri).isEmpty else { return "system-search-symbolic" }
        switch URL(string: uri)?.scheme?.lowercased() {
        case "https": return "channel-secure-symbolic"
        case "http": return "web-browser-symbolic"
        default: return "text-x-generic-symbolic"
        }
    }

    // MARK: - Navigation

    enum NavigationDecision: Equatable {
        case allow
        case refuse
        /// Leave the web view for another application — only after the
        /// terminal's own prompt has shown the user where it really leads.
        case askToOpenOutside(URL)
    }

    /// Whether the page at `page` may take its pane to `address` — a link,
    /// a script, a form, a redirect, a frame: `BrowserLoadPolicy`'s "page,
    /// this pane" row. A navigation the pane itself started is not asked
    /// here (`BrowserSurface.load`), nor a step back or forward through the
    /// pane's own history (`historyNavigation`). Another application's
    /// scheme leaves the web view only from a link the user clicked: a page
    /// could otherwise hand the desktop an arbitrary scheme from a redirect,
    /// a timer or a hidden frame and launch applications on its own (macOS's
    /// rule). Stricter than macOS: even then the user is asked first, with
    /// the real destination shown, as a terminal link that leaves the
    /// browser is — and never for an address read only in part, whose start
    /// is another link. A redirect is judged as coming from no page at all:
    /// the server that sent it, not the page shown, chose where it goes.
    ///
    /// A cut address still names its scheme, which is all the table reads:
    /// WebKit loads the request it holds, whole, not this text.
    static func navigation(
        to address: PageAddress, from page: String?, userClickedLink: Bool, isRedirect: Bool = false
    ) -> NavigationDecision {
        switch BrowserLoadPolicy.decision(for: address.text, from: .page(isRedirect ? nil : page)) {
        case .load: return .allow
        case .otherApplication:
            guard userClickedLink, let url = address.wholeURL else { return .refuse }
            return .askToOpenOutside(url)
        case .showAddress, .refuse: return .refuse
        }
    }

    /// Whether a back or forward navigation to `address` goes to a page of
    /// the pane's own history, `entries` — its back list, its current page
    /// and its forward list, as WebKit holds them. Such a step is allowed
    /// whatever the page shown: every entry is a page this pane already
    /// loaded by its source's rule, a local file the user opened included.
    /// Decided by WebKit's navigation type rather than by which control
    /// asked, so the toolbar's buttons, the touchpad's swipe, a key and the
    /// page's own `history.back()` are judged alike, and two quick steps
    /// cannot overwrite each other's mark. A target outside the list — or
    /// read only in part — is judged as the page's own navigation.
    static func historyNavigation(to address: PageAddress, entries: [String]) -> Bool {
        address.isWhole && entries.contains { BrowserLoadPolicy.sameDocument($0, address.text) }
    }

    /// The address a drop of `uris` — dragged from a file manager, or the
    /// file tree — loads in the pane: the first, when the address field
    /// would load it typed. The user's own hand put it there, as their
    /// typing would; a page's script cannot make a drop. Nil for nothing
    /// the field would load, so the drop loads nothing.
    static func droppedAddress(_ uris: [PageAddress]) -> String? {
        guard let first = uris.first, first.isWhole,
              BrowserLoadPolicy.decision(for: first.text, from: .addressField) == .load
        else { return nil }
        return first.text
    }

    /// `address` when a link menu of the page at `page` may offer to open it
    /// elsewhere — a new tab, pane or window: `BrowserLoadPolicy`'s "page,
    /// new browser" row, web links from any page and local files only from
    /// a local page, as macOS's link menu's schemes narrowed by source. An
    /// address too long for the model to hold, or read only in part, is no
    /// link to open.
    static func openableLink(_ address: PageAddress?, from page: String?) -> String? {
        guard let address, address.isWhole,
              BrowserLoadPolicy.decision(for: address.text, from: .pageLink(page)) == .load
        else { return nil }
        return address.text
    }

    /// A page asking for a new window — `target=_blank`, `window.open`, a
    /// middle click. macOS keeps such a navigation in the browser rather than
    /// open a chrome-less window; here it becomes a tab, and only when the
    /// user's own click or key asked for it: a page opening windows by
    /// itself — a pop-up, a script on a timer — opens nothing. What it may
    /// open is the link menu's (`openableLink`); another application's
    /// scheme is asked about, as a clicked link's is.
    enum NewWindowDecision: Equatable {
        case openTab(String)
        case refuse
        case askToOpenOutside(URL)
    }

    static func newWindow(to address: PageAddress, from page: String?, userGesture: Bool) -> NewWindowDecision {
        guard userGesture else { return .refuse }
        if let link = openableLink(address, from: page) { return .openTab(link) }
        guard BrowserLoadPolicy.decision(for: address.text, from: .pageLink(page)) == .otherApplication,
              let url = address.wholeURL
        else { return .refuse }
        return .askToOpenOutside(url)
    }

    // MARK: - Responses and downloads

    enum ResponseDecision: Equatable {
        /// Show it.
        case show
        /// Refuse it. `tellUser` when it was the page itself the user
        /// asked for, which the pane then says it cannot show.
        case refuse(tellUser: Bool)
    }

    /// What to do with a response: show what the web view can show, and
    /// never download. macOS's browser has no download handling either — a
    /// response its web view cannot show fails to load. Nothing a page
    /// serves is ever written to disk on its own, and there is no save
    /// prompt a page could raise at will.
    static func response(canShow: Bool, isMainResource: Bool) -> ResponseDecision {
        canShow ? .show : .refuse(tellUser: isMainResource)
    }

    // MARK: - The sandbox

    /// The environment variable WebKit reads to run web content without its
    /// sandbox. Never set by the app; any value but "0" turns the sandbox
    /// off, as WebKit reads it.
    static let sandboxOverride = "WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS"

    /// Whether the browser must refuse to show web pages at all: the
    /// environment the app was started with turns WebKit's sandbox off. The
    /// pane then says so rather than run web content unsandboxed. Where the
    /// sandbox cannot start (no bubblewrap, no user namespaces), WebKit
    /// itself refuses to start the page's process, which the pane shows as
    /// the page having stopped responding.
    static func sandboxIsDisabled(in environment: [String: String]) -> Bool {
        guard let value = environment[sandboxOverride] else { return false }
        return value != "0"
    }

    // MARK: - Page icons

    /// The largest page icon taken. WebKit decodes the icon in its own
    /// favicon store before the app is told of it; one larger than this is
    /// a page's attempt at a picture, not an icon, and the kind's symbol
    /// stands in for it.
    static let maximumFaviconSide = 256
    /// macOS's `maximumFaviconBytes`, 2 MiB: there of the icon's file, here
    /// of the decoded pixels the app copies out of WebKit's texture — the
    /// most the app itself ever allocates for one page's icon.
    static let maximumFaviconBytes = 2 * 1_024 * 1_024
    /// macOS's `kCGImageSourceThumbnailMaxPixelSize`: what is kept is a
    /// thumbnail no larger than this, never WebKit's texture.
    static let faviconThumbnailSide = 64

    static func acceptsFavicon(width: Int32, height: Int32) -> Bool {
        guard width > 0, height > 0, width <= maximumFaviconSide, height <= maximumFaviconSide else { return false }
        return Int(width) * Int(height) * 4 <= maximumFaviconBytes
    }

    /// The thumbnail's size for an icon of `width` by `height`: the icon's
    /// own when it fits `faviconThumbnailSide`, else scaled down to fit,
    /// keeping its shape, at least a pixel each way.
    static func faviconThumbnailSize(width: Int32, height: Int32) -> (width: Int32, height: Int32) {
        let side = Int32(faviconThumbnailSide)
        guard width > side || height > side else { return (width, height) }
        if width >= height {
            return (side, max(1, Int32((Int(height) * Int(side) + Int(width) / 2) / Int(width))))
        }
        return (max(1, Int32((Int(width) * Int(side) + Int(height) / 2) / Int(height))), side)
    }
}

/// The JavaScript dialogs a page may still raise. A page that loops
/// `alert()` would otherwise hold its pane — never the app: the dialogs are
/// the pane's own — behind one dialog after another; every dialog offers to
/// stop them, and one click does, for the rest of that site's pages in this
/// pane, until the user goes to another site.
///
/// Main actor, like the surface that keeps it.
struct ScriptDialogGate {
    /// The origin whose dialogs are answered without asking.
    private(set) var suppressedOrigin: String?

    /// Whether a dialog from the page at `uri` is shown.
    func shows(from uri: String?) -> Bool {
        guard let suppressedOrigin else { return true }
        return Self.origin(of: uri) != suppressedOrigin
    }

    /// Stop Dialogs from This Page.
    mutating func suppress(from uri: String?) {
        suppressedOrigin = Self.origin(of: uri) ?? ""
    }

    /// The pane's page is now at `uri`: a page of another site may ask again.
    mutating func pageChanged(to uri: String?) {
        if let suppressedOrigin, Self.origin(of: uri) != suppressedOrigin { self.suppressedOrigin = nil }
    }

    /// Scheme, host and port, the page's origin, each as a browser compares
    /// them: scheme and host in any case, and a scheme's default port the
    /// same as none — `https://a:443` is `https://a`, so a page cannot
    /// spell its own address another way and ask again. A `file:` page's is
    /// its scheme alone. Nil with no page.
    static func origin(of uri: String?) -> String? {
        guard let uri, let components = URLComponents(string: uri), let scheme = components.scheme?.lowercased() else {
            return nil
        }
        let port = components.port.flatMap { $0 == defaultPorts[scheme] ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(components.host?.lowercased() ?? "")\(port)"
    }

    private static let defaultPorts = ["http": 80, "https": 443, "ws": 80, "wss": 443]
}

/// An address WebKit hands over for a page — a request, a link, a history
/// entry, a failed load — read no further than `BrowserTab.maximumAddressBytes`
/// (`UntrustedText.boundedString`), and whether that was all of it. A page
/// chooses its links and its address, megabytes of them if it likes; what
/// is read is bounded, and what was cut says so, so nothing opens, loads or
/// hands on the start of a link as if it were the link.
struct PageAddress: Equatable {
    /// The address, or only its first `BrowserTab.maximumAddressBytes`.
    let text: String
    /// Whether `text` is the whole address.
    let isWhole: Bool

    /// The address at `pointer`, read bounded; nil for none.
    init?(reading pointer: UnsafePointer<CChar>?) {
        guard let read = UntrustedText.boundedString(pointer, maxBytes: BrowserTab.maximumAddressBytes) else {
            return nil
        }
        text = read.text
        isWhole = !read.isTruncated
    }

    /// An address already in memory, held to the same bound.
    init(_ address: String) {
        let kept = UntrustedText.prefix(address, maxBytes: BrowserTab.maximumAddressBytes)
        text = kept
        isWhole = kept.utf8.count == address.utf8.count
    }

    /// The address as a URL to hand to another application: only when read
    /// whole.
    var wholeURL: URL? { isWhole ? URL(string: text) : nil }
}

/// What a load that failed says, read from WebKit's error: its address
/// (`PageAddress`) and its message, both bounded before anything is copied.
/// The message is the network library's, with the page's host — or what a
/// server sent — in it.
enum BrowserLoadFailure {
    /// The most of a failure's message read, in UTF-8 bytes.
    static let maximumMessageBytes = 1_024
    /// The most of it the error page shows, in Unicode scalars.
    static let maximumShownMessageLength = 300

    static func message(_ pointer: UnsafePointer<CChar>?) -> String {
        UntrustedText.string(pointer, maxBytes: maximumMessageBytes) ?? ""
    }

    /// `message` as the error page's one line: controls and bidirectional
    /// formatting made visible, and cut with an ellipsis — whatever its
    /// source, the status page lays out no more than a line's worth.
    static func shown(_ message: String) -> String {
        let bounded = UntrustedText.prefix(message, maxBytes: maximumMessageBytes)
        return UntrustedText.abbreviated(UntrustedText.singleLine(bounded), maxScalars: maximumShownMessageLength)
    }
}
