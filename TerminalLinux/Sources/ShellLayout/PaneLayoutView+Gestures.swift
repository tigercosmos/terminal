//
//  PaneLayoutView+Gestures.swift
//  TerminalLinux
//
//  Ported from terminal/PaneLayoutView.swift at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import TerminalCore
import WorkspaceModel

// Dragging a divider, dragging a pane by its header onto another pane, and
// dropping a tab from the strip onto a pane. Each gesture's arithmetic is a
// method taking grid coordinates, so tests drive it by calling the method —
// no synthetic input.

/// A divider drag in flight: the split, its fraction when the drag began,
/// and the length a unit of fraction spans.
struct DividerDrag {
    let splitID: UUID
    let axis: PaneSplitAxis
    let startFraction: CGFloat
    let availableLength: CGFloat
    var fraction: CGFloat
}

/// A pane carried by its header: which one, and the pane and edge it would
/// land on if dropped now (none over a gap or over itself).
struct PaneMove {
    let sourceID: UUID
    var targetID: UUID?
    var edge: PaneDropEdge?
    var targetFrame: CGRect?
}

/// A tab carried over the grid from the strip: the pane and edge it would
/// be grafted beside if dropped now (none over a gap or over its own tab).
struct TabDrop {
    var targetID: UUID?
    var edge: PaneDropEdge?
    var targetFrame: CGRect?
}

extension PaneLayoutView {
    // MARK: - Dividers

    /// One drag gesture and one click gesture on the grid itself, not on
    /// the divider strips: a strip moves as its panes resize, so an offset
    /// measured in its own coordinates would chase the pointer and
    /// oscillate — what macOS avoids by measuring in global space. The grid
    /// does not move. Bubble phase, so a press inside a pane is the pane's;
    /// one in a gap reaches the grid, and is taken only over a divider.
    func attachDividerGestures() {
        let drag = gtk_gesture_drag_new()!
        let gesture = terminal_gtk_gesture(UnsafeMutableRawPointer(drag))
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-begin") { [weak self] x, y in
            let isOnDivider = self?.beginDividerDrag(at: CGPoint(x: x, y: y)) ?? false
            gtk_gesture_set_state(gesture, isOnDivider ? GTK_EVENT_SEQUENCE_CLAIMED : GTK_EVENT_SEQUENCE_DENIED)
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-update") { [weak self] x, y in
            self?.updateDividerDrag(offset: CGPoint(x: x, y: y))
        }
        GObjectSignal.onPoint(UnsafeMutableRawPointer(drag), "drag-end") { [weak self] _, _ in
            self?.endDividerDrag()
        }
        GObjectSignal.onObject(UnsafeMutableRawPointer(drag), "cancel") { [weak self] _ in
            self?.cancelDividerDrag()
        }

