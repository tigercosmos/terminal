//
//  ProjectPages.swift
//  TerminalLinux
//
//  The tab strip of terminal/ContentView.swift (`SessionTabsView`,
//  `PaneTabItem`) at c8401e4, over libadwaita's tab view.
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// One project's tabs as an `AdwTabView`: a page per `PaneTab`, in the
/// model's order, the model's selection selected.
///
/// The model decides; the tab view only shows. Every request the tab view
/// raises — select, reorder, close — is turned into the model call, and the
/// pages change only when the model's `tabs` do (`reconcile`). In
/// particular the tab view never removes a page by itself: `close-page` is
/// always refused and handed to `Project.close`, which may keep the tab
/// (unsaved edits), and a page goes only once its tab has left `tabs`.
///
/// Page children are made once per tab by the app's `TabContentFactory` and
/// stay the same widgets for the tab's life: a reorder moves the page, and a
/// project switch only hides this whole view, so no terminal is ever
/// unparented by either.
///
/// Ownership: `container` is a page of the tabs view's stack and owns the
/// `AdwTabView`, which owns its pages and their children; each child owns
/// its `ShellView` (`Ownership.attach`). This object is owned by the
/// `ProjectTabsView` and dropped with the project; it keeps non-owning
/// pointers, and every closure captures it weakly.
final class ProjectPages {
    let projectID: UUID
    private(set) weak var project: Project?
    /// What the tabs view's stack shows for this project: the tab view, or
    /// the "No open sessions" state in its place.
    let container: UnsafeMutablePointer<GtkWidget>
    let tabView: OpaquePointer
    let tabViewWidget: UnsafeMutablePointer<GtkWidget>
    let emptyState: UnsafeMutablePointer<GtkWidget>
    /// The tab context menu. Rebuilt in place for each tab it opens on, since
    /// the tab bar builds its popover from this model once.
    let menu: OpaquePointer

    private let makeTabContent: TabContentFactory
    /// Where each tab's agent indicator comes from.
    let agentStatus: AgentStatusSource
    private(set) var pages: [UUID: OpaquePointer] = [:]
    private var tabIDs: [OpaquePointer: UUID] = [:]
    /// Pages the model removed, which `close-page` lets go.
    private var removing: Set<OpaquePointer> = []
    /// What each page's icon shows, to set it only on change.
    private var icons: [OpaquePointer: TabIcon] = [:]
    /// The scale the strip's icons are drawn for: the tab view's. Tests
    /// stand in for a display of another scale.
    lazy var scaleFactor: @MainActor () -> Int32 = { [unowned self] in gtk_widget_get_scale_factor(tabViewWidget) }
    /// What each page's agent indicator shows, to set it only on change.
    private(set) var indicatorPhases: [OpaquePointer: AgentBadgeState.Phase] = [:]
    /// Set while the model's state is pushed into the tab view, so the
    /// selection and order changes that causes are not taken for the user's.
    private(set) var isApplying = false
    /// Set once the tab view is destroyed — its window closed — after which
    /// every page pointer kept here names freed memory.
    private var isTabViewDestroyed = false

    /// Pages the tab bar has taken out of the tab view for a drag (see
    /// "Tabs dragged off the strip" below), until they are back.
    private(set) var detached: Set<OpaquePointer> = []
    /// Detached pages whose tab left the model meanwhile — merged into
    /// another tab's split — to drop once the drag gives them back.
    private(set) var orphans: Set<OpaquePointer> = []
    /// Where libadwaita puts a tab dropped outside any tab bar
    /// (`create-window`), until the next turn. Made on first use.
    private(set) var parking: OpaquePointer?
    /// The model's selection when the strip was last pressed: the tab that
    /// was showing before a tab was picked up.
    var selectionAtPress: UUID?
    /// Each tab's content, which its page's child owns, for handing a tab
    /// dropped on it to it (`TabDropTarget`).
    private var contents: [UUID: WeakContent] = [:]
    /// The content a tab in flight was last shown over, to clear.
    private weak var tabDropContent: (any TabDropTarget)?

