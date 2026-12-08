//
//  AgentsSection.swift
//  TerminalLinux
//
//  Ported from terminal/SidebarAgentsSection.swift at c8401e4.
//

import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import WorkspaceModel

/// Every running coding agent across all projects, one row per pane, at the
/// foot of the project list. The project rows' badges answer "which project
/// needs me"; this answers "which agent", agent first and place second, so a
/// blocked agent in a background tab of another project is one click away.
///
/// A row shows the agent's badge, its name and state, "project › tab", and a
/// line per subagent type. Activating a row (click, Return) reveals the pane
/// and acknowledges a completion. Its context menu (right-click, Menu,
/// Shift+F10) has Rename Agent… (also F2), Use Agent Name, and Reveal Pane;
/// the rename is inline, Return commits, Escape cancels, leaving commits.
/// The heading collapses the list; past six rows it scrolls, stopping half a
/// row short so the cut-off row says there is more.
///
/// Rows are in the roster's order — project, tab, split — and never re-sorted
/// by state, so they never jump under the pointer. The section is hidden
/// while no agent runs.
///
/// Departure: macOS remembers the collapsed state across launches; here it
/// lasts the window's life — the window's saved state is another piece's.
///
/// Ownership: the projects sidebar owns this object and places `widget`;
/// rows are owned by the section and hold it weakly.
final class AgentsSection {
    let widget: UnsafeMutablePointer<GtkWidget>
    let header: UnsafeMutablePointer<GtkWidget>
    let list: UnsafeMutablePointer<GtkWidget>
    let revealer: UnsafeMutablePointer<GtkWidget>
    private let chevron: UnsafeMutablePointer<GtkWidget>
    private let countLabel: UnsafeMutablePointer<GtkWidget>
    private let scrolled: UnsafeMutablePointer<GtkWidget>
    let source: AgentStatusSource
    private weak var workspace: Workspace?

    private(set) var rows: [AgentRow] = []
    private(set) var isCollapsed = false
    /// The agent whose name is being edited.
    private(set) var renamingSessionID: UUID?
    /// The agent a context menu is open on; while nil, the actions apply to
    /// the row with keyboard focus.
    private(set) var menuTargetID: UUID?
    private var menuSerial = 0
    private(set) var actions: ActionTable!

    /// Rows shown before the list scrolls: the projects stay the sidebar's
    /// main content.
    static let maximumVisibleRows = 6
    static let actionPrefix = "agents"

    /// The keys the section binds itself, local to it.
    static let localShortcuts: [(action: String, accels: [String])] = [
        ("rename", ["F2"]),
        ("menu", ["Menu", "<Shift>F10"]),
    ]

    init(source: AgentStatusSource, workspace: Workspace) {
        self.source = source
        self.workspace = workspace
        AgentsStyle.sheet.installOnce()

        chevron = gtk_image_new_from_icon_name("pan-down-symbolic")!
        gtk_image_set_pixel_size(terminal_gtk_image(chevron), 12)
        let title = Widgets.label(SidebarText.agents, classes: [AgentsStyle.heading])
        gtk_widget_set_hexpand(title, 1)
        countLabel = Widgets.label("", classes: [AgentsStyle.count, CSSClass.numeric], xalign: 0.5)
        let headerContent = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 4, [chevron, title, countLabel])
        header = gtk_button_new()!
        gtk_button_set_child(terminal_gtk_button(header), headerContent)
        Widgets.addClasses(header, [CSSClass.flat, AgentsStyle.headerButton])

