//
//  PaneLayoutView.swift
//  TerminalLinux
//
//  Ported from terminal/PaneLayoutView.swift at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// One tab's panes, tiled from its split tree: the widget the tabs piece
/// puts in each tab page.
///
/// Every pane sits at the frame `PaneTree.geometry(in:gap:)` gives it, in one
/// `Container` whose layout is this view — not nested `GtkPaned`s — so the
/// geometry is exactly macOS's and zoom, equalize and keyboard resize are
/// model operations the view merely follows. Between panes are invisible
/// dividers you drag; while a tab is split each pane has a header (title,
/// split buttons; the handle that moves the pane) and a focus ring.
///
/// The model is the source of truth for focus as for layout: a click or
/// keyboard focus entering a pane focuses it in the model, and a model focus
/// change moves GTK focus into that pane's surface. Each direction is a no-op
/// when the other already agrees, which is what keeps them from looping.
///
/// Ownership: the widget owns the view — the grid keeps its layout object,
/// which keeps the view — so the view lives exactly as long as the widget,
/// with nothing for the caller to attach (attaching it as well is harmless).
/// The view holds the tab, project and workspace strongly; none of them
/// refers back. Surface widgets are the surfaces' own: the view parents them
/// and takes them out again, and never ends one.
///
/// Threading: main actor.
public final class PaneLayoutView: ShellView, TabDropTarget {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let tab: PaneTab
    public let project: Project
    public let workspace: Workspace
    /// Where each terminal header's agent badge comes from.
    public let agentStatus: AgentStatusSource

    /// Each pane's tile, by pane ID.
    private(set) var slots: [UUID: PaneSlot] = [:]
    /// Each divider's strip, by the ID of the split it divides.
    private(set) var dividers: [UUID: UnsafeMutablePointer<GtkWidget>] = [:]
    /// The half of a pane a dragged pane would land on.
    let dropHighlight: UnsafeMutablePointer<GtkWidget>

    /// What the widgets show, as of the last render: allocation reads these,
    /// never the tab, so a model change that has not rendered yet can never
    /// ask for a frame for a pane with no tile.
    private(set) var renderedLayout: PaneNode
    private(set) var renderedFocusID: UUID
    private(set) var renderedZoom = false
    /// The frames given out by the last allocation, in the grid's
    /// coordinates: what a divider drag and a pane drop hit-test against.
    private(set) var geometry = PaneLayoutGeometry()

    var dividerDrag: DividerDrag?
    var paneMove: PaneMove?
    /// A tab dragged off the strip, while it is over this grid.
    var tabDrop: TabDrop?
    /// The pane whose surface was last given GTK focus, so a render moves
    /// focus only when the model's focus has changed since.
    private var appliedFocusID: UUID?

    public init(tab: PaneTab, project: Project, workspace: Workspace, agentStatus: AgentStatusSource = AgentStatusSource()) {
        self.tab = tab
        self.project = project
        self.workspace = workspace
        self.agentStatus = agentStatus
        renderedLayout = tab.layout
        renderedFocusID = tab.focusedPaneID

        PaneLayoutStyle.sheet.installOnce()
        let layout = GridLayout()
        widget = Container.make(layout: layout)
        dropHighlight = Widgets.box(GTK_ORIENTATION_VERTICAL, classes: [PaneLayoutStyle.dropHighlight])
        layout.view = self

        Widgets.addClasses(widget, [PaneLayoutStyle.grid])
        gtk_widget_set_hexpand(widget, 1)
        gtk_widget_set_vexpand(widget, 1)
        gtk_widget_set_can_target(dropHighlight, 0)
        gtk_widget_set_visible(dropHighlight, 0)
        Container.append(dropHighlight, to: widget)

        attachDividerGestures()
        attachDropTarget()
        GObjectSignal.connect(widget, "map") { [weak self] in self?.mapped() }
        tab.observe(owner: widget) { [weak self] in self?.render() }
    }

    /// Whether this view's tab is still one of its project's: not once it
    /// has been merged into another tab or closed, while the page holding
    /// this view waits to go.
    var isTabInProject: Bool {
        project.tabs.contains { $0 === tab }
    }

    /// Whether this tab is the one the window shows: the selected tab of the
    /// selected project. Only then may the view move keyboard focus.
    var isShownTab: Bool {
        project.selectedTabID == tab.id && workspace.selectedProjectID == project.id
    }

    // MARK: - Rendering

