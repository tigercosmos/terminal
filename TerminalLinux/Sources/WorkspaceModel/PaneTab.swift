//
//  PaneTab.swift
//  TerminalLinux
//
//  Ported from terminal/Panes.swift (`PaneTab`) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// One entry in a project's tab strip: a split layout of panes, which pane in
/// it is focused, and whether that pane is zoomed.
///
/// Invariants, which every method keeps:
/// - `layout` holds at least one pane. A tab whose last pane closes is
///   removed by its project; it never exists empty.
/// - `focusedPaneID` names a pane in `layout`.
///
/// Only the tab's own methods mutate it, on the main actor. Tabs are made and
/// filled by their project, which adopts every content object first (its
/// surface, its change forwarding); that is why the initializers and the
/// methods that add a pane are internal. The split layout calls
/// `setFraction` when a divider drag ends, `movePane` for a dragged pane
/// header, and `focus(paneID:)` on a click.
public final class PaneTab: nonisolated ObservableObject, nonisolated Identifiable {
    public nonisolated let id = UUID()

    /// User-assigned tab name; nil when the title follows the focused pane.
    @Published public private(set) var customName: String?
    @Published public private(set) var layout: PaneNode
    @Published public private(set) var focusedPaneID: UUID
    /// The focused pane fills the tab while set. Presentation only: the tree
    /// and its fractions stay as they are underneath. Cleared by focus
    /// navigation and anything structural, so those always land on a visible
    /// layout. Not persisted, as on macOS.
    @Published public private(set) var isZoomed = false

    /// The terminal this tab follows for the panels when it holds no terminal
    /// of its own — the session a file or diff was opened from. Weak, so
    /// closing that shell drops the link.
    public weak var contextSession: TerminalSession?

    /// A fresh single-pane tab.
    init(content: PaneContent) {
        let pane = Pane(content: content)
        layout = .pane(pane)
        focusedPaneID = pane.id
    }

    /// A restored layout. `focusedPaneID` must name a pane in `layout`; the
    /// first pane is focused otherwise.
    init(layout: PaneNode, focusedPaneID: UUID, customName: String? = nil) {
        self.layout = layout
        self.focusedPaneID = layout.contains(focusedPaneID)
            ? focusedPaneID : layout.allPanes[0].id
        self.customName = customName
    }

    // MARK: - Derived

    public var allPanes: [Pane] { layout.allPanes }
    public var allContents: [PaneContent] { allPanes.map(\.content) }
    public var focusedPane: Pane? { allPanes.first { $0.id == focusedPaneID } }
    public var focusedContent: PaneContent? { focusedPane?.content }
    public var hasMultiplePanes: Bool { allPanes.count > 1 }

    /// The name the user gave, else the focused pane's title.
    public var displayTitle: String? {
        if let customName, !customName.isEmpty { return customName }
        return focusedContent?.title
    }

    public var sessions: [TerminalSession] {
        allContents.compactMap {
            if case .session(let session) = $0 { return session }
            return nil
        }
    }

    /// Refused while a diff or comparison is focused; see
    /// `PaneContent.canSplit`.
    public var canSplit: Bool { focusedContent?.canSplit ?? true }

    /// The pane holding the content object `contentID`.
    public func paneID(forContent contentID: UUID) -> UUID? {
        allPanes.first { $0.content.id == contentID }?.id
    }

    /// Sets or clears the user's name. Surrounding whitespace is trimmed and
    /// an empty name means automatic.
    public func rename(to name: String?) {
        customName = Project.normalizedCustomName(name)
    }

    // MARK: - Focus

    /// Focuses `paneID` if it is in this tab. Leaves zoom alone when the pane
    /// is already focused, so a click into a zoomed pane keeps it zoomed.
    public func focus(paneID: UUID) {
        guard paneID != focusedPaneID, layout.contains(paneID) else { return }
        unzoom()
        focusedPaneID = paneID
    }

    /// Moves focus to the nearest pane in a direction, by geometry: a pane
    /// overlapping the focused one on the other axis wins, then the nearest
    /// edge, then the nearest centre.
    public func focus(_ direction: PaneFocusDirection) {
        unzoom()
        if let neighbour = paneID(toward: direction) {
            focusedPaneID = neighbour
        }
    }