        list = gtk_list_box_new()!
        gtk_list_box_set_selection_mode(terminal_gtk_list_box(list), GTK_SELECTION_NONE)
        gtk_list_box_set_activate_on_single_click(terminal_gtk_list_box(list), 1)
        Widgets.addClasses(list, [CSSClass.navigationSidebar, AgentsStyle.list])
        Widgets.setAccessibleLabel(list, SidebarText.agents)
        scrolled = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(terminal_gtk_scrolled_window(scrolled), list)
        gtk_scrolled_window_set_policy(terminal_gtk_scrolled_window(scrolled), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_propagate_natural_height(terminal_gtk_scrolled_window(scrolled), 1)
        revealer = gtk_revealer_new()!
        gtk_revealer_set_transition_type(terminal_gtk_revealer(revealer), GTK_REVEALER_TRANSITION_TYPE_SLIDE_DOWN)
        gtk_revealer_set_child(terminal_gtk_revealer(revealer), scrolled)
        gtk_revealer_set_reveal_child(terminal_gtk_revealer(revealer), 1)

        widget = Widgets.box(
            GTK_ORIENTATION_VERTICAL,
            [gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, header, revealer], classes: [AgentsStyle.section]
        )
        gtk_widget_set_visible(widget, 0)

        GObjectSignal.connect(header, "clicked") { [weak self] in self?.toggleCollapsed() }
        GObjectSignal.onObject(UnsafeMutableRawPointer(list), "row-activated") { [weak self] row in
            guard let self, let row, let found = self.rows.first(where: { UnsafeMutableRawPointer($0.root) == row })
            else { return }
            guard self.renamingSessionID != found.sessionID else { return }
            self.source.reveal(found.sessionID)
        }
        actions = ActionTable.installLocal(makeActions(), on: widget, prefix: Self.actionPrefix)
        renderHeader()
    }

    // MARK: - Rendering

    /// Rows for every agent in the roster, in its order; rows are kept for
    /// agents still there and updated in place, so a streaming state change
    /// never rebuilds the list or loses keyboard focus.
    func render() {
        let roster = source.roster()
        let focusedID = workspace?.focusedSession?.id
        if renamingSessionID.map({ id in !roster.contains { $0.sessionID == id } }) == true {
            renamingSessionID = nil
        }
        if rows.map(\.sessionID) != roster.map(\.sessionID) {
            for row in rows where !roster.contains(where: { $0.sessionID == row.sessionID }) {
                gtk_list_box_remove(terminal_gtk_list_box(list), row.root)
            }
            var kept = Dictionary(uniqueKeysWithValues: rows.map { ($0.sessionID, $0) })
            rows = roster.map { item in
                if let row = kept.removeValue(forKey: item.sessionID) { return row }
                return AgentRow(sessionID: item.sessionID, section: self)
            }
            // Into the list in roster order; a kept row is re-inserted only
            // when its place changed.
            for (index, row) in rows.enumerated() {
                if gtk_widget_get_parent(row.root) == nil {
                    gtk_list_box_insert(terminal_gtk_list_box(list), row.root, Int32(index))
                } else if gtk_list_box_row_get_index(terminal_gtk_list_box_row(row.root)) != Int32(index) {
                    g_object_ref(row.root)
                    gtk_list_box_remove(terminal_gtk_list_box(list), row.root)
                    gtk_list_box_insert(terminal_gtk_list_box(list), row.root, Int32(index))
                    g_object_unref(row.root)
                }
            }
        }
        for (row, item) in zip(rows, roster) {
            row.show(item, isFocused: item.sessionID == focusedID, isRenaming: item.sessionID == renamingSessionID)
        }
        gtk_widget_set_visible(widget, roster.isEmpty ? 0 : 1)
        renderHeader()
        limitHeight()
        actions.refresh()
    }

    /// What the header shows, so a render that changes neither leaves it
    /// alone: setting the chevron's icon again reloads it and queues a resize
    /// of the sidebar, on every title update.
    private var shownHeader: (count: Int, isCollapsed: Bool)?

    private func renderHeader() {
        let count = rows.count
        guard shownHeader?.count != count || shownHeader?.isCollapsed != isCollapsed else { return }
        shownHeader = (count, isCollapsed)
        gtk_label_set_text(terminal_gtk_label(countLabel), "\(count)")
        Widgets.setAccessibleLabel(header, SidebarText.agentsHeader(count))
        Widgets.setAccessibleDescription(header, isCollapsed ? SidebarText.collapsed : SidebarText.expanded)
        gtk_image_set_from_icon_name(terminal_gtk_image(chevron), isCollapsed ? "pan-end-symbolic" : "pan-down-symbolic")
    }