    /// The tab the context menu was last opened on.
    private(set) var menuTabID: UUID?
    /// Called when the tab bar asks for a tab's menu, before it shows.
    var onSetupMenu: (@MainActor (ProjectPages, PaneTab) -> Void)?
    /// Called once a tab dragged off the strip is down: dropped, merged,
    /// cancelled or put back.
    var onTabDragEnded: (@MainActor () -> Void)?

    init(
        project: Project, makeTabContent: @escaping TabContentFactory, agentStatus: AgentStatusSource = AgentStatusSource(),
        newSession: @escaping @MainActor () -> Void
    ) {
        projectID = project.id
        self.project = project
        self.makeTabContent = makeTabContent
        self.agentStatus = agentStatus

        tabView = adw_tab_view_new()!
        tabViewWidget = terminal_gtk_widget(UnsafeMutableRawPointer(tabView))
        gtk_widget_set_vexpand(tabViewWidget, 1)
        gtk_widget_set_hexpand(tabViewWidget, 1)
        // libadwaita 1.1 binds Ctrl+Tab, Ctrl+PageUp/PageDown, Ctrl+Home/End,
        // their Shift variants and Alt+0–9 on every tab view, with no API to
        // turn them off (`adw_tab_view_set_shortcuts` is 1.2). Off they come:
        // the command table owns those keys, and the terminal the rest.
        ActionTable.removeShortcutControllers(from: tabViewWidget)

        menu = g_menu_new()!
        adw_tab_view_set_menu_model(tabView, terminal_g_menu_model(UnsafeMutableRawPointer(menu)))

        emptyState = EmptyState.make(
            title: SidebarText.noOpenSessions, buttonLabel: SidebarText.newSession,
            command: .newSession, action: newSession
        )
        container = Widgets.box(GTK_ORIENTATION_VERTICAL, [tabViewWidget, emptyState])

        connectSignals()
        attachTabDropTarget()
        // A few file icons are drawn differently on a light background.
        FileTypeIconImage.whenAppearanceChanges(self) { [weak self] in self?.showAll() }
        // And every one is a texture for the display's scale: a window moved
        // to a display of another scale draws them again for it, rather than
        // stretching the last.
        GObjectSignal.onNotify(UnsafeMutableRawPointer(tabViewWidget), property: "scale-factor") { [weak self] in
            self?.showAll()
        }
        // A closed window's pages go with its tab view, while this object
        // can outlive both — the appearance observer above still calls it.
        GObjectSignal.connect(tabViewWidget, "destroy") { [weak self] in self?.isTabViewDestroyed = true }
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(menu))
        if let parking { g_object_unref(UnsafeMutableRawPointer(parking)) }
    }

    private func connectSignals() {
        let instance = UnsafeMutableRawPointer(tabView)
        GObjectSignal.onObjectReturningBool(instance, "close-page") { [weak self] page in
            guard let self, let page else { return false }
            self.closeRequested(OpaquePointer(page))
            return true
        }
        GObjectSignal.onNotify(instance, property: "selected-page") { [weak self] in
            self?.selectionChanged()
        }
        GObjectSignal.onObjectAndIndex(instance, "page-reordered") { [weak self] page, position in
            guard let self, let page else { return }
            self.reordered(OpaquePointer(page), to: Int(position))
        }
        GObjectSignal.onObject(instance, "setup-menu") { [weak self] page in
            guard let self, let page, let tabID = self.tabIDs[OpaquePointer(page)],
                  let tab = self.project?.tabs.first(where: { $0.id == tabID }) else { return }
            self.menuTabID = tabID
            self.onSetupMenu?(self, tab)
        }
        GObjectSignal.onObjectAndIndex(instance, "page-detached") { [weak self] page, _ in
            guard let self, let page else { return }
            self.pageDetached(OpaquePointer(page))
        }
        GObjectSignal.onObjectAndIndex(instance, "page-attached") { [weak self] page, _ in
            guard let self, let page else { return }
            self.pageAttached(OpaquePointer(page))
        }
        SidebarSignal.onCreateWindow(instance) { [weak self] in
            GLibTimeout.once(after: 0) { [weak self] in self?.onTabDragEnded?() }
            return self?.parkingView()
        }
    }

    // MARK: - Model to view

    /// Makes the pages match the model: removes pages whose tab is gone,
    /// adds a page for each new tab, moves pages into the model's order, and
    /// selects the model's selection. Existing pages keep their children.
    ///
    /// A page out on a drag has no position: the others are ordered around
    /// it, and it is left alone — asking the tab view about a page it does
    /// not hold is a critical — until the drag gives it back, when this
    /// runs again (`pageAttached`).
    func reconcile() {
        guard let project else { return }
        isApplying = true
        defer { isApplying = false }

        for page in orphans where !detached.contains(page) {
            orphans.remove(page)
            close(page)
        }
        let tabs = project.tabs
        let live = Set(tabs.map(\.id))
        for (tabID, page) in pages where !live.contains(tabID) {
            if detached.contains(page) {
                forget(page, tabID: tabID)
                orphans.insert(page)
            } else {
                remove(page, tabID: tabID)
            }
        }
        var position: Int32 = 0
        for tab in tabs {
            let page = pages[tab.id] ?? insertPage(for: tab, project: project, at: position)
            show(tab, on: page)
            guard !detached.contains(page) else { continue }
            if adw_tab_view_get_page_position(tabView, page) != position {
                adw_tab_view_reorder_page(tabView, page, position)
            }
            position += 1
        }
        if let selectedID = project.selectedTabID, let page = pages[selectedID], !detached.contains(page),
           adw_tab_view_get_selected_page(tabView) != page {
            adw_tab_view_set_selected_page(tabView, page)
        }
        gtk_widget_set_visible(tabViewWidget, tabs.isEmpty ? 0 : 1)
        gtk_widget_set_visible(emptyState, tabs.isEmpty ? 1 : 0)
    }

    private func insertPage(for tab: PaneTab, project: Project, at index: Int32) -> OpaquePointer {
        let content = makeTabContent(tab, project)
        // The page's child owns the view showing it, so the view goes when
        // the page does.
        Ownership.attach(content, to: content.widget)
        let position = min(index, adw_tab_view_get_n_pages(tabView))
        let page = adw_tab_view_insert(tabView, content.widget, position)!
        contents[tab.id] = WeakContent(content: content)
        pages[tab.id] = page
        tabIDs[page] = tab.id
        return page
    }

    /// Lets the page go: `close-page` sees it in `removing` and confirms.
    private func remove(_ page: OpaquePointer, tabID: UUID) {
        forget(page, tabID: tabID)
        close(page)
    }

    /// Drops what is known of the page and its tab, leaving the page.
    private func forget(_ page: OpaquePointer, tabID: UUID) {
        contents[tabID] = nil
        pages[tabID] = nil
        tabIDs[page] = nil
        icons[page] = nil
        indicatorPhases[page] = nil
        if menuTabID == tabID { menuTabID = nil }
    }

    private func close(_ page: OpaquePointer) {
        removing.insert(page)
        adw_tab_view_close_page(tabView, page)
        removing.remove(page)
    }

    /// Title (with a split's pane count, `stripTitle`), tooltip, icon, the
    /// agent indicator, and the attention mark of one page.
    ///
    /// libadwaita 1.1's tab has one indicator icon and a "needs attention"
    /// line, and no widget of the app's own: the agent's badge is the
    /// indicator, a still symbolic icon — no spinner, no capsule tint, no
    /// count — and its words go in the tooltip, since the indicator has no
    /// tooltip of its own before 1.2. Blocked and done also light the
    /// attention line, as unsaved edits do.
    private func show(_ tab: PaneTab, on page: OpaquePointer) {
        // Shown, never raw: a program picks its terminal's title.
        let title = tab.shownTitle ?? SidebarText.untitled
        let paneCount = tab.allPanes.count
        let stripTitle = Self.stripTitle(title, paneCount: paneCount)
        if adw_tab_page_get_title(page).map({ String(cString: $0) }) != stripTitle {
            adw_tab_page_set_title(page, stripTitle)
        }
        let agent = agentStatus.rollup(tab.sessions.map(\.id))
        var described = Self.tooltip(for: tab, title: title)
        if paneCount > 1 { described += "\n" + SidebarText.paneCount(paneCount) }
        if let agent { described += "\n" + agent.description }
        // The title property is plain text, but the tooltip is Pango markup.
        let tooltip = Widgets.markupEscaped(described)
        if adw_tab_page_get_tooltip(page).map({ String(cString: $0) }) != tooltip {
            adw_tab_page_set_tooltip(page, tooltip)
        }
        // A file's or a diff's own icon, as macOS's tab: drawn for the
        // strip's scale and the appearance now, 16 points as the tab bar
        // draws its icon. The kind's symbol for the rest, or where file
        // icons cannot be drawn.
        let fileIcon = tab.focusedContent?.fileIconPath.map {
            FileTypeIcons.key(forPath: $0, size: 16, scale: scaleFactor())
        }
        // A browser's page icon, as macOS's tab shows it, while the page
        // has one; its revision tells a new icon from the last.
        var favicon: OpaquePointer?
        var faviconRevision: UInt?
        if case .browser(let browser) = tab.focusedContent {
            favicon = (browser.surface as? BrowserFaviconSource)?.favicon
            faviconRevision = favicon == nil ? nil : browser.faviconRevision
        }
        let icon = TabIcon(kind: ContentKind(tab.focusedContent), file: fileIcon, faviconRevision: faviconRevision)
        if icons[page] != icon {
            icons[page] = icon
            if let favicon {
                adw_tab_page_set_icon(page, favicon)
            } else if let fileIcon, let texture = FileTypeIcons.textureNow(for: fileIcon) {
                // A texture is a GIcon, drawn as it is.
                adw_tab_page_set_icon(page, texture)
            } else {
                let themed = g_themed_icon_new(icon.kind.iconName)!
                adw_tab_page_set_icon(page, themed)
                g_object_unref(UnsafeMutableRawPointer(themed))
            }
        }
        // macOS marks a tab with unsaved edits by a dot; libadwaita's
        // attention mark is the line under the tab, which also lights the
        // strip's edge when the tab is scrolled out of view.
        if indicatorPhases[page] != agent?.phase {
            indicatorPhases[page] = agent?.phase
            if let phase = agent?.phase {
                let icon = g_themed_icon_new(Self.indicatorIconName(phase))!
                adw_tab_page_set_indicator_icon(page, icon)
                g_object_unref(UnsafeMutableRawPointer(icon))
            } else {
                adw_tab_page_set_indicator_icon(page, nil)
            }
        }
        let needsAttention = tab.allContents.contains(where: \.isDirty) || agent?.wantsAttention == true
        if (adw_tab_page_get_needs_attention(page) != 0) != needsAttention {
            adw_tab_page_set_needs_attention(page, needsAttention ? 1 : 0)
        }
    }

    /// Every page shown again: for what the model does not announce, such
    /// as the appearance turning light or dark.
    private func showAll() {
        guard let project, !isTabViewDestroyed else { return }
        for tab in project.tabs {
            if let page = pages[tab.id] { show(tab, on: page) }
        }
    }

    /// The strip's title for a tab of `paneCount` panes: for a split, the
    /// macOS tab's counter — a split glyph and the count — after the title.
    ///
    /// libadwaita 1.1's tab has no room for a widget of the app's own: the
    /// icon says what the focused pane holds and the indicator is the agent's
    /// badge, so the count is text in the title, where it reads as macOS's
    /// does and sits clear of both — the badge at the tab's start, the
    /// unsaved mark under it. The tab fades its title out past 220 pixels,
    /// so a long title is cut short first: the count must not be what fades.
    /// The full title stays in the tooltip.
    static func stripTitle(_ title: String, paneCount: Int) -> String {
        guard paneCount > 1 else { return title }
        let shortened = title.count > maxSplitTitleLength
            ? String(title.prefix(maxSplitTitleLength - 1)) + "…"
            : title
        return "\(shortened)  \(splitGlyph)\u{2009}\(paneCount)"
    }

    /// Characters of a split tab's title kept before the counter: what fits
    /// beside it in a tab at its widest, in GNOME's interface font.
    static let maxSplitTitleLength = 22
    /// U+25EB, a square split down the middle: macOS's `square.split.2x1`.
    static let splitGlyph = "\u{25EB}"

    /// The indicator for each state the badge draws, closest in shape to
    /// the badge: a warning sign, a check, a sync arrow for working, dots
    /// for starting.
    static func indicatorIconName(_ phase: AgentBadgeState.Phase) -> String {
        switch phase {
        case .blocked: "dialog-warning-symbolic"
        case .done: "object-select-symbolic"
        case .working: "emblem-synchronizing-symbolic"
        case .created: "content-loading-symbolic"
        case .idle, .unknown: "dialog-question-symbolic"
        }
    }

    /// The title, and for a file or diff its path, which macOS shows as the
    /// tab's help text; for a browser its page's address, as macOS's pane
    /// header does, with any control character in it visible — in a path as
    /// in an address: a repository names its files. `title` is already
    /// shown (`PaneTab.shownTitle`).
    static func tooltip(for tab: PaneTab, title: String) -> String {
        switch tab.focusedContent {
        case .file(let file): "\(title)\n\(UntrustedText.singleLine(file.path))"
        case .diff(let diff), .compare(let diff): "\(title)\n\(UntrustedText.singleLine(diff.path))"
        case .browser(let browser) where !browser.urlString.isEmpty: "\(title)\n\(UntrustedText.singleLine(browser.urlString))"
        case .session, .browser, nil: title
        }
    }

    // MARK: - View to model

    private func closeRequested(_ page: OpaquePointer) {
        if removing.contains(page) {
            adw_tab_view_close_page_finish(tabView, page, 1)
            return
        }
        // Refused here, every time: the model closes the tab (or keeps it,
        // for unsaved edits) and `reconcile` removes the page after.
        adw_tab_view_close_page_finish(tabView, page, 0)
        guard let project, let tabID = tabIDs[page],
              let tab = project.tabs.first(where: { $0.id == tabID }) else { return }
        project.close(tab)
    }

    private func selectionChanged() {
        guard !isApplying, let project,
              let page = adw_tab_view_get_selected_page(tabView), let tabID = tabIDs[page] else { return }
        project.select(tabID: tabID)
    }

    /// A drag in the tab bar (or its Ctrl+Shift+arrow keys) moved `page` to
    /// `position`. The model's tab now at `position` is the one the moved
    /// tab takes the place of, which is `moveTab`'s meaning — counting only
    /// the tabs whose pages the tab view holds, as its positions do.
    private func reordered(_ page: OpaquePointer, to position: Int) {
        guard !isApplying, let project, let tabID = tabIDs[page] else { return }
        let tabs = project.tabs.filter { tab in pages[tab.id].map { !detached.contains($0) } ?? false }
        guard tabs.indices.contains(position) else { return }
        project.moveTab(tabID, to: tabs[position].id)
    }

    // MARK: - Tabs dragged off the strip

    // libadwaita 1.1's tab bar starts a real drag once a tab is pulled out
    // of the strip (`adw-tab-box.c`, `begin_drag`): it takes the page out of
    // the tab view for the length of the drag, and puts it back when the
    // drag ends — where it was after a cancel, or into whatever tab view
    // `create-window` answers when it was dropped anywhere but a tab bar.
    // A split layout may take the drop meanwhile and merge the tab into its
    // own (`PaneLayoutView.performTabDrop`), so the model can lose the tab
    // while its page is out; the page is then dropped when it comes back,
    // never shown again. Either way the tab is never lost or doubled: the
    // model has it or it does not, and the page follows the model.

    /// The bar took `page` out for a drag. libadwaita has selected a
    /// neighbour in its place; the tab that was showing before the press —
    /// what a macOS drag drops onto — takes it back, so the drop lands
    /// there. Dragging the tab that was showing leaves libadwaita's choice.
    private func pageDetached(_ page: OpaquePointer) {
        guard !removing.contains(page), let tabID = tabIDs[page], let project else { return }
        detached.insert(page)
        guard let previous = selectionAtPress, previous != tabID,
              project.tabs.contains(where: { $0.id == previous }),
              let previousPage = pages[previous], !detached.contains(previousPage) else { return }
        project.select(tabID: previous)
        isApplying = true
        adw_tab_view_set_selected_page(tabView, previousPage)
        isApplying = false
    }

    /// A page is back from a drag: its place in the order, and whether it
    /// is to stay at all, are settled on the next turn — not inside
    /// libadwaita's attach, before its own handlers have seen the page.
    private func pageAttached(_ page: OpaquePointer) {
        guard detached.remove(page) != nil else { return }
        GLibTimeout.once(after: 0) { [weak self] in
            self?.reconcile()
            self?.onTabDragEnded?()
        }
    }

    /// What `create-window` answers: there is no window to tear a tab off
    /// into, so the tab stays. Not nil — libadwaita logs that as a
    /// critical — but a tab view of this object's own, out of any window,
    /// that the page is moved out of again on the next turn (`unpark`).
    private func parkingView() -> OpaquePointer {
        if let parking { return parking }
        let view = adw_tab_view_new()!
        g_object_ref_sink(UnsafeMutableRawPointer(view))
        GObjectSignal.onObjectAndIndex(UnsafeMutableRawPointer(view), "page-attached") { [weak self] _, _ in
            GLibTimeout.once(after: 0) { [weak self] in self?.unpark() }
        }
        parking = view
        return view
    }

    /// Moves each parked page back into the tab view, where the model has
    /// its tab, or closes it there when the tab has left the model.
    func unpark() {
        guard let parking, let project else { return }
        let parked = (0..<adw_tab_view_get_n_pages(parking)).compactMap { adw_tab_view_get_nth_page(parking, $0) }
        for page in parked {
            if let tabID = tabIDs[page], let index = project.tabs.firstIndex(where: { $0.id == tabID }) {
                let before = project.tabs[..<index].filter { tab in
                    pages[tab.id].map { !detached.contains($0) } ?? false
                }
                let position = min(Int32(before.count), adw_tab_view_get_n_pages(tabView))
                // Attaching selects the page, as libadwaita's own return
                // from a cancelled drag does.
                adw_tab_view_transfer_page(parking, page, tabView, position)
            } else {
                if let tabID = tabIDs[page] { forget(page, tabID: tabID) }
                orphans.remove(page)
                detached.remove(page)
                adw_tab_view_close_page(parking, page)
            }
        }
    }

    // MARK: - A tab dropped on a pane

    /// The target for a tab dragged off the strip and over the panes: on the
    /// tab view itself, the only widget libadwaita 1.1 lets a tab in flight
    /// reach — it takes pointer input away from every page's child for the
    /// length of the drag (`AdwTabView:is-transferring-page`). The bar's drag
    /// carries the tab's `AdwTabPage` as a typed value (`adw-tab-box.c`,
    /// `begin_drag`), which names the tab here; each motion and the drop go
    /// on to the shown tab's content in its own coordinates, which merges
    /// the tab into its split (`TabDropTarget`, the split layout's).
    ///
    /// Capture phase, so it answers before libadwaita's own target on the
    /// tab view, which puts a tab dropped there back at the strip's end.
    /// Preloaded, so the tab is known while it hovers. Over no pane it
    /// offers nothing, and a drop there is refused: the strip puts the page
    /// back (`pageAttached`), and the model has changed nothing.
    private func attachTabDropTarget() {
        let target = gtk_drop_target_new(adw_tab_page_get_type(), GDK_ACTION_MOVE)!
        let instance = UnsafeMutableRawPointer(target)
        gtk_drop_target_set_preload(target, 1)
        gtk_event_controller_set_propagation_phase(target, GTK_PHASE_CAPTURE)
        for signal in ["enter", "motion"] {
            GObjectSignal.onDropMotion(instance, signal) { [weak self] x, y in
                guard let self else { return GdkDragAction(rawValue: 0) }
                let source = gtk_drop_target_get_value(target).flatMap(self.tabID(inPageValue:))
                return self.tabDragMoved(to: CGPoint(x: x, y: y), from: source) ? GDK_ACTION_MOVE : GdkDragAction(rawValue: 0)
            }
        }
        GObjectSignal.connect(instance, "leave") { [weak self] in
            self?.clearTabDrop()
        }
        GObjectSignal.onDrop(instance) { [weak self] value, x, y in
            guard let self else { return false }
            guard let source = value.flatMap(self.tabID(inPageValue:)) else {
                self.clearTabDrop()
                return false
            }
            return self.performTabDrop(source, at: CGPoint(x: x, y: y))
        }
        gtk_widget_add_controller(tabViewWidget, target)
    }

    /// The tab whose page `value` holds, when it is one of this project's.
    func tabID(inPageValue value: UnsafePointer<GValue>) -> UUID? {
        guard terminal_value_holds(value, adw_tab_page_get_type()) != 0,
              let page = g_value_get_object(value) else { return nil }
        return tabIDs[OpaquePointer(page)]
    }

    /// The shown tab's content, and `point` of the tab view in its
    /// coordinates.
    private func shownContent(at point: CGPoint) -> (content: any TabDropTarget, point: CGPoint)? {
        guard let selected = project?.selectedTabID, let page = pages[selected], !detached.contains(page),
              let content = contents[selected]?.content as? any TabDropTarget else { return nil }
        var x = 0.0
        var y = 0.0
        guard gtk_widget_translate_coordinates(tabViewWidget, content.widget, point.x, point.y, &x, &y) != 0
        else { return nil }
        return (content, CGPoint(x: x, y: y))
    }

    /// The tab in flight is over `point` of the tab view: the shown tab's
    /// content says whether, and where, it would merge.
    @discardableResult
    func tabDragMoved(to point: CGPoint, from tabID: UUID?) -> Bool {
        guard let (content, local) = shownContent(at: point) else {
            clearTabDrop()
            return false
        }
        if tabDropContent !== content { tabDropContent?.clearTabDrop() }
        tabDropContent = content
        return content.tabDragMoved(to: local, from: tabID)
    }

    /// The tab was dropped at `point` of the tab view.
    @discardableResult
    func performTabDrop(_ tabID: UUID, at point: CGPoint) -> Bool {
        defer { clearTabDrop() }
        guard let (content, local) = shownContent(at: point) else { return false }
        return content.performTabDrop(tabID, at: local)
    }

    func clearTabDrop() {
        tabDropContent?.clearTabDrop()
        tabDropContent = nil
    }

    // MARK: - Lookups

    func page(for tabID: UUID) -> OpaquePointer? { pages[tabID] }
    func tabID(for page: OpaquePointer) -> UUID? { tabIDs[page] }

    /// Page children in strip order.
    var children: [UnsafeMutablePointer<GtkWidget>] {
        (0..<adw_tab_view_get_n_pages(tabView)).compactMap {
            adw_tab_view_get_nth_page(tabView, $0).flatMap { adw_tab_page_get_child($0) }
        }
    }
}

