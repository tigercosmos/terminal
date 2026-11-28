//
//  BrowserSurface.swift
//  TerminalLinux
//
//  Ported from terminal/BrowserView.swift (`BrowserView`, `BrowserWebView`,
//  and `BrowserTab`'s navigation and UI delegates) at c8401e4.
//

import CGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// One browser pane: macOS's toolbar — back, forward, reload or stop, the
/// combined address and search field, share and Open in Default Browser —
/// over a WebKitGTK web view, with the load's progress along the top, a globe
/// while there is no page, and macOS's error state when one fails to load.
///
/// The page is the most hostile thing the app shows; what it may do is
/// decided in `BrowserPolicy` and enforced here:
/// - Navigation: what may load is decided by where the request came from
///   (`BrowserLoadPolicy`): the address field, the page itself, a link it
///   opens elsewhere, a terminal, the snapshot. A web page can never take
///   the pane, a frame or a new tab to a local file; another application's
///   scheme leaves only from a link the user clicked, and only after the
///   terminal's prompt shows where it really leads.
/// - New windows: a tab beside this one, and only for the user's own click.
/// - Printing, colour pickers and other windows WebKit would open over the
///   app's own are refused (`connectWebView`).
/// - Responses: shown when the view can show them, otherwise refused — never
///   downloaded (the factory cancels any download that starts).
/// - Permission requests — location, camera, microphone, notifications,
///   clipboard, pointer lock, storage access — are all denied. macOS's
///   browser grants none of them either.
/// - File uploads are refused, as macOS's browser has no open panel; HTTP
///   authentication is refused, as macOS's default handling refuses it;
///   certificate errors fail the load with no way past.
/// - JavaScript alerts, confirmations and prompts are a card over this pane
///   alone, never a window: the rest of the app stays usable, the card
///   takes the keyboard only from its own pane, and it offers to stop the
///   page's dialogs (`ScriptDialogGate`).
/// - The address field shows the real URL with controls and bidirectional
///   characters visible; the title is cleaned by the model. Every string a
///   page chooses is read bounded in bytes (`UntrustedText`).
///
/// Ownership: the tab owns the surface (`BrowserTab.surface`); the surface
/// owns a reference on `widget`, which the layout re-parents freely — the
/// page, its history and its forms survive that — and the web view inside
/// it. The factory is held weakly.
///
/// Threading: main actor.
public final class BrowserSurface: PaneSurfaceWidget, BrowserPaneSurface, BrowserFaviconSource {
    /// A vertical box: the toolbar, a notice, then the page area. What the
    /// split layout parents.
    public let widget: UnsafeMutablePointer<GtkWidget>
    /// The browser this surface draws; weak, since it owns the surface.
    public private(set) weak var browser: BrowserTab?
    /// Set by the model when it adopts the surface — after the first page
    /// has started loading, which the surface does as it is made — so the
    /// page's state so far is reported to it then.
    public var eventHandler: (@MainActor (PaneSurfaceEvent) -> Void)? {
        didSet { reportState() }
    }
    public private(set) var isClosed = false

    /// The `WebKitWebView`; nil when the sandbox is off and no page may show.
    public let webView: UnsafeMutablePointer<GtkWidget>?
    public let addressEntry: UnsafeMutablePointer<GtkWidget>
    public let backButton: UnsafeMutablePointer<GtkWidget>
    public let forwardButton: UnsafeMutablePointer<GtkWidget>
    public let reloadButton: UnsafeMutablePointer<GtkWidget>
    public let shareButton: UnsafeMutablePointer<GtkWidget>
    public let openButton: UnsafeMutablePointer<GtkWidget>
    let progressBar: UnsafeMutablePointer<GtkWidget>
    let stack: UnsafeMutablePointer<GtkWidget>
    let errorPage: UnsafeMutablePointer<GtkWidget>
    let notice: UnsafeMutablePointer<GtkWidget>
    let noticeLabel: UnsafeMutablePointer<GtkWidget>
    /// The JavaScript dialogs' card over the page area.
    public let dialogs: ScriptDialogCard

    /// What the page area shows, for checks.
    public enum Page: String {
        case web, blank, error
    }

    public private(set) var page: Page = .blank
    /// The error state's sentence, while it is shown.
    public private(set) var errorMessage: String?
    /// The notice's sentence, while it is shown.
    public private(set) var noticeMessage: String?
    /// Told, each time the page's context menu is built, of the link it
    /// offers to open elsewhere and the items it added for it — nil when it
    /// offers none: what a check attaches to judge a menu WebKit shows out
    /// of its reach. Nil, as the app has it, and nothing is kept.
    public var linkMenuObserver: (@MainActor (_ offered: (link: String, items: [String])?) -> Void)?
    /// The link actions the context menu's items run, `open-in-new-tab`,
    /// `open-in-new-pane` and `open-in-new-window`, each taking the URL.
    public let linkActions: OpaquePointer

    private weak var factory: BrowserSurfaceFactory?
    private let reference: BrowserWidgetReference
    private let pageOverlay: UnsafeMutablePointer<GtkWidget>
    private var gate = ScriptDialogGate()
    /// The address shown in the field, to tell an edit from what was put
    /// there: Return on an untouched field reloads the real URL rather than
    /// whatever the visible form of it would parse as.
    private var shownAddress = ""
    private var isAddressFocused = false
    /// The page that failed to load, for Try Again.
    private var failedURI: String?
    /// The last address this pane itself asked WebKit to load — typed, Try
    /// Again, dropped on the page, the browser's own opening address — until
    /// WebKit's navigation decision for it arrives. That decision is the
    /// pane's own, already made by its source's rule; a step through the
    /// history is judged by the history itself; any other is the page's
    /// (`decide`).
    private var appLoad: String?
    /// The address of the page last committed in the main frame: what
    /// asks, when the page navigates or opens a link. Nil before any.
    private var committedPage: String?
    /// An address restored without loading (`BrowserTab.loadsInitialURL`),
    /// shown in the field over the empty page until the user presses
    /// Return there or goes elsewhere.
    private var waitingAddress: String?
    /// The page's icon as kept: a bounded thumbnail of WebKit's.
    private var faviconThumbnail: BrowserFavicon?
    /// The pane's focus controller, which a deferred focus report asks
    /// again before it is sent.
    private var focusController: OpaquePointer?
    /// The share menu's actions, refreshed with the chrome so Copy Address
    /// greys out with the Share button.
    private var actions: ActionTable?