    /// Caps the strip at six rows, half a row short of the seventh.
    private func limitHeight() {
        guard rows.count > Self.maximumVisibleRows else {
            gtk_scrolled_window_set_max_content_height(terminal_gtk_scrolled_window(scrolled), -1)
            return
        }
        var natural: Int32 = 0
        for row in rows.prefix(Self.maximumVisibleRows) {
            var minimum: Int32 = 0
            var height: Int32 = 0
            gtk_widget_measure(row.root, GTK_ORIENTATION_VERTICAL, -1, &minimum, &height, nil, nil)
            natural += height
        }
        let average = Double(natural) / Double(Self.maximumVisibleRows)
        let cap = Int32(average * (Double(Self.maximumVisibleRows) - 0.5))
        gtk_scrolled_window_set_max_content_height(terminal_gtk_scrolled_window(scrolled), cap)
    }

    func toggleCollapsed() {
        isCollapsed.toggle()
        gtk_revealer_set_reveal_child(terminal_gtk_revealer(revealer), isCollapsed ? 0 : 1)
        renderHeader()
    }

    func row(for sessionID: UUID) -> AgentRow? { rows.first { $0.sessionID == sessionID } }

    // MARK: - Actions

    /// The agent the actions apply to: the menu's, else the focused row's.
    var targetRow: AgentRow? {
        if let menuTargetID { return row(for: menuTargetID) }
        return rows.first { Widgets.containsFocus($0.root) }
    }

    private func makeActions() -> [ActionCommand] {
        func accels(_ name: String) -> [String] { Self.localShortcuts.first { $0.action == name }?.accels ?? [] }
        func command(
            _ name: String, isEnabled: @escaping @MainActor (AgentRow) -> Bool = { _ in true },
            run: @escaping @MainActor (AgentsSection, AgentRow) -> Void
        ) -> ActionCommand {
            ActionCommand(
                name: name, accels: accels(name),
                isEnabled: { [weak self] in self?.targetRow.map(isEnabled) ?? false },
                run: { [weak self] in
                    guard let self, let row = self.targetRow else { return }
                    run(self, row)
                }
            )
        }
        return [
            command("rename", isEnabled: { [weak self] row in self?.renamingSessionID != row.sessionID }) { section, row in
                // From the menu the field opens once the menu has gone: GTK
                // runs the item while the menu is closing, and the menu's
                // going gives the keyboard back to where it was — which,
                // were the field already open, would take the keyboard from
                // it and so end the rename the moment it began. F2 has no
                // menu to wait for. A menu opened or a rename begun in
                // between drops the request: it is no longer what was asked.
                guard section.menuTargetID != nil else { return section.beginRename(row.sessionID) }
                let sessionID = row.sessionID
                let menu = section.menuSerial
                GLibTimeout.once(after: 0) { [weak section] in
                    guard let section, section.menuSerial == menu, section.renamingSessionID == nil else { return }
                    section.beginRename(sessionID)
                }
            },
            command("use-name", isEnabled: { $0.item?.hasCustomLabel == true }) { section, row in
                section.source.rename(row.sessionID, nil)
            },
            command("reveal") { section, row in section.source.reveal(row.sessionID) },
            command("menu") { section, row in
                let width = Double(gtk_widget_get_width(row.root))
                let height = Double(gtk_widget_get_height(row.root))
                section.showContextMenu(for: row.sessionID, at: (width / 2, height / 2), in: row.root)
            },
        ]
    }

    /// The menu for an agent, as macOS builds it: Use Agent Name only when
    /// the name is the user's.
    func contextMenuItems(for sessionID: UUID) -> [MenuItem] {
        func item(_ label: String, _ name: String) -> MenuItem { .action(label, "\(Self.actionPrefix).\(name)") }
        var naming = [item(SidebarText.renameAgent, "rename")]
        if row(for: sessionID)?.item?.hasCustomLabel == true { naming.append(item(SidebarText.useAgentName, "use-name")) }
        return [.section(naming), .section([item(SidebarText.revealPane, "reveal")])]
    }