    /// Brings the tiles, dividers and focus in line with the tab. Coalesced
    /// by `observe`, so a burst of model changes renders once.
    func render() {
        let panes = tab.allPanes
        let isSplit = panes.count > 1
        let isZoomed = tab.isZoomed && isSplit
        renderedLayout = tab.layout
        renderedFocusID = tab.focusedPaneID
        renderedZoom = isZoomed

        let livePanes = Set(panes.map(\.id))
        for (paneID, slot) in slots where !livePanes.contains(paneID) {
            removeSlot(slot)
        }
        for pane in panes {
            let slot: PaneSlot
            if let existing = slots[pane.id], existing.content.id == pane.content.id {
                slot = existing
                slot.showContent()
            } else {
                if let stale = slots[pane.id] { removeSlot(stale) }
                slot = PaneSlot(pane: pane, view: self)
                insertBelowHighlight(slot.root)
                slots[pane.id] = slot
            }
            let isFocused = pane.id == renderedFocusID
            slot.update(
                isSplit: isSplit, isFocused: isFocused, isShown: !isZoomed || isFocused,
                allowsMove: isSplit && !isZoomed
            )
        }

        let liveSplits = Self.splits(of: renderedLayout)
        for (splitID, divider) in dividers where liveSplits[splitID] == nil {
            Container.remove(divider)
            dividers[splitID] = nil
        }
        for (splitID, axis) in liveSplits {
            let divider = dividers[splitID] ?? makeDivider(splitID, axis: axis)
            gtk_widget_set_child_visible(divider, isZoomed ? 0 : 1)
        }

        // A drag whose split or pane went away under it has nothing to
        // finish; one that survives keeps its own fraction over the new tree.
        if let drag = dividerDrag, renderedLayout.fraction(of: drag.splitID) == nil || isZoomed {
            dividerDrag = nil
        }
        if let move = paneMove, !renderedLayout.contains(move.sourceID) || isZoomed {
            cancelMove()
        }
        gtk_widget_queue_allocate(widget)
        applyFocus(force: false)
    }

    private func removeSlot(_ slot: PaneSlot) {
        // The surface first: the tile's teardown must not be what unparents
        // a terminal that lives on, in another tab or after a restore.
        slot.releaseSurface()
        Container.remove(slot.root)
        slots[slot.paneID] = nil
    }

