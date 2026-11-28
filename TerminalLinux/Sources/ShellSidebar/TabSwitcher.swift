//
//  TabSwitcher.swift
//  TerminalLinux
//
//  The interaction and overlay of terminal/TabSwitcherView.swift
//  (`TabSwitcherController`, `TabSwitcherOverlay`) at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import WorkspaceModel

/// Ctrl+Tab: hold Control, press Tab to walk the selected project's tabs in
/// most-recently-used order, let go of Control to switch to the highlighted
/// one. Escape, a click elsewhere, or the window losing focus cancels;
/// clicking a card switches to it at once. Ctrl+Shift+Tab walks backwards.
///
/// macOS's grid of cards, in a popover centred over the tabs: at most five
/// a row, as many as the window's width fits, scrolling past its height.
/// Each card is a thumbnail of the tab's split layout over its icon, title
/// and unsaved dot (`TabSwitcherCard`). A terminal's tile shows the last
/// lines of its screen, read through `readPaneText` — one terminal per
/// main-loop turn once the cards are up, as macOS reads them, so opening
/// never waits on every terminal at once; what was read last time shows
/// meanwhile.
///
/// How the keys reach it: Ctrl+Tab and Ctrl+Shift+Tab are application
/// accelerators (`tab-switcher`, `tab-switcher-prev` in the command table),
/// which run the workspace hooks the tabs view installs, so every press
/// calls `step(reverse:)` before the terminal sees it. An accelerator never
/// sees a key's release, so while the switcher is open a capture-phase key
/// controller on the window watches for Control going up — and, in case
/// that release is missed (Control let go while another window had the
/// keyboard), a 40 ms poll of the keyboard's modifier state commits too.
/// The popover does not take the keyboard (no autohide), so the terminal
/// keeps focus throughout and nothing reports a focus change mid-gesture.
///
/// Opened with Control not held — a quick tap, the palette, the CLI pressing
/// the key — it commits at once: the previous tab, as one Ctrl+Tab toggles
/// between the last two tabs on macOS.
///
/// Ownership: owned by the `ProjectTabsView`; the popover is a child of the
/// tabs view's widget, which unparents it at dispose. Closures capture the
/// switcher weakly.
final class TabSwitcher {
    private let workspace: Workspace
    private let anchor: UnsafeMutablePointer<GtkWidget>

    /// Whether Control is down now. The keyboard device's state by default;
    /// a test sets it, having no keyboard to hold.
    var isControlHeld: @MainActor () -> Bool

    /// A few lines of a terminal's visible text, for its tile: the surface's
    /// own snapshot of its screen, as the automation's `pane.read` takes it.
    /// Untrusted whatever it returns — `TabSwitcherPreview` bounds and
    /// cleans it. A test stands in for it.
    var readPaneText: @MainActor (TerminalSession) -> String? = { session in
        session.surface?.readVisibleText(
            maxLines: TabSwitcherPreview.terminalLines, maxColumns: TabSwitcherPreview.terminalColumns
        )
    }

    private(set) weak var project: Project?
    /// Recency order taken when the switcher opened, frozen for the whole
    /// gesture so cards never reshuffle under the highlight; a tab that
    /// closes meanwhile leaves it (`tabsChanged`). One card per entry.
    private(set) var orderedTabIDs: [UUID] = []
    private(set) var highlightedTabID: UUID?
    private var originalTabID: UUID?

    private(set) var popover: UnsafeMutablePointer<GtkWidget>?
    private(set) var flowBox: UnsafeMutablePointer<GtkWidget>?
    private var scroller: UnsafeMutablePointer<GtkWidget>?
    /// The cards as last filled, in the flow box's order.
    private(set) var cards: [TabSwitcherCard] = []
    /// Each terminal's text as last read, by session ID: shown at once when
    /// the switcher opens again, then read afresh.
    private(set) var terminalPreviews: [UUID: String] = [:]
    /// Bumped whenever the switcher opens or closes, so the reads one
    /// opening queued stop with it.
    private var previewGeneration = 0
    /// The key controller on the window while open, with a reference of the
    /// switcher's own (see `unwatchWindow`).
    private(set) var windowKeys: OpaquePointer?
    /// The window being watched, as a GLib weak pointer: nil once it is
    /// finalized. Allocated for the switcher's life, since GLib holds its
    /// address.
    private let watchedWindow = UnsafeMutablePointer<gpointer?>.allocate(capacity: 1)
    private var activeHandler: gulong = 0
    private var poll: GLibTimeout?