    /// The pane `focus(_:)` would move to, or nil when there is none that
    /// way — when the focus command has nothing to do and its key belongs to
    /// the terminal.
    public func paneID(toward direction: PaneFocusDirection) -> UUID? {
        let placements = layout.geometry(in: CGRect(x: 0, y: 0, width: 1, height: 1), gap: 0).panes
        guard let current = placements.first(where: { $0.pane.id == focusedPaneID })?.frame
        else { return nil }

        let scored = placements.compactMap { placement -> (UUID, CGFloat)? in
            guard placement.pane.id != focusedPaneID else { return nil }
            let frame = placement.frame
            let primary: CGFloat
            let gap: CGFloat
            let centre: CGFloat
            switch direction {
            case .left:
                guard frame.maxX <= current.minX + 0.0001 else { return nil }
                primary = current.minX - frame.maxX
                gap = Self.intervalGap(frame.minY, frame.maxY, current.minY, current.maxY)
                centre = abs(frame.midY - current.midY)
            case .right:
                guard frame.minX >= current.maxX - 0.0001 else { return nil }
                primary = frame.minX - current.maxX
                gap = Self.intervalGap(frame.minY, frame.maxY, current.minY, current.maxY)
                centre = abs(frame.midY - current.midY)
            case .up:
                guard frame.maxY <= current.minY + 0.0001 else { return nil }
                primary = current.minY - frame.maxY
                gap = Self.intervalGap(frame.minX, frame.maxX, current.minX, current.maxX)
                centre = abs(frame.midX - current.midX)
            case .down:
                guard frame.minY >= current.maxY - 0.0001 else { return nil }
                primary = frame.minY - current.maxY
                gap = Self.intervalGap(frame.minX, frame.maxX, current.minX, current.maxX)
                centre = abs(frame.midX - current.midX)
            }
            return (placement.pane.id, (gap > 0 ? 10 : 0) + gap * 5 + primary + centre * 0.01)
        }
        return scored.min(by: { $0.1 < $1.1 })?.0
    }

    /// Cycles focus through the panes in tree order, wrapping at the ends.
    public func focusNext() { cycleFocus(1) }
    public func focusPrevious() { cycleFocus(-1) }

    private func cycleFocus(_ delta: Int) {
        unzoom()
        let panes = allPanes
        guard panes.count > 1,
              let index = panes.firstIndex(where: { $0.id == focusedPaneID }) else { return }
        focusedPaneID = panes[(index + delta + panes.count) % panes.count].id
    }

    private static func intervalGap(
        _ firstMin: CGFloat, _ firstMax: CGFloat, _ secondMin: CGFloat, _ secondMax: CGFloat
    ) -> CGFloat {
        max(0, max(firstMin, secondMin) - min(firstMax, secondMax))
    }

    // MARK: - Zoom

    /// Zooms the focused pane to fill the tab, or restores the layout. A
    /// single pane has nothing to zoom out of.
    public func toggleZoom() {
        if isZoomed {
            isZoomed = false
        } else if hasMultiplePanes {
            isZoomed = true
        }
    }

    /// Guarded so the usual unzoomed case publishes nothing.
    private func unzoom() {
        if isZoomed { isZoomed = false }
    }

    // MARK: - Structure

    /// Puts `pane` beside `target` (the focused pane by default), taking half
    /// its rectangle on `edge`. Focus moves to the new pane unless
    /// `focusInserted` is false — automation splits without stealing focus.
    func split(
        _ pane: Pane, toward edge: PaneDropEdge, beside target: UUID? = nil,
        focusInserted: Bool = true
    ) {
        unzoom()
        let requested = target ?? focusedPaneID
        let target = layout.contains(requested) ? requested : allPanes[0].id
        layout = layout.inserting(pane, toward: edge, beside: target)
        if focusInserted { focusedPaneID = pane.id }
    }

    /// Grafts another tab's whole layout beside `target`, keeping its splits
    /// and fractions; its focused pane becomes focused here.
    func insert(
        _ insertedLayout: PaneNode, focusedPaneID insertedFocus: UUID,
        toward edge: PaneDropEdge, beside target: UUID
    ) {
        guard layout.contains(target), insertedLayout.contains(insertedFocus) else { return }
        unzoom()
        layout = layout.inserting(insertedLayout, toward: edge, beside: target)
        focusedPaneID = insertedFocus
    }

    /// Moves pane `dragged` to `edge` of pane `target` — the drag-to-split
    /// gesture. Focus follows the moved pane.
    public func movePane(_ dragged: UUID, _ edge: PaneDropEdge, of target: UUID) {
        guard dragged != target, layout.contains(dragged), layout.contains(target) else { return }
        unzoom()
        let result = layout.removingPane(dragged)
        guard let moved = result.pane, let remaining = result.node,
              remaining.contains(target) else { return }
        layout = remaining.inserting(moved, toward: edge, beside: target)
        focusedPaneID = moved.id
    }