        // Grouped with the drag so its claim does not cancel the click: the
        // second press of a double-click lands on a divider too.
        let click = gtk_gesture_click_new()!
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] count, x, y in
            guard count == 2 else { return }
            self?.resetDivider(at: CGPoint(x: x, y: y))
        }
        gtk_widget_add_controller(widget, drag)
        gtk_widget_add_controller(widget, click)
        gtk_gesture_group(gesture, terminal_gtk_gesture(UnsafeMutableRawPointer(click)))
    }

    /// The divider under `point`, in the last allocation.
    func divider(at point: CGPoint) -> PaneTreeDivider? {
        guard !renderedZoom else { return nil }
        return geometry.dividers.first { $0.frame.contains(point) }
    }

    /// Starts dragging the divider under `point`. False — and the gesture is
    /// refused — anywhere else.
    @discardableResult
    func beginDividerDrag(at point: CGPoint) -> Bool {
        guard let divider = divider(at: point),
              let fraction = renderedLayout.fraction(of: divider.id) else { return false }
        dividerDrag = DividerDrag(
            splitID: divider.id, axis: divider.axis, startFraction: fraction,
            availableLength: divider.availableLength, fraction: fraction
        )
        return true
    }

    /// `offset` is the pointer's travel since the drag began. The new share
    /// is the starting one plus that travel over the split's length, clamped
    /// so no pane shrinks below `PaneTab.minimumShare` — the macOS
    /// `resizeSplit`. Re-lays out the grid; the tab is not touched until the
    /// drag ends.
    func updateDividerDrag(offset: CGPoint) {
        guard var drag = dividerDrag, drag.availableLength > 0 else { return }
        let travel = drag.axis == .horizontal ? offset.x : offset.y
        drag.fraction = min(
            max(drag.startFraction + travel / drag.availableLength, PaneTab.minimumShare),
            1 - PaneTab.minimumShare
        )
        dividerDrag = drag
        gtk_widget_queue_allocate(widget)
    }

    /// Commits the drag: one `setFraction`, one publish, one save.
    func endDividerDrag() {
        guard let drag = dividerDrag else { return }
        dividerDrag = nil
        tab.setFraction(of: drag.splitID, to: drag.fraction)
        gtk_widget_queue_allocate(widget)
    }

    func cancelDividerDrag() {
        guard dividerDrag != nil else { return }
        dividerDrag = nil
        gtk_widget_queue_allocate(widget)
    }

    /// A double-click on a divider gives its split the share Equalize Panes
    /// would — even for a plain pair, uneven where one side holds a row of
    /// panes. macOS has no gesture here; this is the common one (VS Code,
    /// Tilix) and touches only the split clicked.
    func resetDivider(at point: CGPoint) {
        guard let divider = divider(at: point),
              let even = renderedLayout.equalized().fraction(of: divider.id) else { return }
        dividerDrag = nil
        tab.setFraction(of: divider.id, to: even)
    }

    // MARK: - Moving panes

    /// The drag payload: a pane ID, marked so nothing else's text is taken
    /// for one.
    static let paneMovePrefix = "terminal-pane:"

    /// A target on the grid, in the capture phase so a terminal's or an
    /// editor's own text drop never sees a pane being moved over it. Its
    /// `accept` takes only this view's own pane drags, so everything else —
    /// files from a file manager, text — passes through to the pane below.
    ///
    /// Only panes of this tab land here; a tab dragged off the strip comes
    /// through the tabs piece (`TabDropTarget`).
    func attachDropTarget() {
        let target = gtk_drop_target_new(terminal_type_string(), GDK_ACTION_MOVE)!
        let instance = UnsafeMutableRawPointer(target)
        gtk_event_controller_set_propagation_phase(target, GTK_PHASE_CAPTURE)
        GObjectSignal.onObjectReturningBool(instance, "accept") { [weak self] _ in
            self?.paneMove != nil
        }
        for signal in ["enter", "motion"] {
            GObjectSignal.onDropMotion(instance, signal) { [weak self] x, y in
                let isOverTarget = self?.dragMoved(to: CGPoint(x: x, y: y)) ?? false
                return isOverTarget ? GDK_ACTION_MOVE : GdkDragAction(rawValue: 0)
            }
        }
        GObjectSignal.connect(instance, "leave") { [weak self] in
            self?.clearDropTarget()
        }
        GObjectSignal.onDrop(instance) { [weak self] value, x, y in
            guard let self, let value, terminal_value_holds(value, terminal_type_string()) != 0,
                  let text = g_value_get_string(value) else { return false }
            return performDrop(String(cString: text), at: CGPoint(x: x, y: y))
        }
        gtk_widget_add_controller(widget, target)
    }

    /// The payload for dragging pane `paneID` by its header, or nil to refuse:
    /// a single pane has nowhere to go, and a zoom shows no other pane to
    /// drop on (macOS `allowsMove`).
    func prepareMove(of paneID: UUID) -> UnsafeMutablePointer<GdkContentProvider>? {
        guard !renderedZoom, renderedLayout.allPanes.count > 1, slots[paneID] != nil else { return nil }
        var value = GValue()
        g_value_init(&value, terminal_type_string())
        defer { g_value_unset(&value) }
        g_value_set_string(&value, Self.paneMovePrefix + paneID.uuidString)
        return gdk_content_provider_new_for_value(&value)
    }

    func moveBegan(_ paneID: UUID) {
        paneMove = PaneMove(sourceID: paneID)
        slots[paneID]?.setMoving(true)
    }

    /// The drag is over, dropped here or anywhere else, or cancelled.
    func moveEnded() {
        cancelMove()
    }

    func cancelMove() {
        guard let move = paneMove else { return }
        slots[move.sourceID]?.setMoving(false)
        paneMove = nil
        clearDropTarget()
    }

    /// Tracks the carried pane over the grid: the target is whichever other
    /// pane contains `point` — none over a gap — and the edge is the
    /// triangle of it the point is in. True over a target.
    @discardableResult
    func dragMoved(to point: CGPoint) -> Bool {
        guard var move = paneMove else { return false }
        let target = dropTarget(at: point, excluding: move.sourceID)
        move.targetID = target?.paneID
        move.edge = target?.edge
        move.targetFrame = target?.frame
        paneMove = move
        gtk_widget_set_visible(dropHighlight, target == nil ? 0 : 1)
        gtk_widget_queue_allocate(widget)
        return target != nil
    }

    func clearDropTarget() {
        paneMove?.targetID = nil
        paneMove?.edge = nil
        paneMove?.targetFrame = nil
        gtk_widget_set_visible(dropHighlight, 0)
        gtk_widget_queue_allocate(widget)
    }

    /// Drops the pane named by `payload` on the pane under `point`, on the
    /// edge nearest the point: `tab.movePane`. False, changing nothing, for a
    /// payload that is not the pane whose drag this view began — the same
    /// text from elsewhere, or naming another pane, is not that drag, and
    /// leaves it in flight — or a point over no other pane, which ends it.
    @discardableResult
    func performDrop(_ payload: String, at point: CGPoint) -> Bool {
        guard let move = paneMove, payload.hasPrefix(Self.paneMovePrefix),
              UUID(uuidString: String(payload.dropFirst(Self.paneMovePrefix.count))) == move.sourceID
        else { return false }
        defer { cancelMove() }
        let paneID = move.sourceID
        guard renderedLayout.contains(paneID), !renderedZoom,
              let target = dropTarget(at: point, excluding: paneID) else { return false }
        tab.movePane(paneID, target.edge, of: target.paneID)
        return true
    }

    /// The other pane under `point`, hit-tested against the last allocation
    /// but only among the panes the last render shows: a render that removed
    /// a pane (its shell exited mid-drag) comes before the allocation it
    /// queues, and until then the old frames still hold the removed pane.
    func dropTarget(at point: CGPoint, excluding sourceID: UUID?) -> (paneID: UUID, edge: PaneDropEdge, frame: CGRect)? {
        guard let placement = geometry.panes.first(where: {
            $0.pane.id != sourceID && $0.frame.contains(point) && renderedLayout.contains($0.pane.id)
        }) else { return nil }
        return (placement.pane.id, Self.dropEdge(at: point, in: placement.frame), placement.frame)
    }

    /// Which edge of `frame` the point is nearest: the frame cut into four
    /// triangles by its diagonals, the usual drop-zone scheme (VS Code,
    /// Ghostty), as on macOS.
    static func dropEdge(at point: CGPoint, in frame: CGRect) -> PaneDropEdge {
        let dx = (point.x - frame.midX) / max(frame.width, 1)
        let dy = (point.y - frame.midY) / max(frame.height, 1)
        if abs(dx) > abs(dy) {
            return dx < 0 ? .left : .right
        }
        return dy < 0 ? .top : .bottom
    }

    // MARK: - Merging a tab dragged off the strip

    // macOS's `TabSplitDragCoordinator`, as this view's `TabDropTarget`.
    // The drag itself reaches the tabs piece, not this grid: libadwaita 1.1
    // takes pointer input away from every page's child while a tab is in
    // flight, so the tab view's own drop target hands each motion and the
    // drop on here, in the grid's coordinates (`ProjectPages`).

    /// Tracks a tab carried over the grid: the target is whichever pane
    /// contains `point` — a single pane too, which macOS also splits — and
    /// the edge the triangle of it the point is in. None over a gap, over
    /// the tab's own grid, or for a tab of another project. True over a
    /// target.
    @discardableResult
    public func tabDragMoved(to point: CGPoint, from sourceTabID: UUID?) -> Bool {
        var drop = TabDrop()
        if acceptsTab(sourceTabID), let target = dropTarget(at: point, excluding: nil) {
            drop = TabDrop(targetID: target.paneID, edge: target.edge, targetFrame: target.frame)
        }
        tabDrop = drop
        gtk_widget_set_visible(dropHighlight, drop.targetID == nil ? 0 : 1)
        gtk_widget_queue_allocate(widget)
        return drop.targetID != nil
    }

    /// Unknown — the preload not yet in — passes, the drop checking again.
    private func acceptsTab(_ sourceTabID: UUID?) -> Bool {
        guard let sourceTabID else { return true }
        return sourceTabID != tab.id && project.tabs.contains { $0.id == sourceTabID }
    }

    public func clearTabDrop() {
        guard tabDrop != nil else { return }
        tabDrop = nil
        if paneMove?.targetFrame == nil { gtk_widget_set_visible(dropHighlight, 0) }
        gtk_widget_queue_allocate(widget)
    }

    /// Grafts tab `sourceTabID` beside the pane under `point`, on the edge
    /// nearest it, keeping the dragged tab's splits: the model's
    /// `Project.moveTab(_:into:toward:beside:)`, which macOS's drag commits
    /// to. The dragged tab leaves the strip; its panes' widgets move into
    /// this grid on the next render (`PaneSlot.showContent`), so a terminal
    /// keeps running. False, changing nothing, for this tab itself, a tab
    /// of another project, or a point over no pane.
    @discardableResult
    public func performTabDrop(_ sourceTabID: UUID, at point: CGPoint) -> Bool {
        defer { clearTabDrop() }
        guard sourceTabID != tab.id, let target = dropTarget(at: point, excluding: nil) else { return false }
        return project.moveTab(sourceTabID, into: tab.id, toward: target.edge, beside: target.paneID)
    }

    // MARK: - The drop highlight

    /// The half of the target the carried pane, or tab, would take.
    var dropHighlightFrame: CGRect? {
        let drop = paneMove.map { ($0.targetFrame, $0.edge) } ?? tabDrop.map { ($0.targetFrame, $0.edge) }
        guard let frame = drop?.0, let edge = drop?.1 else { return nil }
        switch edge {
        case .left: return CGRect(x: frame.minX, y: frame.minY, width: frame.width / 2, height: frame.height)
        case .right: return CGRect(x: frame.midX, y: frame.minY, width: frame.width / 2, height: frame.height)
        case .top: return CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height / 2)
        case .bottom: return CGRect(x: frame.minX, y: frame.midY, width: frame.width, height: frame.height / 2)
        }
    }
}