    var isOpen: Bool { project != nil }

    init(workspace: Workspace, anchor: UnsafeMutablePointer<GtkWidget>) {
        self.workspace = workspace
        self.anchor = anchor
        watchedWindow.initialize(to: nil)
        isControlHeld = { false }
        isControlHeld = { [weak self] in self.map { Self.controlIsDown(on: $0.anchor) } ?? false }
    }

    /// One press of Ctrl+Tab (or Ctrl+Shift+Tab with `reverse`): opens the
    /// switcher on the previous tab (or the oldest), or moves the highlight.
    func step(reverse: Bool) {
        guard let project = workspace.selectedProject, project.tabs.count > 1,
              let selectedID = project.selectedTabID else { return }

        if !isOpen || self.project !== project {
            self.project = project
            originalTabID = selectedID
            orderedTabIDs = project.tabsByRecency.map(\.id)
            highlightedTabID = orderedTabIDs[reverse ? orderedTabIDs.count - 1 : 1]
            guard isControlHeld() else {
                commit()
                return
            }
            present()
            return
        }

        let order = orderedTabIDs.filter { id in project.tabs.contains { $0.id == id } }
        guard let current = highlightedTabID, let index = order.firstIndex(of: current) else {
            cancel()
            return
        }
        highlightedTabID = order[(index + (reverse ? -1 : 1) + order.count) % order.count]
        showHighlight()
    }

    /// Switches to the highlighted tab and closes. Does nothing to the
    /// selection when something else changed it since the switcher opened,
    /// or when the highlighted tab has closed.
    func commit() {
        let project = self.project
        let target = highlightedTabID
        let original = originalTabID
        dismiss()
        guard let project, let target, project.selectedTabID == original,
              project.tabs.contains(where: { $0.id == target }) else { return }
        project.select(tabID: target)
    }

    /// A Control key went up. Holding both, letting go of one leaves Control
    /// held, and macOS finishes only once the Control flag clears — so this
    /// commits only when the keyboard no longer holds Control at all.
    ///
    /// The release itself cannot say: its state is the one before the key
    /// went up, and on X11 the keyboard's modifier state is updated by a
    /// separate XKB event the server sends just after, so at the release
    /// Control still reads as held. Asked again once that has been handled,
    /// it reads true only while another Control key is down; the 40 ms poll
    /// stays the backstop.
    func controlKeyReleased() {
        guard isOpen else { return }
        guard isControlHeld() else {
            commit()
            return
        }
        GLibTimeout.once(after: 0) { [weak self] in
            guard let self, self.isOpen, !self.isControlHeld() else { return }
            self.commit()
        }
    }

    /// Closes without changing the selection.
    func cancel() {
        dismiss()
    }

    /// A card was clicked: switch to it now.
    func choose(_ tabID: UUID) {
        let project = self.project
        dismiss()
        project?.select(tabID: tabID)
    }

    /// The project's tabs changed while the switcher is open: a closed tab
    /// leaves the grid (macOS redraws its overlay from the live tabs the
    /// same way), and a highlight on it moves to the tab that took its
    /// card, or the last. Fewer than two tabs left is nothing to switch
    /// between, which cancels. New tabs stay out, so cards never reshuffle
    /// under the highlight; titles, icons and layouts follow.
    func tabsChanged() {
        guard let project else { return }
        let live = Set(project.tabs.map(\.id))
        let remaining = orderedTabIDs.filter(live.contains)
        guard remaining.count > 1 else {
            cancel()
            return
        }
        if let highlightedTabID, !live.contains(highlightedTabID) {
            let index = orderedTabIDs.firstIndex(of: highlightedTabID) ?? 0
            let survivorsBefore = orderedTabIDs[..<index].filter(live.contains).count
            self.highlightedTabID = remaining[min(survivorsBefore, remaining.count - 1)]
        }
        orderedTabIDs = remaining
        guard let flowBox, cardModels(of: project) != cards.map(\.card) else { return }
        fillCards(flowBox)
        showHighlight()
    }

    // MARK: - Presentation

