//
//  BrowserSurfaceFactory.swift
//  TerminalLinux
//
//  The `WKWebViewConfiguration` of terminal/BrowserView.swift
//  (`BrowserTab.init`) at c8401e4, as WebKitGTK spells it.
//

import CGtk
import Foundation
import GtkInterop
import WorkspaceModel

/// Makes every browser pane's surface, over one WebKit context and one
/// network session shared by all of them — macOS's default website data
/// store: cookies and site data persist between launches, and every browser
/// pane sees the same ones.
///
/// Where that data lives: the directories the configuration names (the app
/// passes `AppPaths.browserDataDirectory` and `browserCacheDirectory`), each
/// made 0700 before WebKit is told of it, and nowhere else WebKit is pointed.
/// Credentials are never stored — WebKit would put them in the desktop's
/// keyring — and HTTP authentication is refused anyway, as macOS's default
/// handling refuses it.
///
/// What a web page gets: JavaScript, as on macOS, and nothing of the app. No
/// script message handler, no user script or style, no web extension, no
/// developer tools, no automation; WebKit's own sandbox is left on, and the
/// pane refuses to show pages when the environment turns it off
/// (`BrowserPolicy.sandboxIsDisabled`). TLS errors fail the load — there is
/// no way past one.
///
/// Ownership: the app owns the factory; each surface holds it weakly. The
/// context and session live as long as the factory.
///
/// Threading: main actor.
public final class BrowserSurfaceFactory {
    public struct Configuration {
        public var dataDirectory: URL
        public var cacheDirectory: URL
        /// For the checks only: every request but those to loopback goes
        /// through this proxy URI, which the checks point at a closed
        /// loopback port, so nothing a page asks for can leave the machine.
        public var proxyForAllButLoopback: String?
        /// The environment the sandbox switch is read from.
        public var environment: [String: String]

        public init(
            dataDirectory: URL, cacheDirectory: URL, proxyForAllButLoopback: String? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) {
            self.dataDirectory = dataDirectory
            self.cacheDirectory = cacheDirectory
            self.proxyForAllButLoopback = proxyForAllButLoopback
            self.environment = environment
        }
    }

    public let configuration: Configuration
    /// Opens a URL outside the app with the desktop's handler, after asking —
    /// a link to another application's scheme the user clicked in a page.
    /// The app's prompt shows the real destination; nil opens nothing.
    public var openOutside: (@MainActor (_ url: URL, _ window: UnsafeMutablePointer<GtkWindow>?) -> Void)?
    /// Opens an http or https page in the desktop's browser, unasked: the
    /// toolbar's Open in Default Browser, which only the user can press.
    public var openInDefaultBrowser: (@MainActor (_ url: URL, _ window: UnsafeMutablePointer<GtkWindow>?) -> Void)?

    private var webContext: OpaquePointer?
    private var networkSession: OpaquePointer?
    private var surfaces: [WeakBrowserSurface] = []

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    deinit {
        if let webContext { g_object_unref(UnsafeMutableRawPointer(webContext)) }
        if let networkSession { g_object_unref(UnsafeMutableRawPointer(networkSession)) }
    }

    /// Whether this process may show web pages at all; see `BrowserPolicy`.
    public var isSandboxDisabled: Bool { BrowserPolicy.sandboxIsDisabled(in: configuration.environment) }

    /// The surface for a `.browser` pane; nil for any other content, which
    /// another piece draws.
    public func makeSurface(for content: PaneContent) -> (any PaneSurface)? {
        guard case .browser(let browser) = content else { return nil }
        let surface = BrowserSurface(browser: browser, factory: self)
        surfaces.removeAll { $0.surface == nil }
        surfaces.append(WeakBrowserSurface(surface))
        return surface
    }

    /// Whether WebKit's context and session were made: never while the
    /// sandbox is off.
    var hasStartedWebKit: Bool { webContext != nil }

    // MARK: - WebKit, made on first use

