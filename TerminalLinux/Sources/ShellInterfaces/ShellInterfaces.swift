//
//  ShellInterfaces.swift
//  TerminalLinux
//

import CGtk
import WorkspaceModel

// Where the pieces of the app shell meet. The shell is built as separate
// modules — the split layout, the sessions that put terminals in it, the
// sidebar and tabs — that never import one another: each takes what it needs
// from the others as one of the types here, and the app joins them. That
// keeps every piece buildable and testable alone, and makes this file the
// whole of what they must agree on.

/// One piece of the shell: an object that owns a widget.
///
/// Ownership follows `GtkInterop.Ownership`: whoever puts `widget` in a
/// parent keeps the view alive by attaching it to the widget, so a view lives
/// exactly as long as its widget does. A view refers to its own widget
/// without owning it, and every signal closure captures the view weakly.
public protocol ShellView: AnyObject {
    /// Floating until parented, as GTK's own constructors return widgets.
    var widget: UnsafeMutablePointer<GtkWidget> { get }
}

/// A pane surface that can be shown: the model's `PaneSurface`, plus the
/// widget the split layout places.
///
/// Unlike a `ShellView`, the surface owns its widget — it holds a reference
/// for as long as it lives — because the layout unparents and re-parents the
/// widget whenever the split tree changes, and a terminal must survive that
/// with its shell running. The layout never destroys it; `close()` on the
/// surface is what ends it.
public protocol PaneSurfaceWidget: PaneSurface {
    var widget: UnsafeMutablePointer<GtkWidget> { get }
}

/// Makes the view that shows one tab's panes. The tabs piece calls it for
/// each tab it adds a page for; the app supplies the split layout's.
public typealias TabContentFactory = @MainActor (_ tab: PaneTab, _ project: Project) -> any ShellView