    private func present() {
        TabSwitcherStyle.sheet.installOnce()
        let (popover, flowBox) = makePopoverIfNeeded()
        if let project {
            // A content gone since the last opening takes its text with it.
            let live = Set(project.tabs.flatMap(\.sessions).map(\.id))
            terminalPreviews = terminalPreviews.filter { live.contains($0.key) }
        }
        fillCards(flowBox)
        showHighlight()
        watchWindow()
        poll?.cancel()
        poll = GLibTimeout(milliseconds: 40) { [weak self] in
            guard let self, self.isOpen else { return false }
            if self.isControlHeld() { return true }
            self.commit()
            return false
        }
        // Nothing to show on when the tabs are not on screen; the gesture
        // still works, and commits on release as usual.
        if gtk_widget_get_mapped(anchor) != 0 {
            // Centred over the tabs, as the macOS overlay is.
            let height = TabSwitcherStyle.gridHeight(
                count: cards.count, columns: columns, available: gtk_widget_get_height(anchor)
            )
            gtk_scrolled_window_set_max_content_height(terminal_gtk_scrolled_window(scroller), height)
            var rect = GdkRectangle(
                x: gtk_widget_get_width(anchor) / 2,
                y: max(0, (gtk_widget_get_height(anchor) - height) / 2 - TabSwitcherStyle.gridInset), width: 1, height: 1
            )
            gtk_popover_set_pointing_to(terminal_gtk_popover(popover), &rect)
            gtk_popover_set_position(terminal_gtk_popover(popover), GTK_POS_BOTTOM)
            gtk_popover_popup(terminal_gtk_popover(popover))
            // Once the grid has its size: the highlight in view.
            GLibTimeout.once(after: 0) { [weak self] in self?.scrollToHighlight() }
        }
        readPreviews()
    }

    private func dismiss() {
        project = nil
        highlightedTabID = nil
        originalTabID = nil
        orderedTabIDs = []
        previewGeneration += 1
        poll?.cancel()
        poll = nil
        unwatchWindow()
        if let popover, gtk_widget_get_visible(popover) != 0 {
            gtk_popover_popdown(terminal_gtk_popover(popover))
        }
    }

    private func makePopoverIfNeeded() -> (UnsafeMutablePointer<GtkWidget>, UnsafeMutablePointer<GtkWidget>) {
        if let popover, let flowBox { return (popover, flowBox) }
        let flowBox = gtk_flow_box_new()!
        let box = terminal_gtk_flow_box(flowBox)
        gtk_flow_box_set_selection_mode(box, GTK_SELECTION_SINGLE)
        gtk_flow_box_set_homogeneous(box, 1)
        gtk_flow_box_set_activate_on_single_click(box, 1)
        gtk_widget_set_valign(flowBox, GTK_ALIGN_START)
        Widgets.addClasses(flowBox, [TabSwitcherStyle.switcher])
        Widgets.setAccessibleLabel(flowBox, SidebarText.tabSwitcher)
        GObjectSignal.onObject(flowBox, "child-activated") { [weak self] child in
            guard let self, let child else { return }
            let index = Int(gtk_flow_box_child_get_index(child.assumingMemoryBound(to: GtkFlowBoxChild.self)))
            guard self.cards.indices.contains(index) else { return }
            self.choose(self.cards[index].card.tabID)
        }

        let scroller = gtk_scrolled_window_new()!
        let scrolled = terminal_gtk_scrolled_window(scroller)
        gtk_scrolled_window_set_policy(scrolled, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_propagate_natural_width(scrolled, 1)
        gtk_scrolled_window_set_propagate_natural_height(scrolled, 1)
        gtk_scrolled_window_set_child(scrolled, flowBox)

        let popover = gtk_popover_new()!
        let gtkPopover = terminal_gtk_popover(popover)
        // No autohide: an autohiding popover grabs the keyboard, which would
        // take focus from the terminal for the length of the gesture.
        gtk_popover_set_autohide(gtkPopover, 0)
        gtk_popover_set_has_arrow(gtkPopover, 0)
        gtk_popover_set_child(gtkPopover, scroller)
        Widgets.setAccessibleLabel(popover, SidebarText.tabSwitcher)
        gtk_widget_set_parent(popover, anchor)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            // Closed by GTK rather than by `dismiss` (which clears the state
            // first): treat it as a cancel.
            if self?.isOpen == true { self?.cancel() }
        }
        // The tabs view's widget going takes the popover and the cards with
        // it, the switcher maybe a little later: nothing may touch them.
        GObjectSignal.connect(popover, "destroy") { [weak self] in
            guard let self else { return }
            self.popover = nil
            self.flowBox = nil
            self.scroller = nil
            cards = []
            dismiss()
        }
        self.popover = popover
        self.flowBox = flowBox
        self.scroller = scroller
        return (popover, flowBox)
    }

