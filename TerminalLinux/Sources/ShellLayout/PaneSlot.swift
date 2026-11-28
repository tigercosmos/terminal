//
//  PaneSlot.swift
//  TerminalLinux
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// One tile of the grid: the pane's header (only while the tab is split),
/// then its surface — or, for content with no surface, a placeholder naming
/// it. The macOS `PaneView` and `PaneHeaderView`. A terminal's header shows
/// its agent's badge, from the view's `AgentStatusSource`, when the agent
/// is starting, working, blocked or done.
///
/// A slot is keyed by pane ID and lives as long as its pane is in the tab, so
/// a split, a sibling closing, a move or a zoom only gives the same slot a
/// new frame: the surface widget inside is never unparented by any of them.
/// It is re-parented only when its pane arrives from another tab (a tab
/// dragged into this one's split), and then from that tab's slot.
///
/// Ownership: the grid owns `root` and everything in it, apart from the
/// surface widget, which the surface owns and the slot only borrows. The
/// view owns the slot object; the slot's signal closures hold it weakly, and
/// it holds the view weakly.
final class PaneSlot {
    let paneID: UUID
    let content: PaneContent
    /// A vertical box: header, then `holder`. Its classes carry the focus
    /// ring.
    let root: UnsafeMutablePointer<GtkWidget>
    let header: UnsafeMutablePointer<GtkWidget>
    /// The header's icon and title: what a click focuses and a drag moves.
    let moveHandle: UnsafeMutablePointer<GtkWidget>
    /// Holds exactly one child, the surface widget or the placeholder, and
    /// gives it the whole area below the header.
    let holder: UnsafeMutablePointer<GtkWidget>
    private(set) var splitRightButton: UnsafeMutablePointer<GtkWidget>!
    private(set) var splitDownButton: UnsafeMutablePointer<GtkWidget>!

    let headerIcon: UnsafeMutablePointer<GtkWidget>
    private let titleLabel: UnsafeMutablePointer<GtkWidget>
    private let dirtyDot: UnsafeMutablePointer<GtkWidget>
    /// The agent's badge, for a terminal; after the title, as on macOS.
    let agentBadge = AgentBadge()
    /// The surface widget this slot parented, while it may still be there.
    private(set) var surfaceWidget: UnsafeMutablePointer<GtkWidget>?
    private(set) var placeholder: UnsafeMutablePointer<GtkWidget>?
    private var placeholderLabel: UnsafeMutablePointer<GtkWidget>?
    private var dragHotSpot = (x: 0.0, y: 0.0)
    private weak var view: PaneLayoutView?