    /// The context and session a new web view is made in; nil only when
    /// WebKit could not make a session.
    func webKit() -> (context: OpaquePointer, session: OpaquePointer)? {
        if let webContext, let networkSession { return (webContext, networkSession) }
        for directory in [configuration.dataDirectory, configuration.cacheDirectory] {
            try? AppPaths.createDirectory(at: directory)
        }
        guard let session = configuration.dataDirectory.path.withCString({ data in
            configuration.cacheDirectory.path.withCString { cache in webkit_network_session_new(data, cache) }
        }) else { return nil }
        // The cookies in the data directory, where the rest of the site data
        // is; WebKit would otherwise keep a persistent session's cookies in
        // memory only.
        if let cookies = webkit_network_session_get_cookie_manager(session) {
            let file = configuration.dataDirectory.appendingPathComponent("cookies.sqlite").path
            webkit_cookie_manager_set_persistent_storage(cookies, file, WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE)
        }
        webkit_network_session_set_tls_errors_policy(session, WEBKIT_TLS_ERRORS_POLICY_FAIL)
        webkit_network_session_set_persistent_credential_storage_enabled(session, 0)
        webkit_network_session_set_itp_enabled(session, 0)
        if let manager = webkit_network_session_get_website_data_manager(session) {
            // The page's own icon, for the tab: WebKit fetches it from the
            // page's site, as any browser does, and keeps it in the data
            // directory.
            webkit_website_data_manager_set_favicons_enabled(manager, 1)
        }
        if let proxy = configuration.proxyForAllButLoopback {
            terminal_webkit_network_session_route_all_but_loopback(session, proxy)
        }
        // Nothing a page starts is ever downloaded (`BrowserPolicy.response`);
        // a download that starts anyway — a link with `download` — is
        // cancelled before it has anywhere to go.
        GObjectSignal.onObject(UnsafeMutableRawPointer(session), "download-started") { [weak self] download in
            self?.refuse(download: download)
        }

        let context = webkit_web_context_new()!
        webkit_web_context_set_cache_model(context, WEBKIT_CACHE_MODEL_WEB_BROWSER)
        webkit_web_context_set_automation_allowed(context, 0)
        webContext = context
        networkSession = session
        return (context, session)
    }

    /// The settings every web view is made with. Every property of
    /// `WebKitSettings` in 2.50 that bears on what a page can reach, show or
    /// start is written here rather than left to WebKit's default, which
    /// changes between releases and builds; `BrowserSurfaceFactoryTests`
    /// reads each one back. Left at WebKit's default, as they decide only
    /// how a page looks or how fast it draws: the font families and sizes,
    /// `default-charset`, `zoom-text-only`, `enable-smooth-scrolling`,
    /// `enable-2d-canvas-acceleration`, `hardware-acceleration-policy`,
    /// `print-backgrounds` (nothing prints), `draw-compositing-indicators`,
    /// `enable-resizable-text-areas`, `enable-tabs-to-links`,
    /// `enable-media-capabilities`, `media-content-types-requiring-hardware-support`,
    /// `user-agent`. Deprecated in 2.50 and so not set: `enable-dns-prefetching`
    /// (always off; the page's own `<link rel=dns-prefetch>` is a feature,
    /// below), `enable-hyperlink-auditing`, `enable-offline-web-application-cache`,
    /// `load-icons-ignoring-image-load-setting`.
    static func makeSettings() -> OpaquePointer {
        let settings = webkit_settings_new()!
        // What a page runs: JavaScript, as macOS's browser runs it.
        webkit_settings_set_enable_javascript(settings, 1)
        webkit_settings_set_enable_javascript_markup(settings, 1)
        // Pop-ups only from the user's own click (`BrowserPolicy.newWindow`).
        webkit_settings_set_javascript_can_open_windows_automatically(settings, 0)
        // `showModalDialog` and its kin would block the page on a window of
        // WebKit's own.
        webkit_settings_set_allow_modal_dialogs(settings, 0)
        // Script reads and writes the clipboard only through the permission
        // WebKit asks for — denied — never by `execCommand` on its own.
        webkit_settings_set_javascript_can_access_clipboard(settings, 0)
        // No inspector, and nothing a page logs reaches the app's output.
        webkit_settings_set_enable_developer_extras(settings, 0)
        webkit_settings_set_enable_write_console_messages_to_stdout(settings, 0)
        // A `file:` page reads no other file, and no page any origin's data.
        webkit_settings_set_allow_file_access_from_file_urls(settings, 0)
        webkit_settings_set_allow_universal_access_from_file_urls(settings, 0)
        webkit_settings_set_disable_web_security(settings, 0)
        // A page cannot take the top frame to a `data:` page it wrote, whose
        // address would read as no site at all (`BrowserLoadPolicy`, note 2).
        webkit_settings_set_allow_top_navigation_to_data_urls(settings, 0)
        // Full screen would let a page cover the whole window with a fake of
        // it; the app refuses `enter-fullscreen` as well.
        webkit_settings_set_enable_fullscreen(settings, 0)
        // WebRTC: a peer connection learns the machine's local and public
        // addresses through ICE with no permission prompt at all. Media
        // stream: camera, microphone and screen capture, every request for
        // which is denied anyway. Mock devices are a test feature.
        webkit_settings_set_enable_webrtc(settings, 0)
        webkit_settings_set_enable_media_stream(settings, 0)
        webkit_settings_set_enable_mock_capture_devices(settings, 0)
        // Video and audio play, inline, and only once the user has asked:
        // a page — or every browser tab restored at launch, in the
        // background — starts no sound on its own.
        webkit_settings_set_enable_media(settings, 1)
        webkit_settings_set_enable_mediasource(settings, 1)
        webkit_settings_set_media_playback_requires_user_gesture(settings, 1)
        webkit_settings_set_media_playback_allows_inline(settings, 1)
        // DRM needs a content module this app does not ship.
        webkit_settings_set_enable_encrypted_media(settings, 0)
        // What macOS's WebKit gives a page: storage under the app's own
        // data directory, images, WebGL, Web Audio, the back-forward cache.
        webkit_settings_set_enable_html5_local_storage(settings, 1)
        webkit_settings_set_enable_html5_database(settings, 1)
        webkit_settings_set_auto_load_images(settings, 1)
        webkit_settings_set_enable_webgl(settings, 1)
        webkit_settings_set_enable_webaudio(settings, 1)
        webkit_settings_set_enable_page_cache(settings, 1)
        webkit_settings_set_enable_site_specific_quirks(settings, 1)
        // macOS's `allowsBackForwardNavigationGestures`.
        webkit_settings_set_enable_back_forward_navigation_gestures(settings, 1)
        // Keyboard-only browsing modes a user turns on in a browser's own
        // settings; this one has none.
        webkit_settings_set_enable_caret_browsing(settings, 0)
        webkit_settings_set_enable_spatial_navigation(settings, 0)
        // Speculative lookups and connections to hosts the page names but
        // has not used — a page can only ask for these, never needs them.
        for (identifier, enabled) in disabledFeatures {
            setFeature(identifier, enabled: enabled, in: settings)
        }
        return settings
    }

