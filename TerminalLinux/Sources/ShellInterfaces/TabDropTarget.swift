//
//  TabDropTarget.swift
//  TerminalLinux
//

import Foundation

/// A tab's content that takes another tab dragged off the strip: the split
/// layout, which grafts the dragged tab's panes beside the pane under the
/// pointer (macOS's `TabSplitDragCoordinator`).
///
/// The tabs piece receives the drag, not the content: libadwaita 1.1 makes
/// every page's child unable to take pointer input while a tab is in flight
/// (`AdwTabView:is-transferring-page`), so only the tab view itself sees
/// it. The tabs piece hands each motion and the drop on to the shown tab's
/// content, in that content's own coordinates.
public protocol TabDropTarget: ShellView {
    /// The dragged tab — nil until it is known — is over `point`. True when
    /// a drop here would merge it, and the content shows where.
    @discardableResult
    func tabDragMoved(to point: CGPoint, from tabID: UUID?) -> Bool

    /// The dragged tab was dropped at `point`. True when it merged.
    @discardableResult
    func performTabDrop(_ tabID: UUID, at point: CGPoint) -> Bool

    /// The drag left, or ended elsewhere: nothing shows where it would go.
    func clearTabDrop()
}
