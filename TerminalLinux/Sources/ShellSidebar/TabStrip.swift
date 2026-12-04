//
//  TabStrip.swift
//  TerminalLinux
//
//  The tab strip of terminal/ContentView.swift (`SessionTabsView`) and its
//  drag (`TabSplitDragCoordinator`) at 776b0ae, in GTK widgets.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// One project's tabs, left-aligned in the header bar, then a "+" for a new
/// session: the macOS `SessionTabsView`. A tab is as wide as its title (up
/// to a cap), rounded, tinted when selected; the strip scrolls sideways
/// when the tabs outgrow it, with a fade at each edge that hides tabs, and
/// keeps the selected tab in view.
///
/// It replaces libadwaita's tab bar, which looks and behaves like GNOME's
/// tabs rather than the app's, cannot hold a rename field, and in 1.1
/// detaches a page from its tab view for every drag out of the strip.
///
/// Gestures, all on the box that holds the tabs, never on a tab — a drag
/// that reorders the tabs moves them under the pointer, and the box does
/// not move:
/// - a press and release without moving selects the tab, as macOS's
///   button does;
/// - a drag reorders at once as the pointer crosses another tab, and over
///   the panes below offers the dragged tab to the shown tab's split,
///   which merges it where it is dropped — macOS's direct drag, which
///   starts no drag-and-drop session, so neither the window manager nor
///   the header's window handle can claim it;
/// - a secondary click opens the tab's menu (`onMenu`).
///
/// The model decides everything: a click, a reorder, a close and a rename
/// are all model calls, and the strip shows the model (`reconcile`).
///
/// Ownership: `widget` owns this object (`Ownership.attach`), and the tabs
/// view keeps it too, so it may outlive its widgets: once `widget` is
/// destroyed the strip drops its items and touches GTK no more. The project
/// is held weakly; the hooks are the tabs view's, holding it weakly.
final class TabStrip {
    let widget: UnsafeMutablePointer<GtkWidget>
    /// The tabs, in the model's order.
    let box: UnsafeMutablePointer<GtkWidget>
    let scroller: UnsafeMutablePointer<GtkWidget>
    let newSessionButton: UnsafeMutablePointer<GtkWidget>
    private let leadingFade: UnsafeMutablePointer<GtkWidget>
    private let trailingFade: UnsafeMutablePointer<GtkWidget>

    private(set) weak var project: Project?
    /// The scale the strip's icons are drawn for: the strip's. Tests stand
    /// in for a display of another scale.
    lazy var scaleFactor: @MainActor () -> Int32 = { [unowned self] in gtk_widget_get_scale_factor(widget) }
    private(set) var items: [UUID: TabStripItem] = [:]
    /// `widget` was destroyed: there is nothing left to show the model in.
    private var isGone = false
    /// Tab IDs in the order the box holds their items.
    private(set) var order: [UUID] = []
    let agentStatus: AgentStatusSource

    /// The tab whose name is being edited.
    private(set) var renamingTabID: UUID?
    /// The field's text as the rename began: a commit of the same text
    /// changes nothing (`endRename`).
    private var renameStartText: String?
    /// What had the keyboard as the rename began — the terminal, as a rule
    /// — to give it back to when the field goes. Weak: the pane may close
    /// meanwhile.
    private var focusBeforeRename = GWeakRef()
    /// Keeps the selected tab in view after the strip's geometry changed —
    /// a resize, a title grown — once GTK has laid the tabs out again.
    private let revealIdle = GLibIdle(priority: G_PRIORITY_DEFAULT_IDLE)
    /// Steps the strip toward a hidden end while a dragged tab is held at
    /// its edge, the pointer still.
    private var edgeScroll: GLibTimeout?
    /// The user scrolled the strip themselves: what they scrolled to stays
    /// until the selection changes, not undone by a title growing.
    private var userScrolled = false

    /// A press on a tab, until it is released: a click if it never moved
    /// past `dragThreshold`, else a drag.
    private(set) var press: Press?
    struct Press {
        let tabID: UUID
        let start: CGPoint
        var isDragging = false
        /// The tab has moved in the model since the press.
        var didReorder = false
    }

