//
//  PaneClipboard+Menu.swift
//  TerminalLinux
//

import CGtk
import Foundation
import GtkInterop
import SurfacePointer
import TerminalPane

/// The pane's context menu: the macOS `AlacrittyTerminalView.contextMenu`,
/// as a `GMenu` shown by a `GtkPopoverMenu` and backed by a
/// `GSimpleActionGroup` on the drawing area.
///
/// Items, in sections: Copy and Paste; Select All and Clear Terminal; the
/// link items when the menu was opened on a link — New Browser Tab and Pane
/// for an http or https URL (`PaneLinkTarget.browserURL`), New File Tab and
/// Pane for a file that exists — or, inside ssh, for a path on the host
/// (`PaneLinkTarget.hostFile`), which the app's `linkTarget` resolves there
/// and its file closures open there; and the four
/// splits. The link and split items are the app's to carry out, so each is
/// left out while its closure is nil. Copy is enabled only with a selection
/// and Paste only when the clipboard holds something to paste, as macOS
/// validates them.
extension PaneClipboard {
    /// The action group's name on the drawing area: items name their action
    /// `terminal-pane.<action>`.
    public static let actionPrefix = "terminal-pane"

    /// Every action the menu can name, in menu order.
    public enum MenuAction: String, CaseIterable, Sendable {
        case copy
        case paste
        case selectAll = "select-all"
        case clear
        case newBrowserTab = "new-browser-tab"
        case newBrowserPane = "new-browser-pane"
        case newFileTab = "new-file-tab"
        case newFilePane = "new-file-pane"
        case splitRight = "split-right"
        case splitLeft = "split-left"
        case splitUp = "split-up"
        case splitDown = "split-down"

        public var detailedName: String { "\(PaneClipboard.actionPrefix).\(rawValue)" }
    }

    /// The action group the menu's items resolve against, to query enabled
    /// states with `g_action_group_get_action_enabled`. Valid while this
    /// attachment lives, detached or not; take a reference to keep it longer.
    public var menuActionGroup: OpaquePointer {
        terminal_g_action_group(UnsafeMutableRawPointer(actionGroup))
    }

    /// The pointer's `showContextMenu(at:link:)`: pops the menu up at
    /// `point`, in the drawing area's coordinates. `link` is the link under
    /// the pointer when the open modifier was held, as macOS offers link
    /// items only on a Command-click.
    public func showContextMenu(at point: CGPoint, link: PointerLink?) {
        guard isAttached else { return }
        gtk_widget_grab_focus(pane.drawingArea)
        let model = contextMenuModel(link: link)
        defer { g_object_unref(UnsafeMutableRawPointer(model)) }

        if popover == nil {
            let popoverWidget = gtk_popover_menu_new_from_model(nil)!
            // On the overlay, not the drawing area: a popover is sized and
            // placed by its parent's size_allocate, which a widget with a
            // layout manager (the overlay) does on its own and GtkGLArea,
            // having none, never does — a menu whose items change between
            // showings then keeps its first height and is cut off.
            gtk_widget_set_parent(popoverWidget, pane.widget)
            gtk_popover_set_has_arrow(terminal_gtk_popover(popoverWidget), 0)
            gtk_widget_set_halign(popoverWidget, GTK_ALIGN_START)
            popover = popoverWidget
        }
        guard let popover else { return }
        gtk_popover_menu_set_menu_model(terminal_gtk_popover_menu(popover), model)
        var x = Double(point.x)
        var y = Double(point.y)
        gtk_widget_translate_coordinates(pane.drawingArea, pane.widget, Double(point.x), Double(point.y), &x, &y)
        var target = GdkRectangle(x: Int32(x), y: Int32(y), width: 1, height: 1)
        gtk_popover_set_pointing_to(terminal_gtk_popover(popover), &target)
        gtk_popover_popup(terminal_gtk_popover(popover))
    }

    /// The popover, while one has been made: for a check to pop it down.
    public var contextMenuPopover: UnsafeMutablePointer<GtkWidget>? { popover }

