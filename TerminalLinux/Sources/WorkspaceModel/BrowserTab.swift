//
//  BrowserTab.swift
//  TerminalLinux
//
//  Ported from terminal/BrowserView.swift (`BrowserTab`) at c8401e4: the
//  state the rest of the window reads. The web view, its navigation and its
//  dialogs are the browser surface's (`ShellBrowser`).
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore
import TerminalResources

/// A browser as a pane's content: what it shows — the page's title and real
/// address, whether it is loading — and where it started. The tab strip, the
/// pane header, the switcher, the window title and the snapshot all read it;
/// only the surface talks to WebKit.
///
/// The macOS `BrowserTab` owns its `WKWebView`. Here the surface does, and
/// the tab owns the surface, so — as on macOS — the page, its history, its
/// forms and its scroll position live as long as the pane, whichever split
/// or tab holds it.
///
/// Everything a page names is untrusted: its title is cleaned here, once,
/// before anything can show it (`displayTitle(_:)`).
///
/// Threading: main actor.
public final class BrowserTab: nonisolated ObservableObject, nonisolated Identifiable {
    /// Where the keyboard goes when the browser first shows, as on macOS: a
    /// new empty browser types into its address bar, one opened on a link
    /// into its page, and a restored one takes nothing.
    public enum InitialFocus: Sendable {
        case addressBar
        case webContent
        case none
    }

    public nonisolated let id = UUID()

    /// The page's title, cleaned; else its host; else "New Tab".
    @Published public private(set) var title: String
    /// The page's real address, as WebKit reports it; empty before any page
    /// and for `about:blank`.
    @Published public private(set) var urlString = ""
    @Published public private(set) var isLoading = false
    /// Bumped whenever the page's icon changes, so what draws it asks the
    /// surface again (`BrowserFaviconSource` in ShellInterfaces).
    @Published public private(set) var faviconRevision: UInt = 0
    /// Where the browser was opened or restored to, when its source allows
    /// it (`BrowserLoadPolicy`): what it loads first — or, when
    /// `loadsInitialURL` is false, only shows in its address field — and
    /// what a snapshot keeps until the page reports an address of its own.
    /// Nil when there was none, or the source may not open it.
    public let initialURL: String?
    /// Whether `initialURL` loads as the browser opens. False for a local
    /// file restored from the snapshot: its address waits in the field for
    /// the user's Return.
    public let loadsInitialURL: Bool
    /// Whether the page's address is longer than `maximumAddressBytes`:
    /// `urlString` then holds only its start, which is shown but never
    /// saved, shared or copied — it is not the page's address.
    @Published public private(set) var isAddressTooLong = false
    /// The surface drawing the page; nil until the app's factory makes one.
    public internal(set) var surface: (any BrowserPaneSurface)?

    private var initialFocus: InitialFocus?
    private var pageTitle = ""
    /// Whether the page has reported an address of its own; until then the
    /// snapshot keeps `initialURL`.
    private var hasReportedAddress = false

    /// A browser opening `initialURL`, which came from `source` — what it
    /// may then do with it is `BrowserLoadPolicy`'s. A caller that cannot
    /// say where its URL came from gets the strictest rule.
    public init(
        initialURL: String? = nil, source: BrowserURLSource = .restored, initialFocus: InitialFocus = .addressBar
    ) {
        let candidate = initialURL.flatMap { $0.isEmpty || $0.utf8.count > Self.maximumAddressBytes ? nil : $0 }
        switch candidate.map({ BrowserLoadPolicy.decision(for: $0, from: source) }) {
        case .load?:
            self.initialURL = candidate
            loadsInitialURL = true
        case .showAddress?:
            self.initialURL = candidate
            loadsInitialURL = false
        case .otherApplication?, .refuse?, nil:
            self.initialURL = nil
            loadsInitialURL = false
        }
        self.initialFocus = initialFocus
        title = Self.newTabTitle
    }

    /// The address a snapshot keeps — macOS's `snapshotURL`, the page's
    /// address, nil for none — except that before the page has reported
    /// one, the address it was opened on, so a browser restored in a tab
    /// that was never shown keeps its page. Only what a restore would take
    /// back (`BrowserLoadPolicy`, `.restored`): a `data:` page, an address
    /// past `maximumAddressBytes` and a page gone to `about:blank` are not
    /// saved.
    public var snapshotURL: String? {
        let address = hasReportedAddress ? (isAddressTooLong || urlString.isEmpty ? nil : urlString) : initialURL
        guard let address, address.utf8.count <= Self.maximumAddressBytes,
              BrowserLoadPolicy.decision(for: address, from: .restored) != .refuse
        else { return nil }
        return address
    }

    /// The page's address when a desktop browser can open it: http and https
    /// only, as macOS's Share and Open in Default Browser. A `file:` or
    /// `data:` page is not handed to another application, nor an address
    /// too long to hold whole.
    public var shareURL: URL? {
        guard !isAddressTooLong, let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        return url
    }

    public var isBlank: Bool { urlString.isEmpty }

    /// The one-shot focus asked for at creation; nil once taken.
    public func consumeInitialFocus() -> InitialFocus? {
        defer { initialFocus = nil }
        return initialFocus
    }

    // MARK: - Commands, through the surface

    public func focusAddressBar() { surface?.focusAddressBar() }
    public func reload() { surface?.reload() }
    public func stopLoading() { surface?.stopLoading() }

    // MARK: - Page zoom