/// Signal shapes only the tabs use, connected through `GObjectSignal`'s
/// generic entry so their closures are owned the same way.
enum SidebarSignal {
    typealias TabViewHandler = @MainActor () -> OpaquePointer?

    /// `AdwTabView::create-window` — `AdwTabView *(AdwTabView *self)` — the
    /// tab view to move a tab dropped outside every tab bar into, owned by
    /// the handler (transfer none).
    @discardableResult
    static func onCreateWindow(_ view: gpointer, _ handler: @escaping TabViewHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gpointer?) -> gpointer? = createWindowThunk
        return GObjectSignal.connect(view, "create-window", thunk: unsafeBitCast(thunk, to: GCallback.self), handler)
    }
}

private nonisolated func createWindowThunk(_ view: gpointer?, _ data: gpointer?) -> gpointer? {
    // Out of the isolated closure as an address: a pointer is not Sendable,
    // though this one never leaves the main thread.
    let address = MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: SidebarSignal.TabViewHandler.self)().map { UInt(bitPattern: $0) } ?? 0
    }
    return UnsafeMutableRawPointer(bitPattern: address)
}

/// A tab's content, which its page's child owns, held without owning it.
private struct WeakContent {
    weak var content: (any ShellView)?
}

/// A page's icon: its content's kind, and the file icon drawn for it, if
/// any, or the browser's page icon by its revision.
private struct TabIcon: Equatable {
    let kind: ContentKind
    let file: FileTypeIcons.Key?
    var faviconRevision: UInt?
}