    init(browser: BrowserTab, factory: BrowserSurfaceFactory) {
        self.browser = browser
        self.factory = factory
        Self.sheet.installOnce()

        backButton = Widgets.button(icon: "go-previous-symbolic", tooltip: BrowserText.back, accessibleLabel: BrowserText.back) {}
        forwardButton = Widgets.button(
            icon: "go-next-symbolic", tooltip: BrowserText.forward, accessibleLabel: BrowserText.forward
        ) {}
        let reloadTooltip = Self.tooltip(BrowserText.reloadPage, .reloadPage)
        reloadButton = Widgets.button(
            icon: "view-refresh-symbolic", tooltip: reloadTooltip, accessibleLabel: BrowserText.reloadPage
        ) {}
        addressEntry = gtk_entry_new()!
        gtk_entry_set_placeholder_text(terminal_gtk_entry(addressEntry), BrowserText.addressPlaceholder)
        gtk_widget_set_hexpand(addressEntry, 1)
        Widgets.setAccessibleLabel(addressEntry, BrowserText.addressPlaceholder)
        Widgets.addClasses(addressEntry, [Self.addressClass])

        shareButton = gtk_menu_button_new()!
        gtk_menu_button_set_icon_name(terminal_gtk_menu_button(shareButton), "send-to-symbolic")
        gtk_widget_set_tooltip_text(shareButton, BrowserText.share)
        Widgets.setAccessibleLabel(shareButton, BrowserText.share)
        Widgets.addClasses(shareButton, [CSSClass.flat])
        let shareMenu = Menus.make([.action(BrowserText.copyAddress, "\(Self.actionPrefix).copy-address")])
        gtk_menu_button_set_menu_model(terminal_gtk_menu_button(shareButton), terminal_g_menu_model(UnsafeMutableRawPointer(shareMenu)))
        g_object_unref(UnsafeMutableRawPointer(shareMenu))
        openButton = Widgets.button(
            icon: "web-browser-symbolic", tooltip: BrowserText.openInDefaultBrowser,
            accessibleLabel: BrowserText.openInDefaultBrowser
        ) {}

        let navigation = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 2, [backButton, forwardButton, reloadButton])
        let sharing = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 2, [shareButton, openButton])
        let toolbar = Widgets.box(
            GTK_ORIENTATION_HORIZONTAL, spacing: 8, [navigation, addressEntry, sharing], classes: [Self.toolbarClass]
        )

        noticeLabel = Widgets.label("", classes: [], xalign: 0)
        gtk_label_set_wrap(terminal_gtk_label(noticeLabel), 1)
        gtk_widget_set_hexpand(noticeLabel, 1)
        let noticeClose = Widgets.button(
            icon: "window-close-symbolic", tooltip: BrowserText.close, accessibleLabel: BrowserText.close
        ) {}
        notice = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 8, [noticeLabel, noticeClose], classes: [Self.noticeClass])
        gtk_widget_set_visible(notice, 0)

        // The page area: the web view, the globe with no page, the error.
        stack = gtk_stack_new()!
        gtk_widget_set_vexpand(stack, 1)
        gtk_widget_set_hexpand(stack, 1)
        let blank = gtk_image_new_from_icon_name("web-browser-symbolic")!
        gtk_image_set_pixel_size(terminal_gtk_image(blank), 48)
        Widgets.addClasses(blank, [CSSClass.dimLabel, Self.blankClass])
        errorPage = adw_status_page_new()!
        adw_status_page_set_icon_name(terminal_gtk_adw_status_page(UnsafeMutableRawPointer(errorPage)), "dialog-warning-symbolic")
        adw_status_page_set_title(terminal_gtk_adw_status_page(UnsafeMutableRawPointer(errorPage)), BrowserText.couldNotLoad)
        Widgets.addClasses(errorPage, [Self.blankClass])

        if !factory.isSandboxDisabled, let webKit = factory.webKit() {
            let settings = BrowserSurfaceFactory.makeSettings()
            let view = terminal_webkit_web_view_new(webKit.context, webKit.session, settings)!
            g_object_unref(UnsafeMutableRawPointer(settings))
            gtk_widget_set_vexpand(view, 1)
            gtk_widget_set_hexpand(view, 1)
            webView = view
            gtk_stack_add_named(terminal_gtk_stack(stack), view, Page.web.rawValue)
        } else {
            webView = nil
        }
        gtk_stack_add_named(terminal_gtk_stack(stack), blank, Page.blank.rawValue)
        gtk_stack_add_named(terminal_gtk_stack(stack), errorPage, Page.error.rawValue)

        progressBar = gtk_progress_bar_new()!
        Widgets.addClasses(progressBar, [CSSClass.osd, Self.progressClass])
        gtk_widget_set_valign(progressBar, GTK_ALIGN_START)
        gtk_widget_set_can_target(progressBar, 0)
        gtk_widget_set_visible(progressBar, 0)

        dialogs = ScriptDialogCard()
        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(terminal_gtk_overlay(overlay), stack)
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), progressBar)
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), dialogs.widget)
        gtk_widget_set_vexpand(overlay, 1)
        pageOverlay = overlay

        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 0, [toolbar, notice, overlay], classes: [Self.paneClass])
        reference = BrowserWidgetReference(sinking: widget)

        let group = g_simple_action_group_new()!
        linkActions = OpaquePointer(group)

        connectToolbar(noticeClose: noticeClose)
        installActions()
        connectWebView()
        acceptDroppedFiles()
        dialogs.onSuppress = { [weak self] in self?.suppressDialogs() }
        dialogs.onFinished = { [weak self] hadKeyboard in self?.dialogsFinished(hadKeyboard: hadKeyboard) }

        if factory.isSandboxDisabled {
            showError(BrowserText.sandboxDisabled, canRetry: false)
            for control in [backButton, forwardButton, reloadButton, addressEntry, shareButton, openButton] {
                gtk_widget_set_sensitive(control, 0)
            }
        } else if webView == nil {
            showError(BrowserText.stoppedResponding, canRetry: false)
        } else if let initial = browser.initialURL {
            // Already judged by its source as the tab was made: a local file
            // from the snapshot waits in the field; anything else loads.
            if browser.loadsInitialURL {
                load(initial)
            } else {
                waitingAddress = initial
            }
        }
        refreshChrome()
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(linkActions))
    }

    // MARK: - PaneSurface

    public var hasFocus: Bool {
        guard !isClosed, let root = gtk_widget_get_root(widget),
              gtk_window_is_active(terminal_gtk_window(UnsafeMutableRawPointer(root))) != 0 else { return false }
        return Widgets.containsFocus(widget, root: root)
    }

    /// The keyboard goes where the browser asked when it was made — its
    /// address bar when empty, its page when opened on a URL — and after
    /// that, as on macOS, to the address bar of an empty browser and to the
    /// page otherwise. A dialog up over the page takes it instead.
    public func focus() {
        guard !isClosed else { return }
        if dialogs.isShowing {
            dialogs.focus()
            return
        }
        switch browser?.consumeInitialFocus() {
        case .addressBar?: focusAddressBar()
        case .webContent?: focusPage()
        case .none?, nil: if isBlank { focusAddressBar() } else { focusPage() }
        }
    }

    /// Stops the page, answers its dialogs, and lets the web view go with
    /// the widget once the layout drops it.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        dialogs.closeAll()
        if let webView { webkit_web_view_stop_loading(terminal_webkit_web_view(webView)) }
    }

    // MARK: - BrowserPaneSurface

    public func focusAddressBar() {
        guard !isClosed, gtk_widget_get_sensitive(addressEntry) != 0 else { return }
        gtk_widget_grab_focus(addressEntry)
        gtk_editable_select_region(terminal_gtk_editable(addressEntry), 0, -1)
    }

    public func reload() {
        guard !isClosed, let view else { return }
        if let failedURI, page == .error {
            load(failedURI)
        } else if !isBlank {
            webkit_web_view_reload(view)
        }
    }

    public func stopLoading() {
        guard !isClosed, let view else { return }
        webkit_web_view_stop_loading(view)
    }

    public var zoomLevel: Double {
        get { view.map { webkit_web_view_get_zoom_level($0) } ?? 1 }
        set {
            guard let view, !isClosed else { return }
            webkit_web_view_set_zoom_level(view, newValue)
        }
    }

    // MARK: - BrowserFaviconSource

    /// The page's icon as a thumbnail of at most 64 pixels, unless WebKit's
    /// is larger than an icon should be (`BrowserFavicon`). Owned by the
    /// surface, made once each time the page's icon changes.
    public var favicon: OpaquePointer? { faviconThumbnail?.texture }

    private func refreshFavicon() {
        faviconThumbnail = view.flatMap { BrowserFavicon.thumbnail(of: webkit_web_view_get_favicon($0)) }
    }

    // MARK: - Navigating

    /// The address typed into the field: macOS's `navigate(to:)`, with what
    /// a typed address may load (`BrowserLoadPolicy`, `.addressField`).
    public func navigate(to address: String) {
        guard let destination = BrowserPolicy.destination(for: address),
              BrowserLoadPolicy.decision(for: destination.absoluteString, from: .addressField) == .load
        else { return }
        load(destination.absoluteString)
    }

    /// Loads `uri`, which the caller has judged by its source, as the
    /// pane's own navigation.
    private func load(_ uri: String) {
        guard let view, !isClosed else { return }
        clearError()
        waitingAddress = nil
        appLoad = uri
        webkit_web_view_load_uri(view, uri)
    }

    /// The page's real address, or nil with none: read no further than a
    /// little past `BrowserTab.maximumAddressBytes`, so a longer one is
    /// told apart (`isAddressTooLong`) without ever being copied whole.
    public var currentURI: String? {
        guard let view else { return nil }
        return UntrustedText.string(webkit_web_view_get_uri(view), maxBytes: BrowserTab.maximumAddressBytes + 4)
    }

    /// Whether the page's address is past what the model holds: then it is
    /// shown cut, and nothing reloads, saves or opens it by its text.
    private func isTooLong(_ uri: String?) -> Bool {
        (uri?.utf8.count ?? 0) > BrowserTab.maximumAddressBytes
    }

    /// The page's title, read bounded.
    private var pageTitle: String {
        view.flatMap { UntrustedText.string(webkit_web_view_get_title($0), maxBytes: BrowserTab.maximumTitleBytes) } ?? ""
    }

    private var isBlank: Bool { BrowserPolicy.displayAddress(currentURI).isEmpty }

    private var view: UnsafeMutablePointer<WebKitWebView>? {
        webView.map { terminal_webkit_web_view($0) }
    }

    /// Whether `webView` is this surface's, for a download the factory
    /// refused.
    func owns(webView other: UnsafeMutablePointer<WebKitWebView>?) -> Bool {
        other != nil && other == view
    }

    private func focusPage() {
        guard let webView, page == .web else { return focusAddressBar() }
        gtk_widget_grab_focus(webView)
    }

    // MARK: - Reporting

    private func report(_ event: PaneSurfaceEvent) {
        guard !isClosed else { return }
        eventHandler?(event)
    }

    /// The page's address, title and loading as they are now.
    private func reportState() {
        guard eventHandler != nil, let view else { return }
        report(.addressChanged(currentURI ?? ""))
        report(.titleChanged(pageTitle))
        report(.loadingChanged(webkit_web_view_is_loading(view) != 0))
    }

    /// Focus entering takes the pane's tab and project with it, on the next
    /// turn: the model may move this very widget in answer. An enter whose
    /// focus has already left by then — the pane held it for an instant
    /// while a palette or a dialog closed and something else was chosen —
    /// is dropped, as the terminal's is, or it would drag the model back
    /// to this pane.
    private func focusMoved(in entered: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if entered, let focusController,
               gtk_event_controller_focus_contains_focus(
                   terminal_gtk_event_controller_focus(UnsafeMutableRawPointer(focusController))
               ) == 0 { return }
            report(.focusChanged(entered))
        }
    }

    // MARK: - The toolbar

    private func connectToolbar(noticeClose: UnsafeMutablePointer<GtkWidget>) {
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") { [weak self] in self?.focusMoved(in: true) }
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in self?.focusMoved(in: false) }
        gtk_widget_add_controller(widget, focus)
        focusController = focus

        // Back and Forward lead to a page the user had open in this pane, a
        // local file included: allowed as a history step, whoever asked for
        // it (`decide`, `BrowserPolicy.historyNavigation`).
        GObjectSignal.connect(backButton, "clicked") { [weak self] in
            guard let self, let view, webkit_web_view_can_go_back(view) != 0 else { return }
            webkit_web_view_go_back(view)
        }
        GObjectSignal.connect(forwardButton, "clicked") { [weak self] in
            guard let self, let view, webkit_web_view_can_go_forward(view) != 0 else { return }
            webkit_web_view_go_forward(view)
        }
        GObjectSignal.connect(reloadButton, "clicked") { [weak self] in
            guard let self, let view else { return }
            // macOS's `reloadOrStop`.
            if webkit_web_view_is_loading(view) != 0 { stopLoading() } else { reload() }
        }
        GObjectSignal.connect(openButton, "clicked") { [weak self] in self?.openInDefaultBrowser() }
        GObjectSignal.connect(noticeClose, "clicked") { [weak self] in self?.hideNotice() }

        GObjectSignal.connect(addressEntry, "activate") { [weak self] in self?.submitAddress() }
        let addressFocus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(addressFocus), "enter") { [weak self] in
            self?.isAddressFocused = true
        }
        GObjectSignal.connect(UnsafeMutableRawPointer(addressFocus), "leave") { [weak self] in
            guard let self else { return }
            isAddressFocused = false
            // Leaving the field without Return puts the page's address back,
            // as macOS's field follows the page whenever it is not edited.
            showAddress()
        }
        gtk_widget_add_controller(addressEntry, addressFocus)
        let keys = gtk_event_controller_key_new()!
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard let self, keyval == UInt32(GDK_KEY_Escape) else { return false }
            // macOS's cancel: the field shows the page's address again and
            // the keyboard goes back to the page.
            setAddressText(BrowserPolicy.displayAddress(currentURI))
            if !isBlank { focusPage() }
            return true
        }
        gtk_widget_add_controller(addressEntry, keys)
    }

    private func submitAddress() {
        let text = String(cString: gtk_editable_get_text(terminal_gtk_editable(addressEntry)))
        if text == shownAddress, let waitingAddress, !text.isEmpty {
            // Return on a restored local file's address: the user asks for
            // it now, as if typed.
            if BrowserLoadPolicy.decision(for: waitingAddress, from: .addressField) == .load { load(waitingAddress) }
        } else if text == shownAddress, let uri = currentURI, !text.isEmpty {
            // The field shows the page's address cut short: the page itself
            // is reloaded, never the cut text.
            if isTooLong(uri), let view { webkit_web_view_reload(view) } else { load(uri) }
        } else {
            navigate(to: text)
        }
        focusPage()
    }

    /// Puts the page's address in the field unless the user is typing in it
    /// — or, with no page, an address restored to wait there.
    private func showAddress() {
        guard !isAddressFocused else { return }
        let address = BrowserPolicy.displayAddress(currentURI)
        setAddressText(address.isEmpty ? BrowserPolicy.displayAddress(waitingAddress) : address)
    }

    private func setAddressText(_ text: String) {
        shownAddress = text
        if String(cString: gtk_editable_get_text(terminal_gtk_editable(addressEntry))) != text {
            gtk_editable_set_text(terminal_gtk_editable(addressEntry), text)
        }
        gtk_entry_set_icon_from_icon_name(
            terminal_gtk_entry(addressEntry), GTK_ENTRY_ICON_PRIMARY, BrowserPolicy.addressIconName(for: currentURI ?? waitingAddress)
        )
    }

    private func openInDefaultBrowser() {
        guard let url = browser?.shareURL else { return }
        factory?.openInDefaultBrowser?(url, window)
    }

    /// Whether Copy Address may run: macOS's Share, which is there only for a
    /// page a desktop browser can open — http or https, held whole
    /// (`BrowserTab.shareURL`). A local file's path, or a `data:` page, is
    /// not shared.
    public var canCopyAddress: Bool { webView != nil && browser?.shareURL != nil }

    private func installActions() {
        actions = ActionTable.installLocal([
            ActionCommand(
                name: "copy-address",
                isEnabled: { [weak self] in self?.canCopyAddress == true },
                run: { [weak self] in
                    guard let self, canCopyAddress, let address = browser?.urlString, !address.isEmpty else { return }
                    gdk_clipboard_set_text(gtk_widget_get_clipboard(widget), address)
                }
            ),
        ], on: widget, prefix: Self.actionPrefix)

        let type = g_variant_type_new("s")
        for (name, placement) in [
            ("open-in-new-tab", BrowserPlacement.tab), ("open-in-new-pane", .pane), ("open-in-new-window", .window),
        ] {
            let action = g_simple_action_new(name, type)!
            GObjectSignal.onActionActivate(UnsafeMutableRawPointer(action)) { [weak self] parameter in
                guard let self, let parameter,
                      let link = BrowserPolicy.openableLink(PageAddress(reading: g_variant_get_string(parameter, nil)), from: committedPage)
                else { return }
                report(.requestedBrowser(url: link, placement: placement))
            }
            g_action_map_add_action(terminal_g_action_map(UnsafeMutableRawPointer(linkActions)), terminal_g_action(UnsafeMutableRawPointer(action)))
            g_object_unref(UnsafeMutableRawPointer(action))
        }
        g_variant_type_free(type)
        gtk_widget_insert_action_group(widget, Self.linkActionPrefix, terminal_g_action_group(UnsafeMutableRawPointer(linkActions)))
    }

    /// The window the surface is in, nil while it is in none.
    private var window: UnsafeMutablePointer<GtkWindow>? {
        gtk_widget_get_root(widget).flatMap { terminal_gtk_window(UnsafeMutableRawPointer($0)) }
    }

    /// The buttons, the field, the progress and the page shown, from the
    /// web view's state.
    private func refreshChrome() {
        guard !isClosed else { return }
        let loading = view.map { webkit_web_view_is_loading($0) != 0 } ?? false
        gtk_widget_set_sensitive(backButton, view.map { webkit_web_view_can_go_back($0) != 0 } == true ? 1 : 0)
        gtk_widget_set_sensitive(forwardButton, view.map { webkit_web_view_can_go_forward($0) != 0 } == true ? 1 : 0)
        let icon = loading ? "process-stop-symbolic" : "view-refresh-symbolic"
        gtk_button_set_icon_name(terminal_gtk_button(reloadButton), icon)
        let tooltip = loading ? BrowserText.stop : Self.tooltip(BrowserText.reloadPage, .reloadPage)
        gtk_widget_set_tooltip_text(reloadButton, tooltip)
        Widgets.setAccessibleLabel(reloadButton, loading ? BrowserText.stop : BrowserText.reloadPage)
        gtk_widget_set_sensitive(reloadButton, webView != nil && (loading || !isBlank || page == .error) ? 1 : 0)
        // Share and Open in Default Browser as macOS has them: both for an
        // http or https page only.
        gtk_widget_set_sensitive(openButton, canCopyAddress ? 1 : 0)
        gtk_widget_set_sensitive(shareButton, canCopyAddress ? 1 : 0)
        actions?.refresh()
        gtk_widget_set_visible(progressBar, loading ? 1 : 0)
        if loading, let view {
            gtk_progress_bar_set_fraction(
                terminal_gtk_progress_bar(progressBar), max(0.04, min(1, webkit_web_view_get_estimated_load_progress(view)))
            )
        }
        showAddress()
        showPage(errorMessage != nil ? .error : (isBlank && !loading ? .blank : .web))
    }

    private func showPage(_ next: Page) {
        // With no web view the page area can only say why.
        let shown = webView == nil ? .error : next
        page = shown
        let visible = gtk_stack_get_visible_child_name(terminal_gtk_stack(stack)).map { String(cString: $0) }
        guard visible != shown.rawValue else { return }
        gtk_stack_set_visible_child_name(terminal_gtk_stack(stack), shown.rawValue)
    }

    // MARK: - Errors and notices

    private func showError(_ message: String, canRetry: Bool) {
        errorMessage = message
        let status = terminal_gtk_adw_status_page(UnsafeMutableRawPointer(errorPage))
        // A status page's description is markup; the message may hold what
        // a server or a page chose, as long as it likes.
        adw_status_page_set_description(status, Widgets.markupEscaped(BrowserLoadFailure.shown(message)))
        if canRetry {
            let retry = Widgets.button(label: BrowserText.tryAgain) { [weak self] in
                self?.reload()
            }
            gtk_widget_set_halign(retry, GTK_ALIGN_CENTER)
            adw_status_page_set_child(status, retry)
        } else {
            adw_status_page_set_child(status, nil)
        }
        refreshChrome()
    }

    private func clearError() {
        guard errorMessage != nil else { return }
        errorMessage = nil
        failedURI = nil
        refreshChrome()
    }

    func showNotice(_ message: String) {
        guard !isClosed else { return }
        noticeMessage = message
        gtk_label_set_text(terminal_gtk_label(noticeLabel), message)
        gtk_widget_set_visible(notice, 1)
    }

    private func hideNotice() {
        noticeMessage = nil
        gtk_widget_set_visible(notice, 0)
    }

    // MARK: - The web view

    private func connectWebView() {
        guard let webView else { return }
        let instance = UnsafeMutableRawPointer(webView)
        GObjectSignal.onNotify(instance, property: "title") { [weak self] in
            guard let self else { return }
            report(.titleChanged(pageTitle))
        }
        GObjectSignal.onNotify(instance, property: "uri") { [weak self] in
            guard let self else { return }
            let uri = currentURI ?? ""
            gate.pageChanged(to: uri)
            report(.addressChanged(uri))
            refreshChrome()
        }
        GObjectSignal.onNotify(instance, property: "is-loading") { [weak self] in
            guard let self, let view else { return }
            report(.loadingChanged(webkit_web_view_is_loading(view) != 0))
            refreshChrome()
        }
        GObjectSignal.onNotify(instance, property: "estimated-load-progress") { [weak self] in
            self?.refreshChrome()
        }
        GObjectSignal.onNotify(instance, property: "favicon") { [weak self] in
            guard let self else { return }
            refreshFavicon()
            report(.faviconChanged)
        }
        BrowserSignal.onLoadChanged(instance) { [weak self] event in
            guard let self else { return }
            if event == WEBKIT_LOAD_STARTED.rawValue {
                // macOS's `prepareForFaviconNavigation`: a new load clears
                // what the last one said.
                errorMessage = nil
                failedURI = nil
                hideNotice()
                // Whatever load started was decided already: a pane's own
                // address never outlives the load it was for.
                appLoad = nil
            } else if event == WEBKIT_LOAD_COMMITTED.rawValue {
                committedPage = currentURI
            }
            refreshChrome()
        }
        BrowserSignal.onLoadFailed(instance) { [weak self] uri, domain, code, message in
            guard let self else { return true }
            // A load the user or a newer load cancelled, and one this pane
            // refused itself — a response it does not show, a scheme handed
            // to another application — are no failure to show.
            let cancelled = domain == webkit_network_error_quark() && code == Int32(WEBKIT_NETWORK_ERROR_CANCELLED.rawValue)
            let refused = domain == webkit_policy_error_quark()
                && code == Int32(WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE.rawValue)
            if !cancelled && !refused {
                // Try Again loads it as the user's own navigation: not one
                // too long to have been read whole.
                failedURI = uri.flatMap { $0.isWhole ? $0.text : nil }
                showError(message, canRetry: failedURI != nil)
            }
            return true
        }
        BrowserSignal.onTLSFailed(instance) { [weak self] uri in
            guard let self else { return true }
            failedURI = uri.flatMap { $0.isWhole ? $0.text : nil }
            showError(BrowserText.untrustedCertificate, canRetry: failedURI != nil)
            return true
        }
        BrowserSignal.onTerminated(instance) { [weak self] reason in
            guard let self, reason != WEBKIT_WEB_PROCESS_TERMINATED_BY_API.rawValue else { return }
            dialogs.closeAll()
            failedURI = isTooLong(currentURI) ? nil : currentURI
            showError(BrowserText.stoppedResponding, canRetry: failedURI != nil)
        }
        BrowserSignal.onDecidePolicy(instance) { [weak self] decision, type in
            guard let self, let decision else { return false }
            decide(decision, type: type)
            return true
        }
        BrowserSignal.onCreate(instance) { _ in
            // `decide-policy` has already turned the request into a tab, or
            // refused it; no page gets a web view of its own.
        }
        BrowserSignal.onContextMenu(instance) { [weak self] menu, hitTest in
            self?.prepareContextMenu(menu, hitTest: hitTest)
            return false
        }
        GObjectSignal.onObjectReturningBool(instance, "script-dialog") { [weak self] dialog in
            guard let self, let dialog else { return false }
            return scriptDialog(OpaquePointer(dialog))
        }
        // Every permission a page can ask for, denied: see the type's notes.
        GObjectSignal.onObjectReturningBool(instance, "permission-request") { request in
            if let request { webkit_permission_request_deny(terminal_webkit_permission_request(request)) }
            return true
        }
        GObjectSignal.onObjectReturningBool(instance, "run-file-chooser") { request in
            if let request { webkit_file_chooser_request_cancel(terminal_webkit_file_chooser_request(request)) }
            return true
        }
        GObjectSignal.onObjectReturningBool(instance, "authenticate") { request in
            if let request { webkit_authentication_request_cancel(terminal_webkit_authentication_request(request)) }
            return true
        }
        // Notifications are denied as a permission; one shown anyway is
        // swallowed rather than handed to the desktop.
        GObjectSignal.onObjectReturningBool(instance, "show-notification") { _ in true }
        GObjectSignal.connectReturningBool(instance, "enter-fullscreen") { true }
        // `window.print()`: WebKit's default opens the desktop's print
        // dialog over the whole window, as often as a page calls it. macOS's
        // app has no Print at all (TerminalApp.swift gives its key to the
        // palette), so nothing here prints: refused, and no menu offers it.
        GObjectSignal.onObjectReturningBool(instance, "print") { _ in true }
        // `<input type=color>`: WebKit's default is a colour chooser dialog,
        // a window of its own over the app's. Cancelled, as a file chooser
        // is; the input keeps its value.
        GObjectSignal.onObjectReturningBool(instance, "run-color-chooser") { request in
            if let request { webkit_color_chooser_request_cancel(terminal_webkit_color_chooser_request(request)) }
            return true
        }
        // The rest of WebKitWebView's signals in 2.50 open nothing outside
        // the view: `close` (a page's `window.close()`) does nothing unless
        // handled, `show-option-menu` is a `<select>`'s popover inside the
        // view, `run-as-modal` needs a web view `create` never gives,
        // `user-message-received` and `query-permission-state` answer no one
        // by default, and `context-menu-dismissed`, `insecure-content-detected`,
        // `mouse-target-changed`, `ready-to-show`, `submit-form`,
        // `leave-fullscreen`, `load-*` and `web-process-terminated` only tell.
    }

    /// A file dragged from a file manager — or the file tree — and dropped on
    /// the page area: loaded as the address field would load it typed, as
    /// macOS's browser loads a dropped file. WebKitGTK would otherwise turn
    /// the drop into a navigation it reports as the page's own — type
    /// "other", no gesture, nothing to tell it from a script's — which the
    /// page's rule refuses from a web page or an empty pane. Taken here,
    /// before WebKit's drop target sees it (capture phase), and only when
    /// the user's own files are offered
    /// (`terminal_browser_drop_is_users_files`): a drag the page itself
    /// started still goes to WebKit, under the page's rule.
    private func acceptDroppedFiles() {
        guard webView != nil else { return }
        let target = gtk_drop_target_new(terminal_type_file_list(), GDK_ACTION_COPY)!
        gtk_event_controller_set_propagation_phase(terminal_gtk_event_controller(UnsafeMutableRawPointer(target)), GTK_PHASE_CAPTURE)
        GObjectSignal.onObjectReturningBool(UnsafeMutableRawPointer(target), "accept") { drop in
            guard let drop else { return false }
            return terminal_browser_drop_is_users_files(target, OpaquePointer(drop)) != 0
        }
        GObjectSignal.onDrop(UnsafeMutableRawPointer(target)) { [weak self] value, _, _ in
            self?.dropped(value) ?? false
        }
        gtk_widget_add_controller(stack, terminal_gtk_event_controller(UnsafeMutableRawPointer(target)))
    }

    /// Loads the first of the dropped files, when the address field would.
    private func dropped(_ value: UnsafePointer<GValue>?) -> Bool {
        guard !isClosed, let uris = terminal_value_dup_file_uris(value) else { return false }
        defer { g_strfreev(uris) }
        var addresses: [PageAddress] = []
        var index = 0
        while let uri = uris[index] {
            if let address = PageAddress(reading: UnsafePointer(uri)) { addresses.append(address) }
            index += 1
        }
        guard let address = BrowserPolicy.droppedAddress(addresses) else { return false }
        load(address)
        focusPage()
        return true
    }

    private func decide(_ decision: gpointer, type: UInt32) {
        let policy = terminal_webkit_policy_decision(decision)
        switch type {
        case WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION.rawValue, WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION.rawValue:
            let navigation = terminal_webkit_navigation_policy_decision(decision)
            guard let action = webkit_navigation_policy_decision_get_navigation_action(navigation),
                  let request = webkit_navigation_action_get_request(action),
                  let address = PageAddress(reading: webkit_uri_request_get_uri(request))
            else { return webkit_policy_decision_ignore(policy) }
            // Read bounded: the table judges the scheme and the source; a
            // link too long to read whole never opens elsewhere.
            let navigationType = webkit_navigation_action_get_navigation_type(action)
            let clicked = navigationType == WEBKIT_NAVIGATION_TYPE_LINK_CLICKED
            let gesture = webkit_navigation_action_is_user_gesture(action) != 0
            let isRedirect = webkit_navigation_action_is_redirect(action) != 0
            if type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION.rawValue {
                webkit_policy_decision_ignore(policy)
                switch BrowserPolicy.newWindow(to: address, from: committedPage, userGesture: gesture) {
                case .openTab(let link): report(.requestedBrowser(url: link, placement: .tab))
                case .askToOpenOutside(let url): factory?.openOutside?(url, window)
                case .refuse: break
                }
                return
            }
            // A step back or forward — the toolbar, the touchpad's swipe, a
            // key, the page's `history.back()` — to a page of this pane's
            // own history: WebKit's navigation type says which it is, the
            // history says where it may go.
            if navigationType == WEBKIT_NAVIGATION_TYPE_BACK_FORWARD, !isRedirect,
               BrowserPolicy.historyNavigation(to: address, entries: historyEntries) {
                return webkit_policy_decision_use(policy)
            }
            // The pane's own load — typed, Try Again, dropped, its opening
            // address — already judged by its source. Only a navigation
            // WebKit reports as no link, form or script of the page's, and
            // no redirect, can be one.
            let byPane = navigationType == WEBKIT_NAVIGATION_TYPE_OTHER || navigationType == WEBKIT_NAVIGATION_TYPE_RELOAD
            if byPane, !isRedirect, address.isWhole, let appLoad, BrowserLoadPolicy.sameDocument(appLoad, address.text) {
                self.appLoad = nil
                return webkit_policy_decision_use(policy)
            }
            switch BrowserPolicy.navigation(to: address, from: committedPage, userClickedLink: clicked && gesture, isRedirect: isRedirect) {
            case .allow:
                webkit_policy_decision_use(policy)
            case .askToOpenOutside(let url):
                webkit_policy_decision_ignore(policy)
                factory?.openOutside?(url, window)
            case .refuse:
                webkit_policy_decision_ignore(policy)
            }
        case WEBKIT_POLICY_DECISION_TYPE_RESPONSE.rawValue:
            let response = terminal_webkit_response_policy_decision(decision)
            let decision = BrowserPolicy.response(
                canShow: webkit_response_policy_decision_is_mime_type_supported(response) != 0,
                isMainResource: webkit_response_policy_decision_is_main_frame_main_resource(response) != 0
            )
            switch decision {
            case .show:
                webkit_policy_decision_use(policy)
            case .refuse(let tellUser):
                webkit_policy_decision_ignore(policy)
                if tellUser { showNotice(BrowserText.downloadRefused) }
            }
        default:
            webkit_policy_decision_ignore(policy)
        }
    }

    /// Every page in this pane's back-forward list — back, current and
    /// forward — read whole, or not at all. WebKit keeps the list short (a
    /// hundred entries at most), and asks only on a history step.
    private var historyEntries: [String] {
        guard let view, let list = webkit_web_view_get_back_forward_list(view) else { return [] }
        var items: [OpaquePointer] = []
        if let current = webkit_back_forward_list_get_current_item(list) { items.append(current) }
        for nodes in [webkit_back_forward_list_get_back_list(list), webkit_back_forward_list_get_forward_list(list)] {
            var node = nodes
            while let current = node {
                if let data = current.pointee.data { items.append(OpaquePointer(data)) }
                node = current.pointee.next
            }
            // The list's nodes are the caller's; the items stay WebKit's.
            g_list_free(nodes)
        }
        return items.compactMap { item in
            PageAddress(reading: webkit_back_forward_list_item_get_uri(item)).flatMap { $0.isWhole ? $0.text : nil }
        }
    }

    // MARK: - The context menu

    /// WebKit's stock items that would open a window of WebKit's own, save a
    /// file, or open the inspector: taken out. macOS takes out Open Link in
    /// New Window for the same reason, and has no download items.
    private static let removedMenuActions: Set<UInt32> = [
        WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_LINK_TO_DISK,
        WEBKIT_CONTEXT_MENU_ACTION_OPEN_IMAGE_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_IMAGE_TO_DISK,
        WEBKIT_CONTEXT_MENU_ACTION_OPEN_FRAME_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_OPEN_VIDEO_IN_NEW_WINDOW,
        WEBKIT_CONTEXT_MENU_ACTION_OPEN_AUDIO_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_VIDEO_TO_DISK,
        WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_AUDIO_TO_DISK, WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT,
    ].map(\.rawValue).reduce(into: []) { $0.insert($1) }

    /// macOS's `willOpenMenu`: on a web link, Open Link in New Tab, New Pane
    /// and — with windows of its own now — New Window, after the first item.
    private func prepareContextMenu(_ menuPointer: gpointer?, hitTest: gpointer?) {
        guard let menuPointer else { return }
        let menu = terminal_webkit_context_menu(menuPointer)
        var removed: [OpaquePointer] = []
        var node = webkit_context_menu_get_items(menu)
        while let current = node {
            if let data = current.pointee.data {
                let item = OpaquePointer(data)
                if Self.removedMenuActions.contains(webkit_context_menu_item_get_stock_action(item).rawValue) {
                    removed.append(item)
                }
            }
            node = current.pointee.next
        }
        removed.forEach { webkit_context_menu_remove(menu, $0) }

        var offered: (link: String, items: [String])?
        defer { linkMenuObserver?(offered) }
        guard let hitTest else { return }
        let result = terminal_webkit_hit_test_result(hitTest)
        guard webkit_hit_test_result_context_is_link(result) != 0,
              let link = BrowserPolicy.openableLink(PageAddress(reading: webkit_hit_test_result_get_link_uri(result)), from: committedPage)
        else { return }
        let entries = [
            ("open-in-new-tab", BrowserText.openLinkInNewTab), ("open-in-new-pane", BrowserText.openLinkInNewPane),
            ("open-in-new-window", BrowserText.openLinkInNewWindow),
        ]
        let count = webkit_context_menu_get_n_items(menu)
        var position = Int32(min(1, count))
        for (name, label) in entries {
            guard let action = g_action_map_lookup_action(terminal_g_action_map(UnsafeMutableRawPointer(linkActions)), name)
            else { continue }
            let item = webkit_context_menu_item_new_from_gaction(action, label, g_variant_new_string(link))
            webkit_context_menu_insert(menu, item, position)
            position += 1
        }
        if UInt32(position) < webkit_context_menu_get_n_items(menu) {
            webkit_context_menu_insert(menu, webkit_context_menu_item_new_separator(), position)
        }
        offered = (link, entries.map(\.1))
    }

    // MARK: - JavaScript dialogs

    /// macOS's alert panels, as a card over this pane. A page whose dialogs
    /// the user stopped gets every one answered as dismissed — an alert
    /// closed, a confirmation refused, a prompt cancelled — without a card.
    ///
    /// The card takes the keyboard only when this pane already has it: a
    /// page beside the terminal the user is typing in could otherwise pull
    /// their next keystrokes into its prompt, and their Return would hand
    /// the page what they typed. Otherwise it waits, dimmed, until they
    /// click it or move to this pane (`focus()`).
    private func scriptDialog(_ dialog: OpaquePointer) -> Bool {
        let type = webkit_script_dialog_get_dialog_type(dialog)
        if type == WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM {
            // macOS's browser has no leave-this-page question: the page goes.
            webkit_script_dialog_confirm_set_confirmed(dialog, 1)
            return true
        }
        guard !isClosed, gate.shows(from: currentURI) else {
            ScriptDialogCard.dismissNow(dialog)
            return true
        }
        // Asked before the page goes insensitive, which takes the keyboard
        // from it.
        let paneHadKeyboard = holdsKeyboard
        let wasShowing = dialogs.isShowing
        let title = browser.map { $0.isBlank ? BrowserText.webpage : $0.title } ?? BrowserText.webpage
        dialogs.present(WebKitScriptDialogRequest(dialog), title: title)
        if let webView { gtk_widget_set_sensitive(webView, 0) }
        if !wasShowing && paneHadKeyboard { dialogs.focus() }
        return true
    }

    /// Whether the keyboard focus of the surface's window is in this pane,
    /// whether or not that window is the active one.
    private var holdsKeyboard: Bool { !isClosed && Widgets.containsFocus(widget) }

    private func suppressDialogs() {
        gate.suppress(from: currentURI)
    }

    /// The last dialog answered: the page is usable again, and takes the
    /// keyboard back only from the card that had it — never from a pane
    /// elsewhere, nor from this pane's own address field.
    private func dialogsFinished(hadKeyboard: Bool) {
        guard let webView, !isClosed else { return }
        gtk_widget_set_sensitive(webView, 1)
        if hadKeyboard { focusPage() }
    }

    // MARK: - Looks

    static let actionPrefix = "browser"
    static let linkActionPrefix = "browser-link"
    /// The pane's root widget's class: what tells a click in a browser
    /// pane from one in the window's own interface.
    public static let paneClass = "terminal-browser"
    static let toolbarClass = "terminal-browser-toolbar"
    static let addressClass = "terminal-browser-address"
    static let noticeClass = "terminal-browser-notice"
    static let blankClass = "terminal-browser-blank"
    static let progressClass = "terminal-browser-progress"

    /// `title` with the key of `command`, as the window's buttons read.
    private static func tooltip(_ title: String, _ command: CommandID) -> String {
        guard let accel = Command.named(command)?.accelerators.first, let key = ActionTable.label(forAccel: accel)
        else { return title }
        return "\(title) (\(key))"
    }

    /// macOS's look: the terminal's background behind the toolbar, the globe
    /// and the error, a hairline under the toolbar, a thin progress line.
    static let css = """
        .terminal-browser { background-color: @term_bg; }
        .terminal-browser-toolbar {
          padding: 6px 10px;
          border-bottom: 1px solid alpha(currentColor, 0.12);
        }
        .terminal-browser-toolbar button { min-width: 28px; min-height: 28px; padding: 0; }
        .terminal-browser-address { min-height: 28px; }
        .terminal-browser-notice {
          padding: 4px 10px;
          background-color: alpha(@warning_color, 0.14);
          border-bottom: 1px solid alpha(currentColor, 0.12);
        }
        .terminal-browser-blank { background-color: @term_bg; }
        .terminal-browser-progress trough, .terminal-browser-progress progress { min-height: 2px; }
        .terminal-browser-progress progress { background-color: @accent; }
        .terminal-browser-dialog-shield { background-color: alpha(black, 0.18); }
        .terminal-browser-dialog {
          background-color: @view_bg_color;
          border: 1px solid alpha(@view_fg_color, 0.12);
          border-radius: 10px;
          padding: 16px;
          box-shadow: 0 6px 18px alpha(black, 0.25);
        }
        .terminal-browser-dialog-waiting .terminal-browser-dialog {
          opacity: 0.6;
          border: 1px dashed alpha(@view_fg_color, 0.5);
        }
        """

    private static let sheet = DisplayStyleSheet(css)
}

/// The surface's reference on its widget, taken from the floating one a new
/// widget starts with.
nonisolated final class BrowserWidgetReference: @unchecked Sendable {
    private let widget: UnsafeMutableRawPointer

    init(sinking widget: UnsafeMutablePointer<GtkWidget>) {
        self.widget = UnsafeMutableRawPointer(widget)
        g_object_ref_sink(self.widget)
    }

    deinit {
        g_object_unref(widget)
    }
}