    /// Removes pane `id`, collapsing its split, and moves focus to the
    /// nearest survivor in tree order when it was focused. Returns false when
    /// it was the last pane: the tab is then unchanged and the caller removes
    /// the tab itself, which keeps the never-empty invariant.
    @discardableResult
    func removePane(_ id: UUID) -> Bool {
        let panesBefore = allPanes
        guard let index = panesBefore.firstIndex(where: { $0.id == id }) else { return true }
        let result = layout.removingPane(id)
        guard result.pane != nil, let remaining = result.node else { return false }
        let wasFocused = focusedPaneID == id
        layout = remaining
        if wasFocused {
            let survivors = allPanes
            focusedPaneID = survivors[min(index, survivors.count - 1)].id
        }
        // Losing the zoomed pane, or the split itself, drops back to the
        // layout; a hidden sibling closing under the zoom does not.
        if wasFocused || allPanes.count <= 1 { unzoom() }
        return true
    }

    // MARK: - Sizes

    /// One keyboard-resize step, as a share of the split's length.
    static let resizeStep: CGFloat = 0.05
    /// The smallest share a pane can be resized to, by keyboard or by drag.
    public static let minimumShare: CGFloat = 0.1

    /// Commits a divider position: the share of split `splitID`'s length its
    /// first child takes, clamped to `minimumShare`. The layout calls this
    /// when a drag ends, not on every motion event — every commit publishes
    /// and schedules a save.
    public func setFraction(of splitID: UUID, to fraction: CGFloat) {
        guard let current = layout.fraction(of: splitID) else { return }
        let clamped = Self.clampedFraction(fraction)
        guard clamped != current else { return }
        layout = layout.settingFraction(of: splitID, to: clamped)
    }

    static func clampedFraction(_ fraction: CGFloat) -> CGFloat {
        min(max(fraction, minimumShare), 1 - minimumShare)
    }

    /// Sets every run of panes back to equal shares.
    /// Whether `equalize()` would change anything: the tab is zoomed, or a
    /// divider is off its even place.
    public var canEqualize: Bool {
        hasMultiplePanes && (isZoomed || !Self.sameFractions(layout, layout.equalized()))
    }

    private static func sameFractions(_ lhs: PaneNode, _ rhs: PaneNode) -> Bool {
        switch (lhs, rhs) {
        case (.pane, .pane):
            true
        case let (.split(left), .split(right)):
            abs(left.fraction - right.fraction) < 0.0001
                && sameFractions(left.first, right.first) && sameFractions(left.second, right.second)
        default:
            false
        }
    }

    public func equalize() {
        unzoom()
        guard hasMultiplePanes else { return }
        layout = layout.equalized()
    }

    /// Moves the nearest divider on `direction`'s axis one step that way:
    /// the divider on that side of the focused pane when there is one, so the
    /// pane grows; at the edge the opposite divider, so it shrinks.
    public func resize(_ direction: PaneFocusDirection) {
        unzoom()
        guard let step = resizeStep(direction) else { return }
        setFraction(of: step.splitID, to: step.fraction)
    }

    /// Whether `resize(_:)` would move a divider: false with no split on
    /// that axis, or with the divider already at its limit — when the
    /// resize command has nothing to do and its key belongs to the terminal.
    public func canResize(_ direction: PaneFocusDirection) -> Bool {
        resizeStep(direction) != nil
    }

    private func resizeStep(_ direction: PaneFocusDirection) -> (splitID: UUID, fraction: CGFloat)? {
        let axis: PaneSplitAxis = direction == .left || direction == .right ? .horizontal : .vertical
        let sign = direction == .right || direction == .down ? 1 : -1
        guard let ancestors = layout.ancestors(of: focusedPaneID) else { return nil }
        let matching = ancestors.reversed().filter { $0.axis == axis }
        guard let split = matching.first(where: { $0.paneIsInFirstChild == (sign > 0) })
                ?? matching.first,
              let fraction = layout.fraction(of: split.id) else { return nil }
        let moved = Self.clampedFraction(fraction + CGFloat(sign) * Self.resizeStep)
        return moved == fraction ? nil : (split.id, moved)
    }
}

/// A direction for pane focus and keyboard resize.
public nonisolated enum PaneFocusDirection: Sendable, CaseIterable {
    case left, right, up, down
}