    @discardableResult
    func showContextMenu(
        for sessionID: UUID, at point: (x: Double, y: Double), in anchor: UnsafeMutablePointer<GtkWidget>
    ) -> UnsafeMutablePointer<GtkWidget>? {
        guard gtk_widget_get_mapped(anchor) != 0 else { return nil }
        let serial = prepareMenu(for: sessionID)
        let model = Menus.make(contextMenuItems(for: sessionID))
        defer { g_object_unref(UnsafeMutableRawPointer(model)) }
        let popover = Menus.popover(model, at: point, in: anchor)
        GObjectSignal.connect(popover, "closed") { [weak self] in
            // After the chosen item has run: GTK closes the menu first and
            // activates the item next, in the same turn.
            GLibTimeout.once(after: 0) { [weak self] in self?.endMenu(serial) }
        }
        return popover
    }

    /// Points the actions at `sessionID`'s agent and refreshes their enabled
    /// states. Returns the menu's number, for `endMenu`.
    @discardableResult
    func prepareMenu(for sessionID: UUID) -> Int {
        menuSerial += 1
        menuTargetID = sessionID
        actions.refresh()
        return menuSerial
    }

    /// Points the actions back at the focused row — unless a later menu has
    /// opened since `menu`, whose target this must not clear.
    func endMenu(_ menu: Int) {
        guard menu == menuSerial else { return }
        menuTargetID = nil
        actions.refresh()
    }

    // MARK: - Rename

    func beginRename(_ sessionID: UUID) {
        guard let row = row(for: sessionID) else { return }
        renamingSessionID = sessionID
        render()
        row.focusRenameField()
    }

    /// Applies `name` — empty means the automatic name — or, for nil, keeps
    /// the old one.
    func finishRename(_ sessionID: UUID, to name: String?) {
        guard renamingSessionID == sessionID else { return }
        renamingSessionID = nil
        if let name { source.rename(sessionID, name) }
        render()
        if let row = row(for: sessionID), gtk_widget_get_mapped(row.root) != 0 { gtk_widget_grab_focus(row.root) }
    }
}

/// One agent's row. Keeps the item it last showed, so every setter can skip
/// what did not change.
final class AgentRow {
    let sessionID: UUID
    let root: UnsafeMutablePointer<GtkWidget>
    private(set) var item: AgentRosterItem?
    private weak var section: AgentsSection?

    let badge = AgentBadge(speaks: false)
    private let nameStack: UnsafeMutablePointer<GtkWidget>
    let nameLabel: UnsafeMutablePointer<GtkWidget>
    let renameEntry: UnsafeMutablePointer<GtkWidget>
    let stateLabel: UnsafeMutablePointer<GtkWidget>
    let locationLabel: UnsafeMutablePointer<GtkWidget>
    private let subagentBox: UnsafeMutablePointer<GtkWidget>
    private var subagentLines: [(badge: AgentBadge, label: UnsafeMutablePointer<GtkWidget>, box: UnsafeMutablePointer<GtkWidget>)] = []
    private var isFinishing = false
    /// The field's text as the rename began, read back from the field: a
    /// commit of the same text changes nothing (`finish`).
    private var renameStartText: String?

