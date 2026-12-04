//
//  ProjectPages.swift
//  TerminalLinux
//
//  The content side of terminal/ContentView.swift's tabs at 776b0ae: the
//  selected tab's view, and where a tab dragged off the strip lands
//  (`TabSplitDragCoordinator`).
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// One project's tab contents, a page per `PaneTab` in a `GtkStack`, the
/// model's selection shown.
///
/// The model decides; the stack only shows. A page is added when its tab
/// appears in the model's `tabs` and removed once it has left them — never
/// earlier: `Project.close` may keep a tab (unsaved edits).
///
/// Page children are made once per tab by the app's `TabContentFactory` and
/// stay the same widgets for the tab's life: the order of the stack's
/// children means nothing, so a reorder touches none of them, and a project
/// switch only hides this whole view, so no terminal is ever unparented by
/// either. A page not shown is unmapped but stays realized, as `GtkStack`
/// keeps its children, so a terminal's GL state survives a tab switch.
///
/// Ownership: `container` is a page of the tabs view's stack and owns the
/// page stack, which owns the children; each child owns its `ShellView`
/// (`Ownership.attach`). This object is owned by the `ProjectTabsView` and
/// dropped with the project; it keeps non-owning pointers, and every
/// closure captures it weakly.
final class ProjectPages {
    let projectID: UUID
    private(set) weak var project: Project?
    /// What the tabs view's stack shows for this project: the pages, or
    /// the "No open sessions" state in their place.
    let container: UnsafeMutablePointer<GtkWidget>
    let stack: UnsafeMutablePointer<GtkWidget>
    let emptyState: UnsafeMutablePointer<GtkWidget>

    private let makeTabContent: TabContentFactory
    /// Each tab's page child.
    private(set) var pages: [UUID: UnsafeMutablePointer<GtkWidget>] = [:]
    /// Each tab's content, which its page's child owns, for handing a tab
    /// dropped on it to it (`TabDropTarget`).
    private var contents: [UUID: WeakContent] = [:]
    /// The content a tab in flight was last shown over, to clear.
    private weak var tabDropContent: (any TabDropTarget)?

    init(project: Project, makeTabContent: @escaping TabContentFactory, newSession: @escaping @MainActor () -> Void) {
        projectID = project.id
        self.project = project
        self.makeTabContent = makeTabContent

        stack = gtk_stack_new()!
        gtk_stack_set_transition_type(terminal_gtk_stack(stack), GTK_STACK_TRANSITION_TYPE_NONE)
        // Every page is as large as the shown one: a hidden terminal keeps
        // the size it will have when shown, and never makes the window grow.
        gtk_stack_set_hhomogeneous(terminal_gtk_stack(stack), 1)
        gtk_stack_set_vhomogeneous(terminal_gtk_stack(stack), 1)
        gtk_widget_set_vexpand(stack, 1)
        gtk_widget_set_hexpand(stack, 1)

        emptyState = EmptyState.make(
            title: SidebarText.noOpenSessions, buttonLabel: SidebarText.newSession,
            command: .newSession, action: newSession
        )
        container = Widgets.box(GTK_ORIENTATION_VERTICAL, [stack, emptyState])
    }

    // MARK: - Model to view

    /// Makes the pages match the model: removes pages whose tab is gone,
    /// adds a page for each new tab, and shows the model's selection.
    /// Existing pages keep their children.
    func reconcile() {
        guard let project else { return }
        let tabs = project.tabs
        let live = Set(tabs.map(\.id))
        for (tabID, page) in pages where !live.contains(tabID) {
            contents[tabID] = nil
            pages[tabID] = nil
            gtk_stack_remove(terminal_gtk_stack(stack), page)
        }
        for tab in tabs where pages[tab.id] == nil {
            insertPage(for: tab, project: project)
        }
        if let selectedID = project.selectedTabID, let page = pages[selectedID],
           gtk_stack_get_visible_child(terminal_gtk_stack(stack)) != page {
            gtk_stack_set_visible_child(terminal_gtk_stack(stack), page)
        }
        gtk_widget_set_visible(stack, tabs.isEmpty ? 0 : 1)
        gtk_widget_set_visible(emptyState, tabs.isEmpty ? 1 : 0)
    }

    private func insertPage(for tab: PaneTab, project: Project) {
        let content = makeTabContent(tab, project)
        // The page's child owns the view showing it, so the view goes when
        // the page does.
        Ownership.attach(content, to: content.widget)
        gtk_stack_add_child(terminal_gtk_stack(stack), content.widget)
        contents[tab.id] = WeakContent(content: content)
        pages[tab.id] = content.widget
    }

    // MARK: - A tab dropped on a pane

    // The strip carries the drag (`TabStrip`): each motion, and the drop,
    // come here at a point of one of its widgets, and go on to the shown
    // tab's content in its own coordinates, which merges the dragged tab
    // into its split (`TabDropTarget`, the split layout's).

    /// The shown tab's content, and `point` of `widget` in its coordinates.
    private func shownContent(
        at point: CGPoint, of widget: UnsafeMutablePointer<GtkWidget>
    ) -> (content: any TabDropTarget, point: CGPoint)? {
        guard let selected = project?.selectedTabID,
              let content = contents[selected]?.content as? any TabDropTarget,
              gtk_widget_get_mapped(content.widget) != 0 else { return nil }
        var x = 0.0
        var y = 0.0
        guard gtk_widget_translate_coordinates(widget, content.widget, point.x, point.y, &x, &y) != 0
        else { return nil }
        return (content, CGPoint(x: x, y: y))
    }

    /// The tab in flight is over `point` of `widget`: the shown tab's
    /// content says whether, and where, it would merge.
    @discardableResult
    func tabDragMoved(to point: CGPoint, of widget: UnsafeMutablePointer<GtkWidget>, from tabID: UUID?) -> Bool {
        guard let (content, local) = shownContent(at: point, of: widget) else {
            clearTabDrop()
            return false
        }
        if tabDropContent !== content { tabDropContent?.clearTabDrop() }
        tabDropContent = content
        return content.tabDragMoved(to: local, from: tabID)
    }

    /// The tab was dropped at `point` of `widget`.
    @discardableResult
    func performTabDrop(_ tabID: UUID, at point: CGPoint, of widget: UnsafeMutablePointer<GtkWidget>) -> Bool {
        defer { clearTabDrop() }
        guard let (content, local) = shownContent(at: point, of: widget) else { return false }
        return content.performTabDrop(tabID, at: local)
    }

    func clearTabDrop() {
        tabDropContent?.clearTabDrop()
        tabDropContent = nil
    }

    // MARK: - Lookups

    func page(for tabID: UUID) -> UnsafeMutablePointer<GtkWidget>? { pages[tabID] }

    /// The page shown, if any.
    var shownPage: UnsafeMutablePointer<GtkWidget>? {
        gtk_widget_get_visible(stack) != 0 ? gtk_stack_get_visible_child(terminal_gtk_stack(stack)) : nil
    }

    /// Page children, in the model's order.
    var children: [UnsafeMutablePointer<GtkWidget>] {
        (project?.tabs ?? []).compactMap { pages[$0.id] }
    }
}

/// A tab's content, which its page's child owns, held without owning it.
private struct WeakContent {
    weak var content: (any ShellView)?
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