    /// Builds the menu for `link`, and sets every action's enabled state and
    /// the link the link items act on to match it. Returns a new reference
    /// the caller unrefs; `showContextMenu` is this plus the popover.
    public func contextMenuModel(link: PointerLink?) -> UnsafeMutablePointer<GMenuModel> {
        menuLinkTarget = link.flatMap { resolveLink($0.value) }
        updateActionStates()

        func item(_ label: PaneClipboardText, _ action: MenuAction) -> MenuItem {
            .action(label.localized, action.detailedName)
        }
        let linkItems: [MenuItem?]
        switch menuLinkTarget {
        case .url where menuLinkTarget?.browserURL != nil:
            linkItems = [
                onNewBrowserTab.map { _ in item(.newBrowserTab, .newBrowserTab) },
                onNewBrowserPane.map { _ in item(.newBrowserPane, .newBrowserPane) },
            ]
        case .file, .hostFile:
            linkItems = [
                onNewFileTab.map { _ in item(.newFileTab, .newFileTab) },
                onNewFilePane.map { _ in item(.newFilePane, .newFilePane) },
            ]
        case .url, nil:
            // A link no browser should open: no browser items.
            linkItems = []
        }
        let groups: [[MenuItem]] = [
            [item(.copy, .copy), item(.paste, .paste)],
            [item(.selectAll, .selectAll), item(.clearTerminal, .clear)],
            linkItems.compactMap { $0 },
            onSplit == nil ? [] : [
                item(.splitRight, .splitRight), item(.splitLeft, .splitLeft),
                item(.splitUp, .splitUp), item(.splitDown, .splitDown),
            ],
        ]
        // A section is what draws the separator between groups of items; a
        // group with nothing in it is left out rather than made an empty one.
        let menu = Menus.make(groups.filter { !$0.isEmpty }.map { .section($0) })
        return terminal_g_menu_model(UnsafeMutableRawPointer(menu))
    }

    private func resolveLink(_ value: String) -> PaneLinkTarget? {
        if let linkTarget { return linkTarget(value) }
        return PaneLinkTarget(resolving: value, relativeTo: foregroundWorkingDirectory(), home: home())
    }

    /// The foreground job's directory, then the shell's: where a relative
    /// path printed by the running program most likely starts. Nil when
    /// neither can be read, and then a relative path resolves to nothing —
    /// as a Ctrl-click on it does — rather than to whatever happens to sit
    /// at that path under the home directory.
    private func foregroundWorkingDirectory() -> String? {
        let pids = [pane.session?.foregroundPID, pane.session?.childPID].compactMap { $0 }
        for pid in pids where pid > 0 {
            if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/cwd") {
                return path
            }
        }
        return nil
    }

    private func updateActionStates() {
        let hasSession = isPaneLive && pane.session != nil
        let enabled: [MenuAction: Bool] = [
            .copy: hasSession && pane.session?.hasSelection == true,
            .paste: hasSession && canPaste,
            .selectAll: hasSession,
            .clear: hasSession,
            .newBrowserTab: menuLinkTarget?.browserURL != nil,
            .newBrowserPane: menuLinkTarget?.browserURL != nil,
        ]
        for action in MenuAction.allCases {
            guard let simple = actions[action.rawValue] else { continue }
            // Link and split items are only in the menu when they can act.
            g_simple_action_set_enabled(simple, (enabled[action] ?? true) ? 1 : 0)
        }
    }

    func installMenuActions() {
        for action in MenuAction.allCases {
            let simple = g_simple_action_new(action.rawValue, nil)!
            PaneClipboardSignal.onActivate(UnsafeMutableRawPointer(simple)) { [weak self] in
                self?.perform(action)
            }
            g_action_map_add_action(
                terminal_g_action_map(UnsafeMutableRawPointer(actionGroup)), simple
            )
            // The group keeps its own reference; this one is kept only as a
            // handle for setting the enabled state.
            actions[action.rawValue] = simple
            g_object_unref(UnsafeMutableRawPointer(simple))
        }
        gtk_widget_insert_action_group(
            pane.drawingArea, Self.actionPrefix, terminal_g_action_group(UnsafeMutableRawPointer(actionGroup))
        )
    }

    func removeMenu() {
        if let popover {
            gtk_popover_popdown(terminal_gtk_popover(popover))
            gtk_widget_unparent(popover)
            self.popover = nil
        }
        gtk_widget_insert_action_group(pane.drawingArea, Self.actionPrefix, nil)
    }

    private func perform(_ action: MenuAction) {
        guard isAttached else { return }
        switch action {
        case .copy: copy()
        case .paste: paste()
        case .selectAll: selectAll()
        case .clear: clear()
        case .newBrowserTab, .newBrowserPane:
            guard let url = menuLinkTarget?.browserURL else { return }
            (action == .newBrowserTab ? onNewBrowserTab : onNewBrowserPane)?(url.absoluteString)
        case .newFileTab, .newFilePane:
            // Which machine a path is on is in `menuLinkTarget`, which the
            // app's closures read; the path is the same either way.
            let path: String
            switch menuLinkTarget {
            case .file(let file): path = file.path
            case .hostFile(let hostPath): path = hostPath
            case .url, nil: return
            }
            (action == .newFileTab ? onNewFileTab : onNewFilePane)?(path)
        case .splitRight: onSplit?(.right)
        case .splitLeft: onSplit?(.left)
        case .splitUp: onSplit?(.up)
        case .splitDown: onSplit?(.down)
        }
    }
}