    /// The cards `orderedTabIDs` calls for now; every ID must be a tab of
    /// `project`, as `step` and `tabsChanged` keep it.
    private func cardModels(of project: Project) -> [TabCard] {
        orderedTabIDs.compactMap { tabID in
            guard let index = project.tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
            return TabCard(tab: project.tabs[index], index: index)
        }
    }

    /// Cards per row for the grid as now filled.
    private var columns: Int {
        TabSwitcherStyle.columns(count: cards.count, available: gtk_widget_get_width(anchor))
    }

    private func fillCards(_ flowBox: UnsafeMutablePointer<GtkWidget>) {
        let box = terminal_gtk_flow_box(flowBox)
        while let child = gtk_flow_box_get_child_at_index(box, 0) {
            gtk_flow_box_remove(box, terminal_gtk_widget(UnsafeMutableRawPointer(child)))
        }
        cards = []
        guard let project else { return }
        for model in cardModels(of: project) {
            guard let tab = project.tabs.first(where: { $0.id == model.tabID }) else { continue }
            let card = TabSwitcherCard(card: model, tab: tab, previews: terminalPreviews)
            gtk_flow_box_append(box, card.widget)
            if let child = gtk_widget_get_parent(card.widget) {
                Widgets.setAccessibleLabel(child, model.accessibleLabel)
            }
            cards.append(card)
        }
        let columns = UInt32(columns)
        gtk_flow_box_set_min_children_per_line(box, columns)
        gtk_flow_box_set_max_children_per_line(box, columns)
    }

    private func showHighlight() {
        guard let flowBox, let highlightedTabID,
              let index = cards.firstIndex(where: { $0.card.tabID == highlightedTabID }),
              let child = gtk_flow_box_get_child_at_index(terminal_gtk_flow_box(flowBox), Int32(index))
        else { return }
        gtk_flow_box_select_child(terminal_gtk_flow_box(flowBox), child)
        scrollToHighlight()
    }

    /// Scrolls the grid so the highlighted card is in view, centred where
    /// it can be, as the macOS overlay keeps it.
    private func scrollToHighlight() {
        guard let flowBox, let scroller, let highlightedTabID,
              let index = cards.firstIndex(where: { $0.card.tabID == highlightedTabID }),
              let child = gtk_flow_box_get_child_at_index(terminal_gtk_flow_box(flowBox), Int32(index)),
              let adjustment = gtk_scrolled_window_get_vadjustment(terminal_gtk_scrolled_window(scroller))
        else { return }
        var bounds = graphene_rect_t()
        guard gtk_widget_compute_bounds(terminal_gtk_widget(UnsafeMutableRawPointer(child)), flowBox, &bounds) != 0
        else { return }
        let page = gtk_adjustment_get_page_size(adjustment)
        let target = Double(bounds.origin.y) + Double(bounds.size.height) / 2 - page / 2
        let upper = gtk_adjustment_get_upper(adjustment) - page
        gtk_adjustment_set_value(adjustment, min(max(0, target), max(0, upper)))
    }

    /// Reads each terminal's text, one per main-loop turn, and shows it on
    /// its tile as it comes: macOS's preview refresh. The reads stop when
    /// the switcher closes or opens again.
    private func readPreviews() {
        previewGeneration += 1
        let generation = previewGeneration
        let sessionIDs = cards.flatMap(\.terminals.keys)
        func readNext(_ remaining: ArraySlice<UUID>) {
            guard let sessionID = remaining.first else { return }
            GLibTimeout.once(after: 0) { [weak self] in
                guard let self, self.previewGeneration == generation, let project = self.project else { return }
                if let session = project.tabs.lazy.flatMap(\.sessions).first(where: { $0.id == sessionID }),
                   let raw = self.readPaneText(session) {
                    let text = TabSwitcherPreview.terminalText(raw)
                    // A blank screen keeps the tile's icon and title.
                    if !text.isEmpty, self.terminalPreviews[sessionID] != text {
                        self.terminalPreviews[sessionID] = text
                        for card in self.cards { card.showTerminalText(text, for: sessionID) }
                    }
                }
                readNext(remaining.dropFirst())
            }
        }
        readNext(sessionIDs[...])
    }

    /// The cards' titles, in the grid's order, as shown.
    var cardTitles: [String] {
        cards.map { gtk_label_get_text(terminal_gtk_label($0.titleLabel)).map { String(cString: $0) } ?? "" }
    }

