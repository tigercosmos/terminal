//
//  TabStripItem.swift
//  TerminalLinux
//
//  One tab of terminal/ContentView.swift's strip (`PaneTabItem`,
//  `TabItemChrome`, `TabRenameChrome`) at 776b0ae, in GTK widgets.
//

import CGtk
import CGtkSupport
import FileIconsGtk
import Foundation
import GtkInterop
import ShellInterfaces
import TerminalCore
import WorkspaceModel

/// A tab in the strip: the focused pane's icon and title, a split's pane
/// count, the agent's badge, and a trailing slot that holds the close
/// button while the pointer is over the tab, the unsaved dot otherwise, or
/// nothing — the macOS `TabItemChrome`, slot and all, so a tab does not
/// change width as the pointer crosses it.
///
/// Rounded, sized to its title (up to `maxTitleChars`), tinted when
/// selected and faintly on hover; the selected tab's icon takes the
/// accent colour and its title full strength. While renamed, the title
/// gives way to a field in place, as macOS's `TabRenameChrome`.
///
/// The item only shows; every gesture is the strip's (`TabStrip`), which
/// hit-tests the items, so a drag that reorders them is never handed from
/// one widget to another.
///
/// Ownership: the strip's box owns `root` and everything in it; the strip
/// owns this object. The close button's closure holds the strip weakly.
final class TabStripItem {
    let tabID: UUID
    let root: UnsafeMutablePointer<GtkWidget>
    let icon: UnsafeMutablePointer<GtkWidget>
    let titleLabel: UnsafeMutablePointer<GtkWidget>
    let renameEntry: UnsafeMutablePointer<GtkWidget>
    let closeButton: UnsafeMutablePointer<GtkWidget>
    /// The title, or the rename field in its place.
    private let nameStack: UnsafeMutablePointer<GtkWidget>
    /// The split glyph and the pane count, for a tab of more than one pane.
    private let paneCount: UnsafeMutablePointer<GtkWidget>
    private let paneCountLabel: UnsafeMutablePointer<GtkWidget>
    /// The close button, the unsaved dot, or an empty space of their size.
    private let trailing: UnsafeMutablePointer<GtkWidget>
    let agentBadge = AgentBadge()

    private(set) var paneCountShown = 1
    private(set) var isSelected = false
    private(set) var isHovering = false
    private(set) var isDirty = false
    /// What the icon shows, to set it only on change.
    private var shownIcon: TabIcon?

    init(tabID: UUID, close: @escaping @MainActor () -> Void) {
        self.tabID = tabID
        icon = gtk_image_new()!
        Widgets.addClasses(icon, [TabStripStyle.icon])
        gtk_widget_set_valign(icon, GTK_ALIGN_CENTER)

        titleLabel = Widgets.label("", classes: [TabStripStyle.title])
        gtk_label_set_max_width_chars(terminal_gtk_label(titleLabel), TabStripStyle.maxTitleChars)
        renameEntry = gtk_entry_new()!
        Widgets.addClasses(renameEntry, [TabStripStyle.renameField])
        Widgets.setAccessibleLabel(renameEntry, SidebarText.rename)
        gtk_editable_set_width_chars(terminal_gtk_editable(renameEntry), TabStripStyle.renameFieldChars)
        nameStack = gtk_stack_new()!
        gtk_stack_set_hhomogeneous(terminal_gtk_stack(nameStack), 0)
        gtk_stack_set_interpolate_size(terminal_gtk_stack(nameStack), 0)
        gtk_stack_add_named(terminal_gtk_stack(nameStack), titleLabel, "label")
        gtk_stack_add_named(terminal_gtk_stack(nameStack), renameEntry, "entry")
        gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "label")
        gtk_widget_set_valign(nameStack, GTK_ALIGN_CENTER)