    init(sessionID: UUID, section: AgentsSection) {
        self.sessionID = sessionID
        self.section = section

        nameLabel = Widgets.label("", classes: [AgentsStyle.name])
        gtk_widget_set_hexpand(nameLabel, 1)
        renameEntry = gtk_entry_new()!
        Widgets.setAccessibleLabel(renameEntry, SidebarText.renameAgent)
        nameStack = gtk_stack_new()!
        gtk_stack_add_named(terminal_gtk_stack(nameStack), nameLabel, "label")
        gtk_stack_add_named(terminal_gtk_stack(nameStack), renameEntry, "entry")
        gtk_stack_set_hhomogeneous(terminal_gtk_stack(nameStack), 0)
        gtk_stack_set_vhomogeneous(terminal_gtk_stack(nameStack), 0)
        gtk_widget_set_hexpand(nameStack, 1)
        stateLabel = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.caption], xalign: 1)
        gtk_label_set_ellipsize(terminal_gtk_label(stateLabel), PANGO_ELLIPSIZE_NONE)
        let firstLine = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [nameStack, stateLabel])
        locationLabel = Widgets.label("", classes: [CSSClass.dimLabel, CSSClass.caption])
        let text = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [firstLine, locationLabel])
        gtk_widget_set_hexpand(text, 1)
        gtk_widget_set_size_request(badge.widget, AgentsStyle.badgeColumn, -1)
        let agentLine = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 8, [badge.widget, text])
        subagentBox = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [])
        // Under the agent's name, not inside its block: inside, the badge
        // would centre on the taller stack and drift from the name.
        gtk_widget_set_margin_start(subagentBox, AgentsStyle.badgeColumn + 8)
        let content = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [agentLine, subagentBox])
        root = gtk_list_box_row_new()!
        gtk_list_box_row_set_child(terminal_gtk_list_box_row(root), content)
        Widgets.addClasses(root, [AgentsStyle.row])

        connectSignals()
    }

    private func connectSignals() {
        // Right-click: the agent's menu, without revealing it.
        let click = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(terminal_gtk_gesture_single(UnsafeMutableRawPointer(click)), guint(GDK_BUTTON_SECONDARY))
        GObjectSignal.onPress(UnsafeMutableRawPointer(click), "pressed") { [weak self] _, x, y in
            guard let self else { return }
            self.section?.showContextMenu(for: self.sessionID, at: (x, y), in: self.root)
        }
        gtk_widget_add_controller(root, click)

        GObjectSignal.connect(renameEntry, "activate") { [weak self] in self?.finish(apply: true) }
        let keys = gtk_event_controller_key_new()!
        gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
        GObjectSignal.onKeyPressed(keys) { [weak self] keyval, _, _ in
            guard keyval == UInt32(GDK_KEY_Escape) else { return false }
            self?.finish(apply: false)
            return true
        }
        gtk_widget_add_controller(renameEntry, keys)
        let focus = gtk_event_controller_focus_new()!
        GObjectSignal.connect(UnsafeMutableRawPointer(focus), "leave") { [weak self] in self?.finish(apply: true) }
        gtk_widget_add_controller(renameEntry, focus)
    }

    /// Shows `item`. Every text is set as plain text: names, states and
    /// titles come from the user, the agent's hooks or the shell, and none
    /// is ever markup.
    func show(_ item: AgentRosterItem, isFocused: Bool, isRenaming: Bool) {
        let previous = self.item
        self.item = item
        badge.apply(AgentBadgeState(phase: item.phase))
        setText(nameLabel, item.name)
        setText(stateLabel, item.stateLabel)
        if previous?.stateHelp != item.stateHelp {
            gtk_widget_set_tooltip_text(stateLabel, item.stateHelp.isEmpty ? nil : item.stateHelp)
        }
        setText(locationLabel, item.location)
        Widgets.setClass(nameLabel, CSSClass.dimLabel, !isFocused)
        Widgets.setClass(root, AgentsStyle.focusedRow, isFocused)
        if previous?.accessibilityLabel != item.accessibilityLabel {
            Widgets.setAccessibleLabel(root, item.accessibilityLabel)
        }
        if previous?.subagents != item.subagents { showSubagents(item.subagents) }

        let showing = gtk_stack_get_visible_child_name(terminal_gtk_stack(nameStack)).map { String(cString: $0) }
        if isRenaming, showing != "entry" {
            gtk_editable_set_text(terminal_gtk_editable(renameEntry), item.editableName)
            renameStartText = String(cString: gtk_editable_get_text(terminal_gtk_editable(renameEntry)))
            gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "entry")
            isFinishing = false
        } else if !isRenaming, showing != "label" {
            isFinishing = true
            gtk_stack_set_visible_child_name(terminal_gtk_stack(nameStack), "label")
            isFinishing = false
        }
        gtk_widget_set_visible(stateLabel, isRenaming ? 0 : 1)
    }

    /// A subagent is at work while listed: its stop removes it. The working
    /// badge says so, beside its type.
    private func showSubagents(_ subagents: [AgentRosterItem.Subagent]) {
        while subagentLines.count > subagents.count {
            let line = subagentLines.removeLast()
            gtk_box_remove(terminal_gtk_box(subagentBox), line.box)
        }
        while subagentLines.count < subagents.count {
            let badge = AgentBadge(speaks: false)
            let label = Widgets.label("", classes: [CSSClass.caption])
            gtk_label_set_ellipsize(terminal_gtk_label(label), PANGO_ELLIPSIZE_MIDDLE)
            let box = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 5, [badge.widget, label])
            gtk_widget_set_margin_top(box, 2)
            gtk_box_append(terminal_gtk_box(subagentBox), box)
            subagentLines.append((badge, label, box))
        }
        for (line, subagent) in zip(subagentLines, subagents) {
            line.badge.apply(AgentBadgeState(phase: .working, count: subagent.count))
            setText(line.label, subagent.type)
        }
        gtk_widget_set_visible(subagentBox, subagents.isEmpty ? 0 : 1)
    }

    func focusRenameField() {
        gtk_widget_grab_focus(renameEntry)
        gtk_editable_select_region(terminal_gtk_editable(renameEntry), 0, -1)
    }

    /// A field left as it began changes nothing: reopening Rename and
    /// leaving it must not turn the agent's own name into a name of the
    /// user's, which would then stay when the agent's changes.
    private func finish(apply: Bool) {
        guard !isFinishing, let section, section.renamingSessionID == sessionID else { return }
        isFinishing = true
        let text = String(cString: gtk_editable_get_text(terminal_gtk_editable(renameEntry)))
        section.finishRename(sessionID, to: apply && text != renameStartText ? text : nil)
        isFinishing = false
    }

    private func setText(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String) {
        let gtkLabel = terminal_gtk_label(label)
        if let current = gtk_label_get_text(gtkLabel), String(cString: current) == text { return }
        gtk_label_set_text(gtkLabel, text)
    }
}

