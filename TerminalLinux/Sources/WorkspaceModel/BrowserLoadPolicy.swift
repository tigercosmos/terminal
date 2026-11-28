//
//  BrowserLoadPolicy.swift
//  TerminalLinux
//
//  What a browser pane may load, decided by where the request came from.
//  terminal/BrowserView.swift has one rule for every source — its
//  `handledSchemes` and `destination(for:)` — and lets WebKit refuse the
//  rest; here the source decides first, as WebKitGTK leaves more of it to
//  the embedder.
//

import Foundation

/// Where a URL a browser is asked to load came from. The same URL may be
/// loaded from one source and refused from another: a local file the user
/// typed is theirs to open; the same file named by a web page, a terminal
/// program or a saved file is not.
public nonisolated enum BrowserURLSource: Equatable, Sendable {
    /// Typed into the address field — and the pane's own Try Again, which
    /// only repeats what the user loaded, and a file the user dropped on the
    /// page from a file manager. Back and Forward are no source: a step
    /// through the pane's history may go to any page in it, which each
    /// source already allowed (`BrowserPolicy.historyNavigation` in
    /// ShellBrowser).
    case addressField
    /// A link, a script, a form, a redirect or a frame of the page at this
    /// address, navigating the pane it is in. Nil before any page.
    case page(String?)
    /// A link of the page at this address opened in a new browser — a
    /// `target=_blank` or `window.open` on the user's click, or the link
    /// menu's Open Link in New Tab, Pane or Window. Nil before any page.
    case pageLink(String?)
    /// A URL a terminal program printed, from the terminal's context menu.
    case terminal
    /// The session snapshot file, the automation channel, or any caller
    /// that cannot say where its URL came from: untrusted, and no user is
    /// looking when it loads.
    case restored
}

/// What a browser does with a URL from a given source.
public nonisolated enum BrowserURLDecision: Equatable, Sendable {
    /// Load it.
    case load
    /// Put it in the address field and load nothing until the user presses
    /// Return there — which then loads it as typed.
    case showAddress
    /// Another application's scheme: only after the user's own click, and
    /// the app's prompt showing where it really leads.
    case otherApplication
    /// Nothing: not loaded, not shown, not opened.
    case refuse
}

/// The one table of what a browser pane loads from where. Every path that
/// puts a URL into a web view asks it: the address field, the web view's
/// navigation and new-window decisions, the page's link menu, a terminal's
/// link menu, the snapshot, and a browser opened on a URL.
///
/// ```
/// source ↓  scheme →   http(s)  file             about  data      blob      javascript  other
/// address field        load     load             load   load      refuse    refuse      refuse¹
/// page, this pane      load     only from file:  load   WebKit²   WebKit²   refuse      other app³
/// page, new browser    load     only from file:  refuse refuse    refuse    refuse      other app³
/// terminal output      load     refuse⁴          refuse refuse    refuse    refuse      refuse
/// snapshot, automation load     show, no load⁵   refuse refuse    refuse    refuse      refuse
/// ```
///
/// 1. What the field cannot read as a URL is a web search
///    (`BrowserPolicy.destination` in ShellBrowser); a scheme it does not
///    name never reaches this table from there. `about:`, `data:` and
///    `file:` typed load, as macOS's field loads them.
/// 2. Allowed here, and WebKit's own rule applies on top: a page cannot
///    navigate the top frame to `data:` (`allow-top-navigation-to-data-urls`
///    is off) and `blob:` keeps to the page's origin; a frame may be either.
/// 3. Leaves for the desktop's handler only after the user's own click on a
///    link and the app's confirmation (`BrowserPolicy.navigation`).
/// 4. A terminal's `file:` link is a file, opened in the editor
///    (`PaneLinkTarget.file`), never a page; the terminal's menu offers
///    New Browser Tab and Pane only for `PaneLinkTarget.browserURL`, which
///    is http and https — this row, kept there in step with it.
/// 5. The address is put back in the field over the empty page; Return
///    there loads it, as the user typing it would.
///
/// "Only from file:" — a page that is itself a local file may open other
/// local files, as a folder of HTML documentation does; a page served over
/// the network never can, in the pane, in a frame or in a new browser.
public nonisolated enum BrowserLoadPolicy {
    public static func decision(for uri: String, from source: BrowserURLSource) -> BrowserURLDecision {
        guard let scheme = scheme(of: uri) else { return .refuse }
        switch source {
        case .addressField:
            switch scheme {
            case "http", "https", "file", "about", "data": return .load
            default: return .refuse
            }
        case .page(let page):
            switch scheme {
            case "http", "https", "about", "data", "blob": return .load
            case "file": return isLocalFile(page) ? .load : .refuse
            case "javascript": return .refuse
            default: return .otherApplication
            }
        case .pageLink(let page):
            switch scheme {
            case "http", "https": return .load
            case "file": return isLocalFile(page) ? .load : .refuse
            case "about", "data", "blob", "javascript": return .refuse
            default: return .otherApplication
            }
        case .terminal:
            return isWeb(scheme) ? .load : .refuse
        case .restored:
            if isWeb(scheme) { return .load }
            return scheme == "file" ? .showAddress : .refuse
        }
    }

    /// The scheme of `uri`, lowercased: RFC 3986's letters, digits, `+`,
    /// `-` and `.` before the first colon, starting with a letter. Read by
    /// hand rather than through `URL`, which refuses some addresses WebKit
    /// accepts, so that the table judges the scheme and nothing else.
    public static func scheme(of uri: String) -> String? {
        var scheme = ""
        for scalar in uri.unicodeScalars {
            if scalar == ":" { return scheme.isEmpty ? nil : scheme.lowercased() }
            let isLetter = ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
            let isOther = ("0"..."9").contains(scalar) || scalar == "+" || scalar == "-" || scalar == "."
            guard isLetter || (!scheme.isEmpty && isOther) else { return nil }
            scheme.unicodeScalars.append(scalar)
        }
        return nil
    }

    /// Whether `a` and `b` name the same document: scheme and host
    /// regardless of case (a `file:` URL's empty host and `localhost` the
    /// same), the path once percent-decoded, and the query. The fragment
    /// is not the document's. For matching the request WebKit reports
    /// against the address the pane asked for, which WebKit may have
    /// re-encoded or given a trailing slash.
    public static func sameDocument(_ a: String, _ b: String) -> Bool {
        guard let first = URLComponents(string: a), let second = URLComponents(string: b) else { return a == b }
        func host(_ components: URLComponents) -> String {
            let host = components.host?.lowercased() ?? ""
            return components.scheme?.lowercased() == "file" && host == "localhost" ? "" : host
        }
        func path(_ components: URLComponents) -> String {
            let path = components.path.removingPercentEncoding ?? components.path
            return path.isEmpty ? "/" : path
        }
        return first.scheme?.lowercased() == second.scheme?.lowercased()
            && host(first) == host(second)
            && path(first) == path(second)
            && first.percentEncodedQuery == second.percentEncodedQuery
    }

    private static func isWeb(_ scheme: String) -> Bool {
        scheme == "http" || scheme == "https"
    }

    private static func isLocalFile(_ page: String?) -> Bool {
        page.flatMap(scheme(of:)) == "file"
    }
}