    /// Page zoom steps, in the order zooming in walks them: macOS's. Discrete
    /// stops rather than a multiplier, so zooming back lands on 1 exactly.
    public nonisolated static let zoomSteps: [Double] = [0.5, 0.75, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    /// The step after `level` going in (`by` > 0) or out; nil at the end of
    /// the range, where a zoom key goes back to whoever else wants it.
    public nonisolated static func zoomStep(from level: Double, by direction: Int) -> Double? {
        let next = direction > 0
            ? zoomSteps.first { $0 > level + 0.001 }
            : zoomSteps.last { $0 < level - 0.001 }
        return next
    }

    public var zoomLevel: Double { surface?.zoomLevel ?? 1 }

    public func canZoom(by direction: Int) -> Bool {
        surface != nil && Self.zoomStep(from: zoomLevel, by: direction) != nil
    }

    /// Zooms the page, not Terminal's font: the zoom keys land where the
    /// user is looking, and each browser keeps its own level.
    public func zoom(by direction: Int) {
        guard let surface, let level = Self.zoomStep(from: surface.zoomLevel, by: direction) else { return }
        surface.zoomLevel = level
        zoomChanged()
    }

    public var canResetZoom: Bool { surface != nil && abs(zoomLevel - 1) > 0.001 }

    public func resetZoom() {
        surface?.zoomLevel = 1
        zoomChanged()
    }

    /// The zoom keys are enabled by the level — at either end, or at 1 for
    /// Actual Size, the key goes to whoever else wants it — so a change is
    /// announced, for the commands to look again.
    private func zoomChanged() {
        objectWillChange.send()
    }

    // MARK: - What the surface reports

    func handle(_ event: PaneSurfaceEvent) {
        switch event {
        case .titleChanged(let title):
            // Bounded here as well as where the surface reads it: the model
            // keeps no more of a page's title than any label could show.
            pageTitle = UntrustedText.prefix(title, maxBytes: Self.maximumTitleBytes)
            refreshTitle()
        case .addressChanged(let address):
            let shown = Self.displayAddress(UntrustedText.prefix(address, maxBytes: Self.maximumAddressBytes + 4))
            let tooLong = shown.utf8.count > Self.maximumAddressBytes
            let kept = tooLong ? UntrustedText.prefix(shown, maxBytes: Self.maximumAddressBytes) : shown
            // Any address of the page's own — `about:blank` included, which
            // shows and saves nothing — replaces the one the browser was
            // opened on; only no address at all, before a page, keeps it.
            if !address.isEmpty { hasReportedAddress = true }
            if tooLong != isAddressTooLong { isAddressTooLong = tooLong }
            if kept != urlString { urlString = kept }
            refreshTitle()
        case .loadingChanged(let loading):
            if loading != isLoading { isLoading = loading }
        case .faviconChanged:
            faviconRevision &+= 1
        default:
            break
        }
    }

    /// macOS's `refreshTitle`: the page's own title, else its host, else
    /// "New Tab".
    private func refreshTitle() {
        let cleaned = Self.displayTitle(pageTitle)
        let next: String
        if !cleaned.isEmpty {
            next = cleaned
        } else if let host = URLComponents(string: urlString)?.host, !host.isEmpty {
            next = Self.displayTitle(host)
        } else {
            next = Self.newTabTitle
        }
        if next != title { title = next }
    }

    private static var newTabTitle: String { AppLocalization.string("New Tab") }

    /// macOS's `displayAddress`: nothing for no page and for `about:blank`.
    /// The scheme is read by `BrowserLoadPolicy` rather than by parsing the
    /// whole address, which may be the cut start of one.
    nonisolated static func displayAddress(_ address: String) -> String {
        guard address != "about:blank", BrowserLoadPolicy.scheme(of: address) != nil else { return "" }
        return address
    }

    // MARK: - Untrusted titles and addresses

    /// The most of a page's title anything shows. A page sets its title as
    /// often and as long as it likes; a tab, a window title and a switcher
    /// card need a line.
    public nonisolated static let maximumTitleLength = 200
    /// The most of a page's title, in UTF-8 bytes, that is read, kept or
    /// cleaned: `maximumTitleLength` characters of any script, with room.
    public nonisolated static let maximumTitleBytes = 1024
    /// The most of a page's address, in bytes, that the model holds, saves
    /// or hands on. A page sets its own address — `history.replaceState`
    /// with a fragment of megabytes — and an address that long is no
    /// address anyone types; a few such tabs would otherwise push the
    /// session snapshot past what the next launch reads.
    public nonisolated static let maximumAddressBytes = 8192

    /// `title` as every label may show it: whitespace runs — newlines, tabs —
    /// become one space and the ends are trimmed; the controls and the
    /// bidirectional formatting characters left become visible, so a title
    /// can neither break a line nor reorder what follows it; and it is cut
    /// to `maximumTitleLength` characters, after only its first
    /// `maximumTitleBytes` bytes are read.
    ///
    /// The rule is TerminalCore's `UntrustedText.singleLineProse`, applied
    /// here once because every display of a browser's title — the strip,
    /// the pane header, the switcher, the window title, the palette — reads
    /// this model. Prose, not a name's form: a title is a sentence someone
    /// wrote, and its emoji keep their variation selectors and joiners
    /// while every other invisible character still shows.
    public nonisolated static func displayTitle(_ title: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in UntrustedText.prefix(title, maxBytes: maximumTitleBytes).unicodeScalars {
            // The line and paragraph separators are whitespace too, but
            // shown, as `singleLine` shows them, rather than folded away.
            if scalar.properties.isWhitespace && scalar.value != 0x2028 && scalar.value != 0x2029 {
                pendingSpace = !scalars.isEmpty
                continue
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            scalars.append(scalar)
        }
        let cleaned = UntrustedText.singleLineProse(String(scalars))
        guard cleaned.count > maximumTitleLength else { return cleaned }
        return String(cleaned.prefix(maximumTitleLength)) + "…"
    }
}