/// The section's CSS, on the display once, as the layout's is.
enum AgentsStyle {
    static let section = "terminal-agents"
    static let headerButton = "terminal-agents-header"
    static let heading = "terminal-agents-heading"
    static let count = "terminal-agents-count"
    static let list = "terminal-agents-list"
    static let row = "terminal-agent-row"
    static let focusedRow = "terminal-agent-row-focused"
    static let name = "terminal-agent-name"
    /// The badge column, shared with the subagent lines' indent so their
    /// badges line up under the agent's name.
    static let badgeColumn: Int32 = 16

    static let styleSheet = """
    .\(section) > separator { opacity: 0.6; }
    .\(headerButton) { padding: 6px 12px 2px 12px; min-height: 0; border-radius: 0; }
    .\(headerButton) image { opacity: 0.6; }
    .\(heading) { font-size: 0.82em; font-weight: 500; opacity: 0.7; }
    .\(count) {
        font-size: 0.75em; font-weight: 500; opacity: 0.6; padding: 0 5px; border-radius: 999px;
        background-color: alpha(currentColor, 0.07);
    }
    .\(list) { background-color: transparent; padding: 0 6px 6px 6px; }
    .\(list) > row.\(row) { padding: 6px 8px; border-radius: 6px; margin: 1px 0; }
    .\(list) > row.\(row).\(focusedRow) { background-color: alpha(currentColor, 0.09); }
    .\(name) { font-size: 0.95em; }
    """

    static let sheet = DisplayStyleSheet(styleSheet)
}