        let splitGlyph = gtk_image_new_from_icon_name("view-dual-symbolic")!
        gtk_image_set_pixel_size(terminal_gtk_image(splitGlyph), 10)
        paneCountLabel = Widgets.label("", classes: [TabStripStyle.paneCountLabel])
        paneCount = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 2, [splitGlyph, paneCountLabel], classes: [TabStripStyle.paneCount])
        gtk_widget_set_valign(paneCount, GTK_ALIGN_CENTER)
        gtk_widget_set_visible(paneCount, 0)

        closeButton = Widgets.button(
            icon: "window-close-symbolic", tooltip: SidebarText.close, accessibleLabel: SidebarText.close,
            classes: [CSSClass.flat, TabStripStyle.closeButton], action: close
        )
        // A click closes the tab; the keyboard stays in the terminal.
        gtk_widget_set_focus_on_click(closeButton, 0)
        gtk_widget_set_focusable(closeButton, 0)
        let dot = Widgets.box(GTK_ORIENTATION_HORIZONTAL, classes: [TabStripStyle.dirtyDot])
        gtk_widget_set_halign(dot, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(dot, GTK_ALIGN_CENTER)
        let empty = Widgets.box(GTK_ORIENTATION_HORIZONTAL)
        trailing = gtk_stack_new()!
        Widgets.addClasses(trailing, [TabStripStyle.trailing])
        gtk_stack_set_transition_type(terminal_gtk_stack(trailing), GTK_STACK_TRANSITION_TYPE_NONE)
        gtk_stack_add_named(terminal_gtk_stack(trailing), empty, "empty")
        gtk_stack_add_named(terminal_gtk_stack(trailing), dot, "dirty")
        gtk_stack_add_named(terminal_gtk_stack(trailing), closeButton, "close")
        gtk_widget_set_valign(trailing, GTK_ALIGN_CENTER)

        // A tab to a screen reader, as AdwTabBar's were, its selection told
        // by `show`.
        root = terminal_box_new_with_role(GTK_ORIENTATION_HORIZONTAL, 5, GTK_ACCESSIBLE_ROLE_TAB)
        for child in [icon, nameStack, paneCount, agentBadge.widget, trailing] {
            gtk_box_append(terminal_gtk_box(root), child)
        }
        Widgets.addClasses(root, [TabStripStyle.tab])
        gtk_widget_set_valign(root, GTK_ALIGN_CENTER)
        updateTrailing()
    }

    // MARK: - Showing the model

    /// Shows `tab` as it is now: title, tooltip, icon, pane count, agent
    /// badge, unsaved dot. Each setter is skipped when nothing changed, so
    /// a streaming terminal title touches one label.
    func show(_ tab: PaneTab, isSelected: Bool, agent: AgentBadgeState?, scale: Int32) {
        // Shown, never raw: a program picks its terminal's title.
        let title = tab.shownTitle ?? SidebarText.untitled
        // The name a screen reader announces is a copy, set apart from the
        // label's text: it follows a change only when set again.
        if setText(titleLabel, title) { Widgets.setAccessibleLabel(root, title) }
        let count = tab.allPanes.count
        var described = Self.tooltip(for: tab, title: title)
        if count > 1 { described += "\n" + SidebarText.paneCount(count) }
        if let agent { described += "\n" + agent.description }
        if Self.tooltipText(of: root) != described {
            // Plain text, never markup: a title is untrusted.
            gtk_widget_set_tooltip_text(root, described)
            // What the tooltip adds to the title — a path, the pane count,
            // the agent — said after the name, which is the title already.
            let extra = described.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first
            Widgets.setAccessibleDescription(root, extra.map(String.init) ?? "")
        }

        paneCountShown = count
        gtk_widget_set_visible(paneCount, count > 1 ? 1 : 0)
        if count > 1 { setText(paneCountLabel, "\(count)") }
        agentBadge.apply(agent)

        if self.isSelected != isSelected {
            self.isSelected = isSelected
            Widgets.setClass(root, TabStripStyle.selected, isSelected)
            terminal_accessible_set_selected(terminal_gtk_accessible(root), isSelected ? 1 : 0)
        }
        showIcon(for: tab, scale: scale)
        let dirty = tab.allContents.contains(where: \.isDirty)
        if dirty != isDirty {
            isDirty = dirty
            updateTrailing()
        }
    }

    /// A file's or a diff's own icon, as macOS's tab; a browser's page icon
    /// while the page has one; the kind's symbol for the rest, or where a
    /// file icon cannot be drawn. `force` draws it again — the appearance
    /// or the display's scale changed.
    func showIcon(for tab: PaneTab, scale: Int32, force: Bool = false) {
        let fileIcon = tab.focusedContent?.fileIconPath.map {
            FileTypeIcons.key(forPath: $0, size: TabStripStyle.fileIconSize, scale: scale)
        }
        var favicon: OpaquePointer?
        var faviconRevision: UInt?
        if case .browser(let browser) = tab.focusedContent {
            favicon = (browser.surface as? BrowserFaviconSource)?.favicon
            faviconRevision = favicon == nil ? nil : browser.faviconRevision
        }
        let wanted = TabIcon(kind: ContentKind(tab.focusedContent), file: fileIcon, faviconRevision: faviconRevision)
        guard force || shownIcon != wanted else { return }
        shownIcon = wanted
        let image = terminal_gtk_image(icon)
        // Only the kind's symbol is a glyph to tint; a file's icon and a
        // page's are pictures with colours of their own.
        var isSymbol = false
        if let favicon {
            gtk_image_set_from_paintable(image, terminal_gdk_paintable(UnsafeMutableRawPointer(favicon)))
            gtk_image_set_pixel_size(image, TabStripStyle.fileIconSize)
        } else if let fileIcon, let texture = FileTypeIcons.textureNow(for: fileIcon) {
            // Drawn for the strip's scale and the appearance now; the strip
            // draws it again when either changes (`TabStrip.redrawIcons`).
            gtk_image_set_from_paintable(image, terminal_gdk_paintable(UnsafeMutableRawPointer(texture)))
            gtk_image_set_pixel_size(image, TabStripStyle.fileIconSize)
        } else {
            gtk_image_set_from_icon_name(image, wanted.kind.iconName)
            gtk_image_set_pixel_size(image, TabStripStyle.symbolSize)
            isSymbol = true
        }
        Widgets.setClass(icon, TabStripStyle.symbol, isSymbol)
    }

    // MARK: - Hover

    func setHovering(_ hovering: Bool) {
        guard hovering != isHovering else { return }
        isHovering = hovering
        Widgets.setClass(root, TabStripStyle.hover, hovering)
        updateTrailing()
    }

    /// The close button while the pointer is over the tab, else the unsaved
    /// dot, else nothing — in the same space, as macOS's.
    private func updateTrailing() {
        let name = isRenaming ? "empty" : isHovering ? "close" : isDirty ? "dirty" : "empty"
        gtk_stack_set_visible_child_name(terminal_gtk_stack(trailing), name)
    }

    // MARK: - Rename field

    var isRenaming: Bool {
        gtk_stack_get_visible_child_name(terminal_gtk_stack(nameStack)).map { String(cString: $0) } == "entry"
    }

    /// Swaps the title for the field, holding `text` all selected, and puts
    /// the keyboard in it.
    func showRenameField(text: String) {
        gtk_editable_set_text(terminal_gtk_editable(renameEntry), text)
        gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "entry")
        updateTrailing()
        gtk_widget_grab_focus(renameEntry)
        gtk_editable_select_region(terminal_gtk_editable(renameEntry), 0, -1)
    }

    func hideRenameField() {
        gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "label")
        updateTrailing()
    }

    var renameText: String {
        gtk_editable_get_text(terminal_gtk_editable(renameEntry)).map { String(cString: $0) } ?? ""
    }

    // MARK: - Helpers

    var title: String {
        gtk_label_get_text(terminal_gtk_label(titleLabel)).map { String(cString: $0) } ?? ""
    }

    var tooltip: String? { Self.tooltipText(of: root) }

    /// The title, and for a file or diff its path, which macOS shows as the
    /// tab's help text; for a browser its page's address, with any control
    /// character in it visible — in a path as in an address: a repository
    /// names its files. `title` is already shown (`PaneTab.shownTitle`).
    static func tooltip(for tab: PaneTab, title: String) -> String {
        switch tab.focusedContent {
        case .file(let file): "\(title)\n\(UntrustedText.singleLine(file.path))"
        case .diff(let diff), .compare(let diff): "\(title)\n\(UntrustedText.singleLine(diff.path))"
        case .browser(let browser) where !browser.urlString.isEmpty: "\(title)\n\(UntrustedText.singleLine(browser.urlString))"
        case .session, .browser, nil: title
        }
    }

    private static func tooltipText(of widget: UnsafeMutablePointer<GtkWidget>) -> String? {
        guard let text = gtk_widget_get_tooltip_text(widget) else { return nil }
        return String(cString: text)
    }

    /// Sets `label`'s text; true when that changed it.
    @discardableResult
    private func setText(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String) -> Bool {
        let current = gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) }
        guard current != text else { return false }
        gtk_label_set_text(terminal_gtk_label(label), text)
        return true
    }
}

/// A tab's icon: its content's kind, and the file icon drawn for it, if
/// any, or the browser's page icon by its revision.
struct TabIcon: Equatable {
    let kind: ContentKind
    let file: FileTypeIcons.Key?
    var faviconRevision: UInt?
}

/// What a tab shows, for its icon.
enum ContentKind: Equatable {
    case terminal, file, browser, diff, compare

    init(_ content: PaneContent?) {
        switch content {
        case .file: self = .file
        case .browser: self = .browser
        case .diff: self = .diff
        case .compare: self = .compare
        case .session, nil: self = .terminal
        }
    }

    var iconName: String {
        switch self {
        case .terminal: "utilities-terminal-symbolic"
        case .file: "text-x-generic-symbolic"
        case .browser: "web-browser-symbolic"
        case .diff: "document-edit-symbolic"
        case .compare: "view-dual-symbolic"
        }
    }
}