    init(pane: Pane, view: PaneLayoutView) {
        paneID = pane.id
        content = pane.content
        self.view = view

        // Every title here is the shown one, never raw: a program picks
        // its terminal's title, a repository its files' names.
        titleLabel = Widgets.label(pane.content.shownTitle, classes: [PaneLayoutStyle.headerTitle])
        gtk_widget_set_hexpand(titleLabel, 1)
        dirtyDot = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [PaneLayoutStyle.dirtyDot])
        gtk_widget_set_valign(dirtyDot, GTK_ALIGN_CENTER)
        headerIcon = gtk_image_new_from_icon_name(Self.iconName(for: pane.content))!
        moveHandle = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [headerIcon, titleLabel, dirtyDot, agentBadge.widget])
        gtk_widget_set_hexpand(moveHandle, 1)
        header = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [moveHandle], classes: [PaneLayoutStyle.header])

        holder = Container.make()
        gtk_widget_set_hexpand(holder, 1)
        gtk_widget_set_vexpand(holder, 1)
        root = Widgets.box(GTK_ORIENTATION_VERTICAL, [header, holder], classes: [PaneLayoutStyle.pane])
        // Hiding the ring's corners needs no clip: what shows through them
        // is the grid's own terminal-colored background.
        gtk_widget_set_overflow(root, GTK_OVERFLOW_VISIBLE)

        splitRightButton = splitButton(
            icon: "view-dual-symbolic", title: PaneLayoutText.splitRight, command: .splitRight, edge: .right
        )
        splitDownButton = splitButton(
            icon: "view-continuous-symbolic", title: PaneLayoutText.splitDown, command: .splitDown, edge: .bottom
        )
        gtk_box_append(terminal_gtk_box(header), splitRightButton)
        gtk_box_append(terminal_gtk_box(header), splitDownButton)

        attachControllers()
        // Renders at once, which also puts the surface or placeholder in.
        observeContent()
        if case .session(let session) = content {
            let id = session.id
            view.agentStatus.observe(owner: root) { [weak self, weak view] in
                guard let self, let view else { return }
                agentBadge.apply(view.agentStatus.badge(id))
            }
        }
    }

    // MARK: - State

    /// Applies what the tab says about this pane. `isSplit` shows the header
    /// and the ring; `isShown` is false for the panes a zoom hides, and a zoom
    /// leaves nothing to move the shown one onto.
    func update(isSplit: Bool, isFocused: Bool, isShown: Bool, allowsMove: Bool) {
        gtk_widget_set_visible(header, isSplit ? 1 : 0)
        // The open hand macOS shows over a movable header.
        gtk_widget_set_cursor_from_name(moveHandle, allowsMove ? "grab" : nil)
        Widgets.setClass(root, PaneLayoutStyle.splitPane, isSplit)
        Widgets.setClass(root, PaneLayoutStyle.focusedPane, isSplit && isFocused)
        // Hidden, not unparented: an unmapped child stays realized, so a
        // terminal's GL context and glyph atlas survive the zoom and nothing
        // is drawn or laid out for it meanwhile — what `GtkStack` does with
        // the pages it is not showing. Unparenting would unrealize it, and
        // unzooming would rebuild every hidden terminal's GL state at once.
        gtk_widget_set_child_visible(root, isShown ? 1 : 0)
    }

    /// Dims the pane being carried by a move, as macOS does.
    func setMoving(_ isMoving: Bool) {
        gtk_widget_set_opacity(root, isMoving ? 0.55 : 1)
    }

    /// Whether `window`'s focus widget is anywhere in this pane — its
    /// surface, its placeholder or its header's buttons.
    func containsFocus(of window: OpaquePointer) -> Bool {
        Widgets.containsFocus(root, root: window)
    }

    /// Moves keyboard focus into the pane: the surface's own `focus()` — which
    /// reports focus back to the model, where it is a no-op — or the
    /// placeholder, so keys stop going to the pane focused before.
    func focusContent() {
        if let surface = content.surface as? any PaneSurfaceWidget, surfaceWidget == surface.widget {
            surface.focus()
        } else if let placeholder {
            gtk_widget_grab_focus(placeholder)
        }
    }

    // MARK: - Content

    /// Shows the surface's widget when the content has one, the placeholder
    /// otherwise. Safe to call on every render: it changes nothing when the
    /// right child is already in place.
    func showContent() {
        guard let surface = content.surface as? any PaneSurfaceWidget else {
            releaseSurface()
            showPlaceholder()
            return
        }
        let widget = surface.widget
        if surfaceWidget == widget, gtk_widget_get_parent(widget) == holder { return }
        // A tab merged into another's split keeps its grid until its page
        // goes — after a tab drag, a turn or more later — and that grid's
        // tiles still follow the contents now shown in the other tab. Taking
        // the terminal back there would pull it out of the tab on screen,
        // and every change of title would move it to and fro.
        guard view?.isTabInProject != false else {
            releaseSurface()
            return
        }
        releaseSurface()
        removePlaceholder()
        // Still in the slot of the tab it came from, when that tab was merged
        // into this one and has not rendered since. The surface holds its own
        // reference, so taking it out does not free it.
        if gtk_widget_get_parent(widget) != nil { gtk_widget_unparent(widget) }
        gtk_widget_set_hexpand(widget, 1)
        gtk_widget_set_vexpand(widget, 1)
        Container.append(widget, to: holder)
        surfaceWidget = widget
    }

    /// Takes the surface widget out, if it is still here, without ending it:
    /// the content's surface owns the widget, and closing it is the model's
    /// call. Before the slot goes, so the grid's teardown never touches a
    /// widget it does not own.
    func releaseSurface() {
        guard let widget = surfaceWidget else { return }
        if gtk_widget_get_parent(widget) == holder { Container.remove(widget) }
        surfaceWidget = nil
    }

    private func showPlaceholder() {
        if let placeholder, let placeholderLabel {
            // The name a screen reader announces is a copy, set apart from
            // the label's text: it follows a rename only when set again.
            let title = content.shownTitle
            if setText(placeholderLabel, title) { Widgets.setAccessibleLabel(placeholder, title) }
            return
        }
        let icon = gtk_image_new_from_icon_name(Self.iconName(for: content))!
        gtk_image_set_pixel_size(terminal_gtk_image(icon), 32)
        let title = content.shownTitle
        let label = Widgets.label(title, classes: [CSSClass.heading], xalign: 0.5)
        let box = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 8, [icon, label], classes: [PaneLayoutStyle.placeholder])
        gtk_widget_set_halign(box, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(box, GTK_ALIGN_CENTER)
        // Focusable so focusing this pane takes keys away from the one
        // focused before, as clicking any macOS pane does.
        gtk_widget_set_focusable(box, 1)
        Widgets.setAccessibleLabel(box, title)
        Container.append(box, to: holder)
        placeholder = box
        placeholderLabel = label
    }

    private func removePlaceholder() {
        guard let placeholder else { return }
        Container.remove(placeholder)
        self.placeholder = nil
        placeholderLabel = nil
    }

    /// Follows the content object itself — a terminal's title, a file's
    /// unsaved state — the way the macOS header's per-kind views observe it,
    /// so a title change re-renders this header and nothing else.
    private func observeContent() {
        let render: @MainActor () -> Void = { [weak self] in self?.contentChanged() }
        switch content {
        case .session(let session): session.observe(owner: root, render)
        case .file(let file): file.observe(owner: root, render)
        case .browser(let browser): browser.observe(owner: root, render)
        case .diff(let compare), .compare(let compare): compare.observe(owner: root, render)
        }
    }

    private func contentChanged() {
        setText(titleLabel, content.shownTitle)
        // A file's or a diff's own icon, as macOS's header; it follows a
        // rename. The kind's symbol stays where those cannot be drawn.
        if let path = content.fileIconPath, FileTypeIconImage.show(path: path, size: 13, in: headerIcon) {
            Widgets.addClasses(headerIcon, [PaneLayoutStyle.headerFileIcon])
        }
        // A browser's page icon, the globe until the page has one, and its
        // address as the title's help text, as macOS's header shows them.
        if case .browser(let browser) = content {
            let image = terminal_gtk_image(headerIcon)
            if let favicon = (browser.surface as? BrowserFaviconSource)?.favicon {
                gtk_image_set_from_paintable(image, terminal_gdk_paintable(UnsafeMutableRawPointer(favicon)))
                gtk_image_set_pixel_size(image, 13)
            } else {
                gtk_image_set_from_icon_name(image, Self.iconName(for: content))
                gtk_image_set_pixel_size(image, -1)
            }
            gtk_widget_set_tooltip_text(titleLabel, browser.urlString.isEmpty ? nil : UntrustedText.singleLine(browser.urlString))
        }
        gtk_widget_set_visible(dirtyDot, content.isDirty ? 1 : 0)
        // Diffs and comparisons refuse a split; say so rather than ignore
        // the click.
        gtk_widget_set_sensitive(splitRightButton, content.canSplit ? 1 : 0)
        gtk_widget_set_sensitive(splitDownButton, content.canSplit ? 1 : 0)
        showContent()
    }

    /// Sets `label`'s text; true when that changed it.
    @discardableResult
    private func setText(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String) -> Bool {
        let gtkLabel = terminal_gtk_label(label)
        if let current = gtk_label_get_text(gtkLabel), String(cString: current) == text { return false }
        gtk_label_set_text(gtkLabel, text)
        return true
    }

    // MARK: - Header

    private func splitButton(
        icon: String, title: String, command: CommandID, edge: PaneDropEdge
    ) -> UnsafeMutablePointer<GtkWidget> {
        let button = Widgets.button(
            icon: icon, tooltip: PaneLayoutText.tooltip(title, command: command), accessibleLabel: title
        ) { [weak self] in
            guard let self else { return }
            view?.split(paneID, toward: edge)
        }
        gtk_widget_set_valign(button, GTK_ALIGN_CENTER)
        // A click should not leave keyboard focus on the button; the split's
        // new terminal takes it.
        gtk_widget_set_focus_on_click(button, 0)
        return button
    }

    private func attachControllers() {
        // Any button, in the capture phase and never claimed: a press
        // anywhere in the pane focuses it first and still reaches the
        // terminal, the header buttons or the placeholder underneath —
        // `onTapGesture(perform: focus)` and the terminal's `onFocused` in
        // one place.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), 0)
        gtk_event_controller_set_propagation_phase(click, GTK_PHASE_CAPTURE)
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, _, _ in
            guard let self else { return }
            view?.paneActivated(paneID)
        }
        gtk_widget_add_controller(root, click)

        // Keyboard focus arriving by Tab — at a header button, or the
        // placeholder — focuses the pane too. A terminal reports its own
        // focus to the model; this covers what is not a surface.
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "enter") { [weak self] in
            guard let self else { return }
            view?.paneActivated(paneID)
        }
        gtk_widget_add_controller(root, focus)

        // The header's title is the handle that moves the pane.
        let source = gtk_drag_source_new()!
        gtk_drag_source_set_actions(source, GDK_ACTION_MOVE)
        GObjectSignal.onDragPrepare(UnsafeMutableRawPointer(source)) { [weak self] x, y in
            guard let self, let view else { return nil }
            dragHotSpot = (x, y)
            return view.prepareMove(of: paneID)
        }
        GObjectSignal.onObject(UnsafeMutableRawPointer(source), "drag-begin") { [weak self] _ in
            guard let self else { return }
            // The header's own icon and title under the pointer, as the macOS
            // drag carries a label rather than the whole pane. Without one
            // GTK would draw the payload — an internal ID — as text.
            let paintable = gtk_widget_paintable_new(moveHandle)
            gtk_drag_source_set_icon(source, paintable, Int32(dragHotSpot.x), Int32(dragHotSpot.y))
            g_object_unref(UnsafeMutableRawPointer(paintable))
            view?.moveBegan(paneID)
        }
        LayoutSignal.onDragEnd(UnsafeMutableRawPointer(source)) { [weak self] in
            self?.view?.moveEnded()
        }
        gtk_widget_add_controller(moveHandle, source)
    }

    static func iconName(for content: PaneContent) -> String {
        switch content {
        case .session: "utilities-terminal-symbolic"
        case .file: "text-x-generic-symbolic"
        case .browser: "web-browser-symbolic"
        case .diff: "document-edit-symbolic"
        case .compare: "object-flip-horizontal-symbolic"
        }
    }
}