    /// The shown tab's content under a dragged tab, as the tabs view finds
    /// it: `point` is in `widget`'s coordinates. True when a drop there
    /// would merge the tab into the shown tab's split.
    var onTabDragMoved: (@MainActor (_ point: CGPoint, _ widget: UnsafeMutablePointer<GtkWidget>, _ tabID: UUID) -> Bool)?
    /// The dragged tab was let go there: true when it merged.
    var onTabDrop: (@MainActor (_ point: CGPoint, _ widget: UnsafeMutablePointer<GtkWidget>, _ tabID: UUID) -> Bool)?
    /// The drag left the panes, or ended: nothing shows where it would go.
    var onTabDragCleared: (@MainActor () -> Void)?
    /// A secondary click on tab `tabID`, at `point` of `box`.
    var onMenu: (@MainActor (_ tabID: UUID, _ point: CGPoint) -> Void)?
    /// The rename ended, the field gone: where the keyboard goes next.
    var onRenameEnded: (@MainActor () -> Void)?

    /// How far a press travels before it is a drag: macOS's
    /// `DragGesture(minimumDistance: 4)`.
    static let dragThreshold: CGFloat = 4

    init(agentStatus: AgentStatusSource, newSession: @escaping @MainActor () -> Void) {
        TabStripStyle.sheet.installOnce()
        self.agentStatus = agentStatus

        // A tab list to a screen reader, holding the items' tabs.
        box = terminal_box_new_with_role(GTK_ORIENTATION_HORIZONTAL, Int32(TabStripStyle.spacing), GTK_ACCESSIBLE_ROLE_TAB_LIST)
        Widgets.addClasses(box, [TabStripStyle.tabs])
        Widgets.setAccessibleLabel(box, SidebarText.tabs)
        gtk_widget_set_valign(box, GTK_ALIGN_CENTER)
        scroller = gtk_scrolled_window_new()!
        let scrolled = terminal_gtk_scrolled_window(scroller)
        // Scrolls sideways, with no scrollbar — macOS's strip shows none —
        // and no width of its own beyond the tabs': the "+" sits right after
        // the last tab until the strip runs out of room.
        gtk_scrolled_window_set_policy(scrolled, GTK_POLICY_EXTERNAL, GTK_POLICY_NEVER)
        gtk_scrolled_window_set_propagate_natural_width(scrolled, 1)
        gtk_scrolled_window_set_child(scrolled, box)

        leadingFade = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [TabStripStyle.fade, TabStripStyle.fadeLeading])
        trailingFade = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [TabStripStyle.fade, TabStripStyle.fadeTrailing])
        for (fade, align) in [(leadingFade, GTK_ALIGN_START), (trailingFade, GTK_ALIGN_END)] {
            gtk_widget_set_halign(fade, align)
            gtk_widget_set_can_target(fade, 0)
            gtk_widget_set_visible(fade, 0)
        }
        let overlay = gtk_overlay_new()!
        gtk_overlay_set_child(terminal_gtk_overlay(overlay), scroller)
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), leadingFade)
        gtk_overlay_add_overlay(terminal_gtk_overlay(overlay), trailingFade)

        newSessionButton = Widgets.button(
            icon: "list-add-symbolic", tooltip: Self.newSessionTooltip, accessibleLabel: SidebarText.newSession,
            classes: [CSSClass.flat, TabStripStyle.newSession], action: newSession
        )
        gtk_widget_set_valign(newSessionButton, GTK_ALIGN_CENTER)
        gtk_widget_set_focus_on_click(newSessionButton, 0)

        let row = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [overlay, newSessionButton])
        gtk_widget_set_halign(row, GTK_ALIGN_START)
        // The strip takes the header's free width, and what the tabs leave
        // of it is the header's — a press there moves the window.
        widget = Widgets.box(GTK_ORIENTATION_HORIZONTAL, [row], classes: [TabStripStyle.strip])
        gtk_widget_set_hexpand(widget, 1)

        g_weak_ref_init(&focusBeforeRename, nil)
        Ownership.attach(self, to: widget)
        GObjectSignal.connect(widget, "destroy") { [weak self] in self?.widgetDestroyed() }
        attachGestures()
        let adjustment = gtk_scrolled_window_get_hadjustment(scrolled)!
        for property in ["value", "upper", "page-size"] {
            GObjectSignal.onNotify(UnsafeMutableRawPointer(adjustment), property: property) { [weak self] in
                guard let self else { return }
                self.updateFades()
                // The strip resized, or a tab in it: the selected tab may
                // have gone under a fade. Not while a drag holds the
                // scrolling, nor for a scroll the user made.
                if property != "value", self.press == nil, !self.userScrolled { self.revealSelectedSoon() }
            }
        }
    }

    /// The strip's widgets are going: a drag or a rename in flight ends
    /// with nothing applied, and from here on nothing touches them.
    ///
    /// A drag's highlight on the panes is not cleared: they are the same
    /// window's, going with it.
    private func widgetDestroyed() {
        isGone = true
        edgeScroll?.cancel()
        edgeScroll = nil
        revealIdle.cancel()
        press = nil
        lastDragPoint = nil
        renamingTabID = nil
        renameStartText = nil
        items.removeAll()
        order = []
        project = nil
    }

    /// "New Session (Alt+T)": the action and its key, as macOS's
    /// "New Session (⌘T)".
    private static var newSessionTooltip: String {
        guard let accel = Command.named(.newSession)?.accelerators.first,
              let label = ActionTable.label(forAccel: accel) else { return SidebarText.newSession }
        return "\(SidebarText.newSession) (\(label))"
    }

    // MARK: - Showing the model

    /// Shows `project`'s tabs — none for nil — in its order, its selection
    /// selected. Items are kept per tab and reused, so a reorder moves the
    /// same widgets and a title change touches one label.
    func show(_ project: Project?) {
        guard !isGone else { return }
        if project !== self.project {
            endRename(apply: true)
            cancelPress()
            self.project = project
        }
        let tabs = project?.tabs ?? []
        let live = Set(tabs.map(\.id))
        for (tabID, item) in items where !live.contains(tabID) {
            if renamingTabID == tabID { endRename(apply: true) }
            if press?.tabID == tabID { cancelPress() }
            gtk_box_remove(terminal_gtk_box(box), item.root)
            items[tabID] = nil
        }
        let wasSelected = selectedTabID
        // Another tab selected — Ctrl+Tab, a click in the sidebar — commits
        // a rename, as macOS's field ends when the tab it is in loses it.
        if renamingTabID != nil, let wasSelected, project?.selectedTabID != wasSelected {
            endRename(apply: true)
        }
        let scale = scaleFactor()
        var previous: UnsafeMutablePointer<GtkWidget>?
        for tab in tabs {
            let item = items[tab.id] ?? addItem(for: tab.id)
            item.show(
                tab, isSelected: tab.id == project?.selectedTabID,
                agent: agentStatus.rollup(tab.sessions.map(\.id)), scale: scale
            )
            // Moved only when out of place: a reorder moves one widget.
            if gtk_widget_get_prev_sibling(item.root) != previous {
                gtk_box_reorder_child_after(terminal_gtk_box(box), item.root, previous)
            }
            previous = item.root
        }
        let reordered = order != tabs.map(\.id)
        order = tabs.map(\.id)
        gtk_widget_set_sensitive(newSessionButton, project == nil ? 0 : 1)
        if let selected = project?.selectedTabID, selected != wasSelected {
            userScrolled = false
            revealSoon(selected)
        } else if reordered, press == nil, !userScrolled {
            // A reorder keeps the strip's width, so the adjustment says
            // nothing; the selected tab may still have moved out of view.
            revealSelectedSoon()
        }
    }

    /// The selection the box last showed.
    private var selectedTabID: UUID? {
        items.first { $0.value.isSelected }?.key
    }

    /// Icons drawn again: the appearance or the display's scale changed.
    func redrawIcons() {
        guard !isGone, let project else { return }
        let scale = scaleFactor()
        for tab in project.tabs {
            items[tab.id]?.showIcon(for: tab, scale: scale, force: true)
        }
    }

    private func addItem(for tabID: UUID) -> TabStripItem {
        let item = TabStripItem(tabID: tabID) { [weak self] in
            guard let self, let project, let tab = project.tabs.first(where: { $0.id == tabID }) else { return }
            project.close(tab)
        }
        // Hover shows the close button, as macOS's `onHover`.
        let motion = gtk_event_controller_motion_new()!
        GObjectSignal.onPoint(UnsafeMutableRawPointer(motion), "enter") { [weak item] _, _ in item?.setHovering(true) }
        GObjectSignal.connect(UnsafeMutableRawPointer(motion), "leave") { [weak item] in item?.setHovering(false) }
        gtk_widget_add_controller(item.root, motion)
        connectRename(item)
        gtk_box_append(terminal_gtk_box(box), item.root)
        items[tabID] = item
        return item
    }

    // MARK: - Keeping the selected tab in view

    /// Scrolls the least distance that shows `tabID` clear of the fades,
    /// once the box has been laid out with it: an idle of default priority
    /// runs after GTK's layout, where a timeout would run before it.
    private func revealSoon(_ tabID: UUID) {
        GLibIdle.once(priority: G_PRIORITY_DEFAULT_IDLE) { [weak self] in self?.reveal(tabID) }
    }

    /// `revealSoon` for whichever tab is selected then; any number of calls
    /// in a turn reveal once.
    private func revealSelectedSoon() {
        revealIdle.schedule { [weak self] in
            guard let self, let selected = self.project?.selectedTabID else { return }
            self.reveal(selected)
        }
    }

    func reveal(_ tabID: UUID) {
        guard !isGone, let bounds = bounds(of: tabID) else { return }
        let adjustment = gtk_scrolled_window_get_hadjustment(terminal_gtk_scrolled_window(scroller))!
        let x = Double(bounds.origin.x)
        let width = Double(bounds.size.width)
        let value = gtk_adjustment_get_value(adjustment)
        let page = gtk_adjustment_get_page_size(adjustment)
        let fade = Double(TabStripStyle.fadeWidth)
        let leading = value > 0.5 ? fade : 0
        let trailing = value + page < gtk_adjustment_get_upper(adjustment) - 0.5 ? fade : 0
        if x < value + leading {
            gtk_adjustment_set_value(adjustment, max(0, x - fade))
        } else if x + width > value + page - trailing {
            gtk_adjustment_set_value(adjustment, x + width + fade - page)
        }
    }

    /// A fade at each edge that has tabs beyond it.
    private func updateFades() {
        guard !isGone else { return }
        let adjustment = gtk_scrolled_window_get_hadjustment(terminal_gtk_scrolled_window(scroller))!
        let value = gtk_adjustment_get_value(adjustment)
        let hasLeft = value > 0.5
        let hasRight = value + gtk_adjustment_get_page_size(adjustment) < gtk_adjustment_get_upper(adjustment) - 0.5
        gtk_widget_set_visible(leadingFade, hasLeft ? 1 : 0)
        gtk_widget_set_visible(trailingFade, hasRight ? 1 : 0)
    }

    // MARK: - Gestures

    private func attachGestures() {
        // Primary button: click to select, drag to reorder or merge.
        let drag = gtk_gesture_drag_new()!
        let gesture = terminal_gtk_gesture(UnsafeMutableRawPointer(drag))
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-begin") { [weak self] x, y in
            let isOnTab = self?.pressBegan(at: CGPoint(x: x, y: y)) ?? false
            // Claimed at once on a tab, so the header's window handle never
            // takes the press for a window move — macOS's strip avoids the
            // title bar claiming its drag the same way. Anywhere else the
            // press is the header's.
            gtk_gesture_set_state(gesture, isOnTab ? GTK_EVENT_SEQUENCE_CLAIMED : GTK_EVENT_SEQUENCE_DENIED)
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-update") { [weak self] _, _ in
            guard let self, let point = self.currentPoint(of: drag) else { return }
            self.pressMoved(to: point)
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-end") { [weak self] _, _ in
            self?.pressEnded()
        }
        GObjectSignal.onObject(UnsafeMutableRawPointer(drag), "cancel") { [weak self] _ in
            self?.cancelPress()
        }
        gtk_widget_add_controller(box, terminal_gtk_event_controller(UnsafeMutableRawPointer(drag)))

        // Secondary button: the tab's menu.
        let menuClick = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(menuClick)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(menuClick), "pressed") { [weak self] _, x, y in
            guard let self, let tabID = self.tabID(at: CGPoint(x: x, y: y)) else { return }
            gtk_gesture_set_state(
                terminal_gtk_gesture(UnsafeMutableRawPointer(menuClick)), GTK_EVENT_SEQUENCE_CLAIMED
            )
            self.onMenu?(tabID, CGPoint(x: x, y: y))
        }
        gtk_widget_add_controller(box, terminal_gtk_event_controller(UnsafeMutableRawPointer(menuClick)))

        // A vertical wheel scrolls the strip sideways: it has nothing to
        // scroll up and down.
        let scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES)!
        SidebarSignal.onScroll(scroll) { [weak self] dx, dy in
            guard let self else { return false }
            let adjustment = gtk_scrolled_window_get_hadjustment(terminal_gtk_scrolled_window(self.scroller))!
            let delta = abs(dx) > abs(dy) ? dx : dy
            self.userScrolled = true
            gtk_adjustment_set_value(adjustment, gtk_adjustment_get_value(adjustment) + delta * 40)
            return true
        }
        gtk_widget_add_controller(scroller, scroll)
    }

    /// The pointer's point now, in the box's coordinates — the box itself,
    /// not the start point plus the travel, which drifts once the strip
    /// scrolls under a drag.
    private func currentPoint(of drag: OpaquePointer) -> CGPoint? {
        let gesture = terminal_gtk_gesture(UnsafeMutableRawPointer(drag))
        let sequence = gtk_gesture_single_get_current_sequence(terminal_gtk_gesture_single(UnsafeMutableRawPointer(drag)))
        var x = 0.0
        var y = 0.0
        guard gtk_gesture_get_point(gesture, sequence, &x, &y) != 0 else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// The tab whose item holds `point` of the box, by what was last laid
    /// out.
    func tabID(at point: CGPoint) -> UUID? {
        guard let picked = gtk_widget_pick(box, point.x, point.y, GTK_PICK_DEFAULT) else { return nil }
        return tabID(containing: picked)
    }

    private func tabID(containing widget: UnsafeMutablePointer<GtkWidget>) -> UUID? {
        var current: UnsafeMutablePointer<GtkWidget>? = widget
        while let candidate = current, candidate != box {
            if let item = items.values.first(where: { $0.root == candidate }) { return item.tabID }
            current = gtk_widget_get_parent(candidate)
        }
        return nil
    }

    /// A primary press at `point` of the box: true, taking it, on a tab —
    /// but not on its close button, whose click is its own, nor in its
    /// rename field, where a drag selects text.
    @discardableResult
    func pressBegan(at point: CGPoint) -> Bool {
        cancelPress()
        guard let picked = gtk_widget_pick(box, point.x, point.y, GTK_PICK_DEFAULT),
              let tabID = tabID(containing: picked), let item = items[tabID] else { return false }
        if Self.isWithin(picked, item.closeButton) || (item.isRenaming && Self.isWithin(picked, item.renameEntry)) {
            return false
        }
        press = Press(tabID: tabID, start: point)
        return true
    }

    /// The press moved to `point` of the box. Past the threshold it is a
    /// drag: the tab dims, and it takes the place of whichever tab the
    /// pointer is over — macOS's `updateTabDrag` — while over the panes it
    /// is offered to the shown tab's split.
    func pressMoved(to point: CGPoint) {
        guard var press, let project else { return }
        if !press.isDragging {
            guard hypot(point.x - press.start.x, point.y - press.start.y) >= Self.dragThreshold else { return }
            press.isDragging = true
            self.press = press
            if let item = items[press.tabID] { Widgets.addClasses(item.root, [TabStripStyle.dragging]) }
            gtk_widget_set_cursor_from_name(widget, "grabbing")
        }
        lastDragPoint = point
        // Over the strip, the tabs reorder; below it, over the panes, only
        // the merge is offered — as macOS's hit test of the tabs' frames.
        let slack = 8.0
        if point.y >= -slack, point.y <= Double(gtk_widget_get_height(box)) + slack {
            if let target = reorderTarget(for: press.tabID, at: point.x) {
                project.moveTab(press.tabID, to: target)
                self.press?.didReorder = true
            }
            scrollWhileDragging()
        }
        if onTabDragMoved?(point, box, press.tabID) != true {
            onTabDragCleared?()
        }
    }

    /// The press was let go: a click selects the tab; a drag over a pane
    /// merges the tab there.
    func pressEnded() {
        guard let press else { return }
        defer { cancelPress() }
        guard press.isDragging, let point = lastDragPoint else {
            project?.select(tabID: press.tabID)
            return
        }
        if onTabDrop?(point, box, press.tabID) == true { return }
        // A press that strayed past the threshold but moved nothing and
        // came back up on its own tab was a click, from a hand less steady
        // than the threshold.
        if !press.didReorder, tabID(at: point) == press.tabID {
            project?.select(tabID: press.tabID)
        }
    }

    /// The press is over, or went: nothing dims, nothing shows a target.
    func cancelPress() {
        guard let press else { return }
        let lastPoint = lastDragPoint
        self.press = nil
        lastDragPoint = nil
        edgeScroll?.cancel()
        edgeScroll = nil
        if let item = items[press.tabID] { Widgets.setClass(item.root, TabStripStyle.dragging, false) }
        gtk_widget_set_cursor(widget, nil)
        guard press.isDragging else { return }
        onTabDragCleared?()
        // The drag held the scrolling; the selected tab may have gone out
        // of view under it.
        revealSelectedSoon()
        // The drag held the pointer, and the tabs moved under it: no item
        // saw the pointer come or go. The close button shows on the tab
        // under it now, and no other.
        let hovered = lastPoint.flatMap { tabID(at: $0) }
        for (tabID, item) in items { item.setHovering(tabID == hovered) }
    }

    /// Where the drag last was, for the drop: `drag-end` reports only the
    /// travel since the press.
    private var lastDragPoint: CGPoint?

    /// The tab the dragged one should take the place of with the pointer at
    /// `x` of the box, or nil to stay.
    ///
    /// Worked out from the tabs' widths in the model's order, not from
    /// where they were last laid out, which lags a reorder by a frame. And
    /// only when, after the move, the pointer would be over the dragged tab
    /// in its new place: between a narrow tab and a wide one the pointer
    /// would otherwise sit over the other tab both before and after the
    /// swap, and the two would trade places on every motion.
    func reorderTarget(for tabID: UUID, at x: CGFloat) -> UUID? {
        guard let project else { return nil }
        return Self.reorderTarget(for: tabID, at: x, in: project.tabs.map(\.id), width: width(of:))
    }

    /// `reorderTarget(for:at:)` over tabs `ids` of the given widths.
    static func reorderTarget(
        for tabID: UUID, at x: CGFloat, in ids: [UUID], width: (UUID) -> CGFloat
    ) -> UUID? {
        guard let from = ids.firstIndex(of: tabID),
              let to = index(at: x, in: ids, width: width), to != from else { return nil }
        var moved = ids
        moved.insert(moved.remove(at: from), at: to)
        guard index(at: x, in: moved, width: width) == to else { return nil }
        return ids[to]
    }

    /// The width a tab's item takes in the box, its padding and border
    /// with it — `gtk_widget_get_width` is the content's alone, and the
    /// tabs would drift from where `index(at:)` puts them.
    private func width(of tabID: UUID) -> CGFloat {
        bounds(of: tabID).map { CGFloat($0.size.width) } ?? 0
    }

    /// Where a tab's item is in the box, all of it.
    private func bounds(of tabID: UUID) -> graphene_rect_t? {
        guard let item = items[tabID] else { return nil }
        var bounds = graphene_rect_t()
        guard gtk_widget_compute_bounds(item.root, box, &bounds) != 0 else { return nil }
        return bounds
    }

    /// The index of the tab whose span holds `x`, with the tabs laid out
    /// left to right in `ids`' order, `spacing` apart.
    static func index(at x: CGFloat, in ids: [UUID], width: (UUID) -> CGFloat) -> Int? {
        var start: CGFloat = 0
        for (index, id) in ids.enumerated() {
            let end = start + width(id)
            if x >= start, x < end { return index }
            start = end + CGFloat(TabStripStyle.spacing)
        }
        return nil
    }

    /// Scrolls toward a hidden end while the dragged tab is held near it,
    /// step after step with the pointer still, as macOS's strip does.
    ///
    /// Not until the drag has gone a fade's width or moved a tab: a click
    /// on a tab under a fade, from an unsteady hand, stays a click.
    private func scrollWhileDragging() {
        guard edgeScroll == nil, let press, let point = lastDragPoint, edgeStep(at: point) != 0,
              press.didReorder || hypot(point.x - press.start.x, point.y - press.start.y) >= CGFloat(TabStripStyle.fadeWidth)
        else { return }
        edgeScroll = GLibTimeout(milliseconds: 16) { [weak self] in self?.edgeScrollTick() ?? false }
    }

    /// One step: the strip scrolls, and the box moves under the pointer by
    /// as much, so the dragged tab is placed for where the pointer is now.
    private func edgeScrollTick() -> Bool {
        guard press?.isDragging == true, var point = lastDragPoint else {
            edgeScroll = nil
            return false
        }
        let step = edgeStep(at: point)
        let adjustment = gtk_scrolled_window_get_hadjustment(terminal_gtk_scrolled_window(scroller))!
        let before = gtk_adjustment_get_value(adjustment)
        if step != 0 { gtk_adjustment_set_value(adjustment, before + step) }
        let moved = gtk_adjustment_get_value(adjustment) - before
        guard moved != 0 else {
            edgeScroll = nil
            return false
        }
        point.x += moved
        pressMoved(to: point)
        return true
    }

    /// How far a step scrolls with the pointer at `point` of the box: toward
    /// the edge it is held at, while there is more strip beyond it; 0 away
    /// from the edges, or off the strip.
    private func edgeStep(at point: CGPoint) -> Double {
        let slack = 8.0
        guard point.y >= -slack, point.y <= Double(gtk_widget_get_height(box)) + slack else { return 0 }
        let adjustment = gtk_scrolled_window_get_hadjustment(terminal_gtk_scrolled_window(scroller))!
        let value = gtk_adjustment_get_value(adjustment)
        let page = gtk_adjustment_get_page_size(adjustment)
        let edge = Double(TabStripStyle.fadeWidth)
        if Double(point.x) < value + edge, value > gtk_adjustment_get_lower(adjustment) {
            return -8
        }
        if Double(point.x) > value + page - edge, value + page < gtk_adjustment_get_upper(adjustment) {
            return 8
        }
        return 0
    }

    private static func isWithin(_ widget: UnsafeMutablePointer<GtkWidget>, _ ancestor: UnsafeMutablePointer<GtkWidget>) -> Bool {
        widget == ancestor || gtk_widget_is_ancestor(widget, ancestor) != 0
    }

    // MARK: - Renaming

    /// Return commits, Escape cancels, and the field losing the keyboard
    /// commits — macOS's `TabRenameChrome`.
    private func connectRename(_ item: TabStripItem) {
        let tabID = item.tabID
        GObjectSignal.connect(item.renameEntry, "activate") { [weak self] in
            guard self?.renamingTabID == tabID else { return }
            self?.endRename(apply: true)
        }
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard keyval == UInt32(GDK_KEY_Escape), self?.renamingTabID == tabID else { return false }
            self?.endRename(apply: false)
            return true
        }
        gtk_widget_add_controller(item.renameEntry, keys)
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in
            guard self?.renamingTabID == tabID else { return }
            self?.endRename(apply: true)
        }
        gtk_widget_add_controller(item.renameEntry, focus)
    }

    /// Puts the field in `tab`'s place, holding its real title whole — not
    /// the one shown, which may mark control characters, and not a prefix
    /// of it, which a commit would make the name. False, showing nothing,
    /// for a tab not in the strip.
    @discardableResult
    func beginRename(of tab: PaneTab) -> Bool {
        endRename(apply: true)
        guard let item = items[tab.id] else { return false }
        renamingTabID = tab.id
        let focus = gtk_widget_get_root(widget).flatMap { gtk_root_get_focus($0) }
        g_weak_ref_set(&focusBeforeRename, focus.map { UnsafeMutableRawPointer($0) })
        item.showRenameField(text: tab.displayTitle ?? "")
        renameStartText = item.renameText
        revealSoon(tab.id)
        return true
    }

    /// Ends the rename: applies the field's text (empty means automatic)
    /// when `apply`, and puts the title back.
    ///
    /// A field left as it began changes nothing: reopening Rename and
    /// clicking away must not fix an automatic title as the tab's name.
    /// (macOS's field commits whatever it holds, so there the same clicks
    /// do fix it.)
    func endRename(apply: Bool) {
        guard let tabID = renamingTabID else { return }
        // Cleared first: hiding the field takes the keyboard from it, and
        // its focus handler must find the rename over.
        renamingTabID = nil
        guard let item = items[tabID] else { return }
        let text = item.renameText
        let hadFocus = gtk_widget_get_root(item.renameEntry).flatMap { root in
            gtk_root_get_focus(root).map { Self.isWithin($0, item.renameEntry) }
        } ?? false
        item.hideRenameField()
        if apply, text != renameStartText, let tab = project?.tabs.first(where: { $0.id == tabID }) {
            tab.rename(to: text)
        }
        renameStartText = nil
        // Back to where it was — the terminal, as a rule — unless the
        // keyboard has already gone somewhere the user sent it.
        guard hadFocus else { return }
        if let previous = g_weak_ref_get(&focusBeforeRename) {
            defer { g_object_unref(previous) }
            let before = previous.assumingMemoryBound(to: GtkWidget.self)
            if gtk_widget_get_root(before) == gtk_widget_get_root(widget), gtk_widget_get_mapped(before) != 0,
               gtk_widget_grab_focus(before) != 0 {
                return
            }
        }
        onRenameEnded?()
    }

    deinit {
        g_weak_ref_clear(&focusBeforeRename)
    }

    var renameEntry: UnsafeMutablePointer<GtkWidget>? {
        renamingTabID.flatMap { items[$0]?.renameEntry }
    }
}