    /// The highlighted card's position, as the flow box selects it.
    var selectedCard: Int? {
        guard let flowBox, let selected = gtk_flow_box_get_selected_children(terminal_gtk_flow_box(flowBox)) else {
            return nil
        }
        defer { g_list_free(selected) }
        guard let child = selected.pointee.data else { return nil }
        return Int(gtk_flow_box_child_get_index(child.assumingMemoryBound(to: GtkFlowBoxChild.self)))
    }

    // MARK: - Watching Control

    /// While open: Control's release on the window commits, Escape cancels,
    /// and the window losing focus cancels — as macOS cancels when its
    /// window resigns key.
    private func watchWindow() {
        unwatchWindow()
        guard let root = gtk_widget_get_root(anchor) else { return }
        let window = terminal_gtk_widget(UnsafeMutableRawPointer(root))!
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyReleased(keys) { [weak self] keyval, _, _ in
            guard keyval == UInt32(GDK_KEY_Control_L) || keyval == UInt32(GDK_KEY_Control_R) else { return }
            self?.controlKeyReleased()
        }
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, state in
            guard let self, self.isOpen else { return false }
            switch Int32(keyval) {
            case GDK_KEY_Escape:
                self.cancel()
                return true
            case GDK_KEY_Tab, GDK_KEY_ISO_Left_Tab, GDK_KEY_KP_Tab:
                // Normally the accelerator has taken Tab already; this is in
                // case a widget above the terminal kept it from running.
                guard state.rawValue & GDK_CONTROL_MASK.rawValue != 0 else { return false }
                let reverse = state.rawValue & GDK_SHIFT_MASK.rawValue != 0 || Int32(keyval) == GDK_KEY_ISO_Left_Tab
                self.step(reverse: reverse)
                return true
            default:
                return false
            }
        }
        g_object_ref(UnsafeMutableRawPointer(keys))
        gtk_widget_add_controller(window, keys)
        windowKeys = keys
        watchedWindow.pointee = UnsafeMutableRawPointer(window)
        g_object_add_weak_pointer(terminal_gtk_object(window), watchedWindow)
        activeHandler = GObjectSignal.onNotify(window, property: "is-active") { [weak self] in
            guard let self, let window = self.watchedWindow.pointee,
                  terminal_object_is_a(window, gtk_window_get_type()) != 0,
                  gtk_window_is_active(terminal_gtk_window(window)) == 0 else { return }
            self.cancel()
        }
    }

    /// Takes the controller and the `is-active` handler off the window.
    ///
    /// Safe at any point of the window's life, which `deinit` needs: the
    /// switcher goes when the tabs view's widget is finalized, which can be
    /// during the window's own disposal or after the window is gone. The
    /// window is held through a GLib weak pointer, so it reads nil once
    /// finalized, and the controller through a reference of the switcher's
    /// own, so it can be asked whether it is still on the window — GTK
    /// removes every controller from a widget it disposes.
    private func unwatchWindow() {
        let window = watchedWindow.pointee.map { $0.assumingMemoryBound(to: GtkWidget.self) }
        if let windowKeys {
            if let window, gtk_event_controller_get_widget(windowKeys) == window {
                gtk_widget_remove_controller(window, windowKeys)
            }
            g_object_unref(UnsafeMutableRawPointer(windowKeys))
        }
        if let window {
            if activeHandler != 0, g_signal_handler_is_connected(window, activeHandler) != 0 {
                g_signal_handler_disconnect(window, activeHandler)
            }
            g_object_remove_weak_pointer(terminal_gtk_object(window), watchedWindow)
        }
        windowKeys = nil
        activeHandler = 0
        watchedWindow.pointee = nil
    }

    deinit {
        MainActor.assumeIsolated {
            poll?.cancel()
            unwatchWindow()
            watchedWindow.deallocate()
        }
    }

    /// The keyboard's modifier state as GDK last heard it from the server.
    private static func controlIsDown(on widget: UnsafeMutablePointer<GtkWidget>) -> Bool {
        guard let display = gtk_widget_get_display(widget),
              let seat = gdk_display_get_default_seat(display),
              let keyboard = gdk_seat_get_keyboard(seat) else { return false }
        return gdk_device_get_modifier_state(keyboard).rawValue & GDK_CONTROL_MASK.rawValue != 0
    }
}