/// What a tab shows, for its icon.
enum ContentKind: Equatable {
    case terminal, file, browser, diff, compare

    init(_ content: PaneContent?) {
        switch content {
        case .file: self = .file
        case .browser: self = .browser
        case .diff: self = .diff
        case .compare: self = .compare
        case .session, nil: self = .terminal
        }
    }

    var iconName: String {
        switch self {
        case .terminal: "utilities-terminal-symbolic"
        case .file: "text-x-generic-symbolic"
        case .browser: "web-browser-symbolic"
        case .diff: "document-edit-symbolic"
        case .compare: "view-dual-symbolic"
        }
    }
}

/// The empty states macOS shows in the content area: an icon, what is
/// missing, a button to fix it, and the key that does the same.
enum EmptyState {
    static func make(
        title: String, buttonLabel: String, command: CommandID, action: @escaping @MainActor () -> Void
    ) -> UnsafeMutablePointer<GtkWidget> {
        let page = adw_status_page_new()!
        let status = terminal_gtk_adw_status_page(UnsafeMutableRawPointer(page))
        adw_status_page_set_icon_name(status, "utilities-terminal-symbolic")
        adw_status_page_set_title(status, title)
        let button = Widgets.button(label: buttonLabel, classes: ["pill", CSSClass.suggestedAction], action: action)
        gtk_widget_set_halign(button, GTK_ALIGN_CENTER)
        var children = [button]
        if let accel = Command.named(command)?.accelerators.first, let key = ActionTable.label(forAccel: accel) {
            children.append(Widgets.label(key, classes: [CSSClass.dimLabel, CSSClass.caption], xalign: 0.5))
        }
        adw_status_page_set_child(status, Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 8, children))
        let widget = terminal_gtk_widget(UnsafeMutableRawPointer(page))!
        gtk_widget_set_vexpand(widget, 1)
        return widget
    }
}