/// Signal shapes only the tabs use, connected through `GObjectSignal`'s
/// generic entry so their closures are owned the same way.
enum SidebarSignal {
    typealias ScrollHandler = @MainActor (_ dx: Double, _ dy: Double) -> Bool

    /// `GtkEventControllerScroll::scroll`. Return true when the scroll was
    /// taken.
    @discardableResult
    static func onScroll(_ controller: OpaquePointer, _ handler: @escaping ScrollHandler) -> gulong {
        let thunk: @convention(c) (gpointer?, gdouble, gdouble, gpointer?) -> gboolean = scrollThunk
        return GObjectSignal.connect(
            UnsafeMutableRawPointer(controller), "scroll", thunk: unsafeBitCast(thunk, to: GCallback.self), handler
        )
    }
}

private nonisolated func scrollThunk(_ controller: gpointer?, _ dx: gdouble, _ dy: gdouble, _ data: gpointer?) -> gboolean {
    MainActor.assumeIsolated {
        GObjectSignal.handler(data, as: SidebarSignal.ScrollHandler.self)(dx, dy) ? 1 : 0
    }
}

/// The strip's measurements, CSS classes and stylesheet: the macOS
/// `TabItemChrome`'s, in pixels for its points.
enum TabStripStyle {
    static let spacing: Int32 = 3
    static let fadeWidth: Int32 = 20
    /// About 220 points of title in the interface font, macOS's cap.
    static let maxTitleChars: Int32 = 28
    static let renameFieldChars: Int32 = 14
    static let symbolSize: Int32 = 12
    static let fileIconSize: Int32 = 14