    /// WebKit features, by identifier, the settings turn off: DNS lookups
    /// and connections a page asks to have made ahead of use
    /// (`<link rel=dns-prefetch>`, `rel=preconnect`, and the same through
    /// HTTP early hints). Spelled as `webkit_feature_get_identifier` names
    /// them, which is not the preference's key in WebKit's
    /// `UnifiedWebPreferences.yaml`: the key `LinkDNSPrefetchEnabled` is
    /// the feature `LinkDNSPrefetch`. A name WebKit does not list sets
    /// nothing and leaves the feature at its default, on —
    /// `BrowserSettingsTests` fails on any name this WebKit does not list,
    /// so a rename in a later release is caught there.
    static let disabledFeatures: [(identifier: String, enabled: Bool)] = [
        ("LinkDNSPrefetch", false), ("LinkPreconnect", false), ("LinkPreconnectEarlyHints", false),
    ]

    /// Every feature identifier this WebKit lists, for the test that the
    /// names above are real.
    static var featureIdentifiers: [String] {
        guard let list = webkit_settings_get_all_features() else { return [] }
        defer { webkit_feature_list_unref(list) }
        return (0..<webkit_feature_list_get_length(list)).compactMap { index in
            webkit_feature_list_get(list, index).flatMap(webkit_feature_get_identifier).map { String(cString: $0) }
        }
    }

    /// Sets the feature named `identifier` in `settings`, when this WebKit
    /// has it.
    static func setFeature(_ identifier: String, enabled: Bool, in settings: OpaquePointer) {
        withFeature(identifier) { webkit_settings_set_feature_enabled(settings, $0, enabled ? 1 : 0) }
    }

    /// Whether the feature named `identifier` is on in `settings`; nil when
    /// this WebKit has no such feature.
    static func isFeatureEnabled(_ identifier: String, in settings: OpaquePointer) -> Bool? {
        withFeature(identifier) { webkit_settings_get_feature_enabled(settings, $0) != 0 }
    }

    /// `body` with WebKit's feature `identifier`, valid while the list
    /// that holds it is; nil when this build has no such feature.
    private static func withFeature<Result>(_ identifier: String, _ body: (OpaquePointer) -> Result) -> Result? {
        guard let list = webkit_settings_get_all_features() else { return nil }
        defer { webkit_feature_list_unref(list) }
        for index in 0..<webkit_feature_list_get_length(list) {
            guard let feature = webkit_feature_list_get(list, index),
                  let name = webkit_feature_get_identifier(feature), String(cString: name) == identifier
            else { continue }
            return body(feature)
        }
        return nil
    }

    private func refuse(download: gpointer?) {
        guard let download else { return }
        let object = terminal_webkit_download(download)
        BrowserSignal.onDecideDestination(download) {
            webkit_download_cancel(object)
            return true
        }
        webkit_download_cancel(object)
        // The page that started it is told, in its pane.
        let view = webkit_download_get_web_view(object)
        surfaces.compactMap(\.surface).first { $0.owns(webView: view) }?.showNotice(BrowserText.downloadRefused)
    }
}

private struct WeakBrowserSurface {
    weak var surface: BrowserSurface?

    init(_ surface: BrowserSurface) {
        self.surface = surface
    }
}