    private func makeDivider(_ splitID: UUID, axis: PaneSplitAxis) -> UnsafeMutablePointer<GtkWidget> {
        // An invisible strip in the gap; it is here for its cursor; the drag
        // itself is the grid's (`attachDividerGestures`).
        let divider = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [PaneLayoutStyle.divider])
        gtk_widget_set_cursor_from_name(divider, axis == .horizontal ? "col-resize" : "row-resize")
        insertBelowHighlight(divider)
        dividers[splitID] = divider
        return divider
    }

    /// Adds a child under the drop highlight, which must stay on top.
    private func insertBelowHighlight(_ child: UnsafeMutablePointer<GtkWidget>) {
        gtk_widget_insert_before(child, widget, dropHighlight)
    }

    /// Every split in `node`, with its axis.
    static func splits(of node: PaneNode) -> [UUID: PaneSplitAxis] {
        guard case .split(let split) = node else { return [:] }
        return splits(of: split.first)
            .merging(splits(of: split.second)) { first, _ in first }
            .merging([split.id: split.axis]) { first, _ in first }
    }

    // MARK: - Allocation

    /// The rectangle the panes share: the whole grid for a single pane, which
    /// stays full-bleed, and inset by the gap for a split, so the spacing
    /// around the panes matches the spacing between them.
    func contentBounds(width: Int32, height: Int32) -> CGRect {
        let inset = renderedLayout.allPanes.count > 1 ? PaneLayoutStyle.gap : 0
        return CGRect(
            x: inset, y: inset,
            width: max(0, CGFloat(width) - 2 * inset), height: max(0, CGFloat(height) - 2 * inset)
        )
    }

    /// The tree being drawn: the rendered one, with a divider drag's fraction
    /// while one is in flight. The drag lives here rather than in the tab
    /// until it ends, as on macOS, because every commit publishes and
    /// schedules a save.
    var displayedLayout: PaneNode {
        guard let drag = dividerDrag else { return renderedLayout }
        return renderedLayout.settingFraction(of: drag.splitID, to: drag.fraction)
    }

    fileprivate func allocate(width: Int32, height: Int32) {
        let bounds = contentBounds(width: width, height: height)
        if renderedZoom, let focused = renderedLayout.allPanes.first(where: { $0.id == renderedFocusID }) {
            // The focused pane alone, still inset and still in its ring: the
            // hint that a split is hiding underneath.
            geometry = PaneNode.pane(focused).geometry(in: bounds, gap: PaneLayoutStyle.gap)
        } else {
            geometry = displayedLayout.geometry(in: bounds, gap: PaneLayoutStyle.gap)
        }

        for placement in geometry.panes {
            guard let slot = slots[placement.pane.id] else { continue }
            Self.place(slot.root, at: placement.frame)
        }
        if !renderedZoom {
            for divider in geometry.dividers {
                guard let strip = dividers[divider.id] else { continue }
                Self.place(strip, at: divider.frame)
            }
        }
        if gtk_widget_get_visible(dropHighlight) != 0 {
            Self.place(dropHighlight, at: dropHighlightFrame ?? .zero)
        }
    }

    /// Model frames are fractional; a widget's are whole pixels. Rounding
    /// both edges, rather than origin and size, keeps neighbours flush.
    static func pixelRect(_ frame: CGRect) -> GtkAllocation {
        let minX = Int32(frame.minX.rounded())
        let minY = Int32(frame.minY.rounded())
        let maxX = Int32(frame.maxX.rounded())
        let maxY = Int32(frame.maxY.rounded())
        return GtkAllocation(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    private static func place(_ child: UnsafeMutablePointer<GtkWidget>, at frame: CGRect) {
        // GTK insists every child is measured before it is allocated.
        var minimum: Int32 = 0
        var natural: Int32 = 0
        gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, &natural, nil, nil)
        gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, -1, &minimum, &natural, nil, nil)
        var allocation = pixelRect(frame)
        gtk_widget_size_allocate(child, &allocation, -1)
    }

    // MARK: - Focus

    /// The tile `surfaceWidget` sits in — its header and the header's
    /// buttons with it — while the widget is still in one; nil otherwise.
    /// What the app asks when a pane closes: the keyboard on its header's
    /// Split Right, reached by Tab, was the closed pane's as much as the
    /// keyboard in its surface (`AppWindow.handOffKeyboard`).
    package static func tile(holding surfaceWidget: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkWidget>? {
        var node: UnsafeMutablePointer<GtkWidget>? = surfaceWidget
        while let current = node {
            if gtk_widget_has_css_class(current, PaneLayoutStyle.pane) != 0 { return current }
            node = gtk_widget_get_parent(current)
        }
        return nil
    }

    /// A pane was clicked, or keyboard focus entered it: it becomes the
    /// tab's focused pane. The model ignores a pane already focused, so a
    /// click into a zoomed pane keeps the zoom.
    func paneActivated(_ paneID: UUID) {
        tab.focus(paneID: paneID)
    }

    /// Moves GTK focus to the model's focused pane, when that has changed
    /// since the last time (or always, with `force`), and only while this tab
    /// is on screen: a background tab must never take the keyboard.
    func applyFocus(force: Bool) {
        let paneID = renderedFocusID
        guard force || appliedFocusID != paneID, isShownTab,
              let window = gtk_widget_get_root(widget), let slot = slots[paneID] else { return }
        appliedFocusID = paneID
        // Already there — the click that focused it, or Tab onto its header
        // button, which must not be yanked back into the terminal.
        if slot.containsFocus(of: window) { return }
        slot.focusContent()
    }

    /// Shown — the window opened, or this tab or its project was selected.
    /// The focused pane takes the keyboard, as a macOS terminal becomes first
    /// responder when its tab is selected.
    ///
    /// Deferred to after the page switch, and the model's focus is restored
    /// first: `AdwTabView` moves focus into a newly selected page itself —
    /// back to where it was, or to the first focusable widget — and a pane
    /// that takes it reports focus to the model like a click would.
    private func mapped() {
        let intendedFocus = tab.focusedPaneID
        let wasZoomed = tab.isZoomed
        GLibTimeout.once(after: 0) { [weak self] in
            guard let self, gtk_widget_get_mapped(widget) != 0 else { return }
            if tab.focusedPaneID != intendedFocus, tab.layout.contains(intendedFocus) {
                tab.focus(paneID: intendedFocus)
                if wasZoomed, !tab.isZoomed { tab.toggleZoom() }
                render()
            }
            applyFocus(force: true)
        }
    }

    // MARK: - Header actions

    /// A header's split button: focuses its pane and splits it, as the macOS
    /// header does — the button acts on the pane it is in, not on whichever
    /// pane held focus before.
    func split(_ paneID: UUID, toward edge: PaneDropEdge) {
        project.select(tabID: tab.id)
        tab.focus(paneID: paneID)
        project.split(toward: edge)
    }
}

/// The grid's `ContainerLayout`. The container owns it and it owns the view,
/// which is how the widget comes to own the view.
private final class GridLayout: ContainerLayout {
    var view: PaneLayoutView?

    func allocate(_ container: UnsafeMutablePointer<GtkWidget>, width: Int32, height: Int32, baseline: Int32) {
        view?.allocate(width: width, height: height)
    }
}