    static let strip = "terminal-tab-strip"
    static let tabs = "terminal-tabs"
    static let tab = "terminal-tab"
    static let selected = "selected"
    static let hover = "hover"
    static let dragging = "dragging"
    static let icon = "terminal-tab-icon"
    static let symbol = "terminal-tab-symbol"
    static let title = "terminal-tab-title"
    static let paneCount = "terminal-tab-pane-count"
    static let paneCountLabel = "terminal-tab-pane-count-label"
    static let trailing = "terminal-tab-trailing"
    static let closeButton = "terminal-tab-close"
    static let dirtyDot = "terminal-tab-dirty"
    static let renameField = "terminal-tab-rename"
    static let newSession = "terminal-tab-new"
    static let fade = "terminal-tab-fade"
    static let fadeLeading = "leading"
    static let fadeTrailing = "trailing"

    /// `@accent_color` is the colour theme's accent where the app's sheet
    /// is loaded (`AppStyle`), libadwaita's otherwise; `@headerbar_bg_color`
    /// is what the strip sits on, which the fades blend into.
    static let styleSheet = """
    .\(tab) {
        border-radius: 6px;
        padding: 4px 5px 4px 9px;
        min-height: 16px;
        transition: background-color 120ms ease-out;
    }
    .\(tab).\(hover) { background-color: alpha(currentColor, 0.04); }
    .\(tab).\(selected) { background-color: alpha(currentColor, 0.09); }
    .\(tab).\(dragging) { opacity: 0.65; }
    .\(title) { font-size: 0.9em; }
    .\(tab):not(.\(selected)) .\(title) { opacity: 0.68; }
    .\(symbol) { color: alpha(currentColor, 0.42); }
    .\(tab).\(selected) .\(symbol) { color: @accent_color; }
    .\(tab):not(.\(selected)) .\(icon):not(.\(symbol)) { opacity: 0.82; }
    .\(paneCount) { opacity: 0.45; }
    .\(paneCountLabel) { font-size: 0.75em; font-weight: 600; }
    .\(trailing) { min-width: 14px; min-height: 14px; }
    .\(closeButton) {
        min-width: 14px; min-height: 14px; padding: 0; margin: 0;
        border-radius: 4px; opacity: 0.7;
    }
    .\(closeButton) image { -gtk-icon-size: 10px; }
    .\(closeButton):hover { opacity: 1; background-color: alpha(currentColor, 0.1); }
    .\(dirtyDot) {
        min-width: 5px; min-height: 5px; border-radius: 3px;
        background-color: alpha(currentColor, 0.55);
    }
    .\(renameField) {
        min-height: 0; padding: 0 4px; margin: -2px 0;
        font-size: 0.9em;
    }
    .\(newSession) { min-width: 22px; min-height: 22px; padding: 0; border-radius: 6px; }
    .\(newSession) image { -gtk-icon-size: 12px; }
    .\(fade) { min-width: \(fadeWidth)px; }
    .\(fade).\(fadeLeading) { background-image: linear-gradient(to right, @headerbar_bg_color, alpha(@headerbar_bg_color, 0)); }
    .\(fade).\(fadeTrailing) { background-image: linear-gradient(to left, @headerbar_bg_color, alpha(@headerbar_bg_color, 0)); }
    """

    static let sheet = DisplayStyleSheet(styleSheet)
}
